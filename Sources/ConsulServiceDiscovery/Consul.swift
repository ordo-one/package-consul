import Foundation
import Logging
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import NIOSSL
import Synchronization

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

public enum ConsulError: Error {
    case failedToConnect(String)
    case httpResponseError(HTTPResponseStatus, String?)
    case failedToDecodeValue(String)
    case error(String)
    case emptyHost
    case invalidPort(String)
    case portOutOfRange(String)
}

extension ConsulError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .failedToConnect(message):
            return "Failed to connect to Consul: \(message)"
        case let .httpResponseError(status, body):
            if let body, !body.isEmpty {
                return "Consul HTTP response error \(status.code) \(status.reasonPhrase): \(body)"
            }
            return "Consul HTTP response error \(status.code) \(status.reasonPhrase)"
        case let .failedToDecodeValue(value):
            return "Failed to decode value '\(value)'"
        case let .error(message):
            return message
        case .emptyHost:
            return "Consul address has an empty host"
        case let .invalidPort(port):
            return "Consul address has an invalid port '\(port)'"
        case let .portOutOfRange(port):
            return "Consul address port '\(port)' is out of range"
        }
    }
}

protocol ConsulResponseHandler: Sendable {
    func processResponse(_ buffer: ByteBuffer, withIndex: Int?)
    func fail(_ error: Error)
}

extension URL {
    // URL schemes are case-insensitive; Foundation keeps the case as written.
    var isHTTPS: Bool { scheme?.lowercased() == "https" }
}

fileprivate extension NIOBSDSocket.Option {
    static var tcp_keepidle: NIOBSDSocket.Option {
#if canImport(Darwin)
        NIOBSDSocket.Option(rawValue: TCP_KEEPALIVE)
#else
        NIOBSDSocket.Option(rawValue: TCP_KEEPIDLE)
#endif
    }
    static var tcp_keepcnt: NIOBSDSocket.Option {
        NIOBSDSocket.Option(rawValue: TCP_KEEPCNT)
    }
    static var tcp_keepintvl: NIOBSDSocket.Option {
        NIOBSDSocket.Option(rawValue: TCP_KEEPINTVL)
    }
}

fileprivate extension ClientBootstrap {
    func connectionKeepAlive(_ connectionKeepAlive: Consul.ConnectionKeepAlive?) -> Self {
        if let connectionKeepAlive {
            return self
                .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
                .channelOption(ChannelOptions.tcpOption(.tcp_keepidle), value: connectionKeepAlive.idle)
                .channelOption(ChannelOptions.tcpOption(.tcp_keepintvl), value: connectionKeepAlive.interval)
                .channelOption(ChannelOptions.tcpOption(.tcp_keepcnt), value: connectionKeepAlive.count)
        } else {
            return self
        }
    }
}

public final class Consul: Sendable {
    static let reconnectInterval: TimeAmount = .seconds(5)

    // The consul CLI treats an empty variable as unset.
    static var environment: [String: String] {
        ProcessInfo.processInfo.environment.filter { !$0.value.isEmpty }
    }

    static var urlFromEnv: URL? {
        guard let consulHTTPAddress = environment["CONSUL_HTTP_ADDR"] else {
            return nil
        }

        // Scheme-relative when none is given, so `scheme` is nil unless written explicitly.
        let urlString = consulHTTPAddress.contains("://") ? consulHTTPAddress : "//\(consulHTTPAddress)"

        return URL(string: urlString)
    }

    public static var defaultHost: String {
        let defaultHost = "127.0.0.1"
        return Self.urlFromEnv?.host ?? defaultHost
    }

    public static var defaultPort: Int {
        defaultPort(for: defaultHost)
    }

    static func defaultPort(for host: String) -> Int {
        if let envPort = envURL(matching: host)?.port {
            return envPort
        }
        return usesTLS(for: host) ? defaultHTTPSPort : defaultHTTPPort
    }

    // Consul agent `ports.http` and `ports.https` defaults.
    static let defaultHTTPPort = 8_500
    static let defaultHTTPSPort = 8_501

    // An explicit `CONSUL_HTTP_ADDR` scheme decides for its own host, as in the consul CLI.
    static func usesTLS(for host: String) -> Bool {
        guard let url = envURL(matching: host), url.scheme != nil else { return !isLoopback(host) }
        return url.isHTTPS
    }

    private static func envURL(matching host: String) -> URL? {
        // Compares IP literals in normalized form: Foundation drops IPv6 brackets.
        let key = { (host: String) in ipAddress(host) ?? host.lowercased() }
        return urlFromEnv.flatMap { $0.host.map(key) == key(host) ? $0 : nil }
    }

    static func isLoopback(_ host: String) -> Bool {
        guard let ip = ipAddress(host) else { return host.lowercased() == "localhost" }
        return ip.hasPrefix("127.") || ip == "::1"
    }

    // Normalized IP literal, or nil for a DNS name; accepts bracketed IPv6.
    private static func ipAddress(_ host: String) -> String? {
        try? SocketAddress(ipAddress: host.trimmingCharacters(in: ["[", "]"]), port: 0).ipAddress
    }

    struct TLS: Sendable {
        let context: Result<NIOSSLContext, any Error>
        let serverName: String?
    }

    // Env names follow the consul CLI.
    static func makeTLS(for host: String) -> TLS? {
        guard usesTLS(for: host) else { return nil }
        let env = environment

        let context = Result<NIOSSLContext, any Error> {
            var config = TLSConfiguration.makeClientConfiguration()
            // NIOSSL defaults to TLS 1.0; Consul's own floor is 1.2.
            config.minimumTLSVersion = .tlsv12
            if let caFile = env["CONSUL_CACERT"] {
                config.trustRoots = .file(caFile)
            }
            switch (env["CONSUL_CLIENT_CERT"], env["CONSUL_CLIENT_KEY"]) {
            case let (certFile?, keyFile?):
                config.certificateChain = try NIOSSLCertificate.fromPEMFile(certFile).map { .certificate($0) }
                config.privateKey = .privateKey(try NIOSSLPrivateKey(file: keyFile, format: .pem))
            case (nil, nil):
                break
            default:
                throw ConsulError.error("CONSUL_CLIENT_CERT and CONSUL_CLIENT_KEY must be set together")
            }
            return try NIOSSLContext(configuration: config)
        }
        // SNI rejects IP literals; NIOSSL then matches the cert's IP SAN against the peer address.
        return TLS(context: context, serverName: env["CONSUL_TLS_SERVER_NAME"] ?? (ipAddress(host) == nil ? host : nil))
    }

    // We simulate a continuous subscription with a sequence of HTTP blocking queries.
    // The problem is that HTTP itself provides no connection liveness checks,
    // so a request can hang waiting for a response long after the connection has died.
    // We enable TCP keep-alive so that connection failures can be detected earlier.
    public struct ConnectionKeepAlive: Sendable {
        public let idle: SocketOptionValue
        public let interval: SocketOptionValue
        public let count: SocketOptionValue

        public init(idle: SocketOptionValue, interval: SocketOptionValue, count: SocketOptionValue) {
            precondition(idle > 0)
            precondition(interval > 0)
            precondition(count > 0)
            self.idle = idle
            self.interval = interval
            self.count = count
        }
    }

    // With the settings below, a dead connection is detected in about 15 seconds.
    public static let defaultKeepAlive = ConnectionKeepAlive(idle: 10, interval: 1, count: 5)

    public struct AgentEndpoint: Sendable {
        private let impl: Impl

        fileprivate init(_ impl: Impl) {
            self.impl = impl
        }

        /// Register a new service via local agent.
        /// - Parameter service: service to register
        /// - Returns: EventLoopFuture<Void> to deliver result
        /// [apidoc]: https://www.consul.io/api/agent/service.html#register-service
        ///
        public func registerService(_ service: Service) -> EventLoopFuture<Void> {
            impl.logger.debug("register service '\(service.name)'/'\(service.id)'")
            let promise = impl.makePromise(of: Void.self)
            do {
                let data = try JSONEncoder().encode(service)
                var requestBody = ByteBufferAllocator().buffer(capacity: data.count)
                requestBody.writeBytes(data)
                impl.request(method: .PUT, uri: "/v1/agent/service/register", body: requestBody, handler: ResponseHandlerVoid(promise))
            } catch {
                promise.fail(error)
            }
            return promise.futureResult
        }

        /// Deregister a service via local agent
        /// - Parameter serviceID: service to deregister
        /// - Returns: EventLoopFuture<Void> to deliver result
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/agent/service#deregister-service
        ///
        public func deregisterServiceID(_ serviceID: String) -> EventLoopFuture<Void> {
            impl.logger.debug("deregister service '\(serviceID)'")
            let promise = impl.makePromise(of: Void.self)
            impl.request(method: .PUT, uri: "/v1/agent/service/deregister/\(serviceID)", body: nil, handler: ResponseHandlerVoid(promise))
            return promise.futureResult
        }

        /// Register check
        /// - Parameter check: check description
        /// - Returns: EventLoopFuture<Void> to deliver result
        /// [apidoc] https://developer.hashicorp.com/consul/api-docs/agent/check#register-check
        ///
        public func registerCheck(_ check: Check) -> EventLoopFuture<Void> {
            impl.logger.debug("register check '\(check.name)'")
            do {
                let data = try JSONEncoder().encode(check)
                var requestBody = ByteBufferAllocator().buffer(capacity: data.count)
                requestBody.writeBytes(data)
                let promise = impl.makePromise(of: Void.self)
                impl.request(method: .PUT, uri: "/v1/agent/check/register", body: requestBody, handler: ResponseHandlerVoid(promise))
                return promise.futureResult
            } catch {
                return impl.makeFailedFuture(error)
            }
        }

        /// Deregister check
        /// - Parameter checkId: check identifier
        /// - Returns: EventLoopFuture<Void> to deliver result
        /// [apidoc] https://developer.hashicorp.com/consul/api-docs/agent/check#deregister-check
        ///
        public func deregisterCheck(_ checkId: String) -> EventLoopFuture<Void> {
            impl.logger.debug("deregister check '\(checkId)'")
            let promise = impl.makePromise(of: Void.self)
            let uri = "/v1/agent/check/deregister/\(checkId)"
            impl.request(method: .PUT, uri: uri, body: nil, handler: ResponseHandlerVoid(promise))
            return promise.futureResult
        }

        /// Set the status of the check and to reset the TTL clock.
        public func check(_ checkID: String, status: Status) -> EventLoopFuture<Void> {
            var uri: String
            switch status {
            case .passing:
                uri = "pass"
            case .warning:
                uri = "warn"
            case .critical:
                uri = "fail"
            }
            let promise = impl.makePromise(of: Void.self)
            uri = "/v1/agent/check/\(uri)/\(checkID)"
            impl.request(method: .PUT, uri: uri, body: nil, handler: ResponseHandlerVoid(promise))
            return promise.futureResult
        }

        /// Returns the agent's configuration, including datacenter, node name, and version.
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/agent#read-configuration
        ///
        public func `self`() -> EventLoopFuture<AgentSelf> {
            let promise = impl.makePromise(of: AgentSelf.self)
            let responseHandler = ResponseHandler(promise)
            impl.request(method: .GET, uri: "/v1/agent/self", body: nil, handler: responseHandler)
            return promise.futureResult
        }
    }

    public struct CatalogEndpoint: Sendable {
        private let impl: Impl

        fileprivate init(_ impl: Impl) {
            self.impl = impl
        }

        /// Returns the services registered in a given datacenter.
        /// - Parameter datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        /// - Returns: EventLoopFuture<[String]> to deliver result
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/catalog#list-services
        ///
        public func services(inDatacenter datacenter: String? = nil) -> EventLoopFuture<[String]> {
            indexedServices(datacenter, nil).map { $0.1 }
        }

        /// Blocking query on the services registered in a given datacenter.
        /// - Parameters
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        ///    - poll: Blocking query parameters; start with the index of a previous result, or 0.
        /// - Returns: EventLoopFuture<(Int, [String])> to deliver result where first element of tuple is value of "X-Consul-Index" from HTTP header
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/catalog#list-services
        ///
        public func services(inDatacenter datacenter: String? = nil, poll: Poll) -> EventLoopFuture<(Int, [String])> {
            indexedServices(datacenter, poll)
        }

        private func indexedServices(_ datacenter: String?, _ poll: Poll?) -> EventLoopFuture<(Int, [String])> {
            let promise = impl.makePromise(of: (Int, [String: [String]]).self)
            if let requestURI = Consul.requestURI("/v1/catalog/services", datacenter, poll) {
                impl.request(method: .GET, uri: requestURI, body: nil, handler: IndexedResponseHandler(promise))
            } else {
                promise.fail(ConsulError.error("Can not build Consul API request string"))
            }
            return promise.futureResult.map { index, services in (index, Array(services.keys)) }
        }

        /// Returns the list of all known datacenters sorted by estimated median round trip time from the server to the servers in that datacenter.
        /// https://developer.hashicorp.com/consul/api-docs/catalog#list-datacenters
        public func datacenters() -> EventLoopFuture<[String]> {
            let promise = impl.makePromise(of: [String].self)
            let responseHandler = ResponseHandler(promise)
            impl.request(method: .GET, uri: "/v1/catalog/datacenters", body: nil, handler: responseHandler)
            return promise.futureResult
        }

        /// Returns the nodes providing a service in a given datacenter.
        /// - Parameters
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        ///    - serviceName: Specifies the name of the service for which to list nodes.
        /// - Returns: EventLoopFuture<(Int, [NodeService])> to deliver result where first element of tuple is value of "X-Consul-Index" from HTTP header
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/catalog#list-nodes-for-service
        ///
        public func nodes(
            inDatacenter datacenter: String? = nil,
            withService serviceName: String,
            poll: Poll? = nil
        ) -> EventLoopFuture<(Int, [NodeService])> {
            let promise = impl.makePromise(of: (Int, [NodeService]).self)
            if let requestURI = Consul.requestURI("/v1/catalog/service/\(serviceName)", datacenter, poll) {
                impl.request(method: .GET, uri: requestURI, body: nil, handler: IndexedResponseHandler(promise))
            } else {
                promise.fail(ConsulError.error("Can not build Consul API request string"))
            }
            return promise.futureResult
        }

        /// Returns the services registered on a node, or `nil` for a node the catalog does not know.
        /// - Returns: The `X-Consul-Index` header, to pass as `Poll.index` to block on the same query, and the node's services.
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/catalog#list-services-for-node
        public func services(
            onNode node: String,
            inDatacenter datacenter: String? = nil,
            poll: Poll? = nil
        ) -> EventLoopFuture<(Int, NodeServices?)> {
            struct Reply: Decodable, Sendable {
                let node: Node?
                let services: [NodeServices.Service]?

                enum CodingKeys: String, CodingKey {
                    case node = "Node"
                    case services = "Services"
                }
            }

            let promise = impl.makePromise(of: (Int, Reply).self)
            if let requestURI = Consul.requestURI("/v1/catalog/node-services/\(node)", datacenter, poll) {
                impl.request(method: .GET, uri: requestURI, body: nil, handler: IndexedResponseHandler(promise))
            } else {
                promise.fail(ConsulError.error("Can not build Consul API request string"))
            }
            return promise.futureResult.map { index, reply in
                (index, reply.node.map { NodeServices(node: $0, services: reply.services ?? []) })
            }
        }
    }

    public struct KeyValueEndpoint: Sendable {
        private let impl: Impl

        fileprivate init(_ impl: Impl) {
            self.impl = impl
        }

        /// Returns list of keys in KV store.
        /// - Parameters
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        /// - Returns: EventLoopFuture<[String]> to deliver result
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/kv#read-key
        ///
        public func keys(inDatacenter datacenter: String? = nil) -> EventLoopFuture<[String]> {
            var components = URLComponents()
            components.path = "/v1/kv/"

            var queryItems = [URLQueryItem(name: "keys", value: nil)]
            if let datacenter, !datacenter.isEmpty {
                queryItems.append(URLQueryItem(name: "dc", value: datacenter))
            }
            components.queryItems = queryItems

            let promise = impl.makePromise(of: [String].self)
            if let requestURI = components.string {
                impl.request(method: .GET, uri: requestURI, body: nil, handler: ResponseHandler(promise))
            } else {
                promise.fail(ConsulError.error("Can not build Consul API request string"))
            }

            return promise.futureResult
        }

        public enum LockOp {
            case acquire(String)
            case release(String)
        }

        /// Updates the value of the specified key. If no key exists at the given path, the key will be created.
        /// - Parameters
        ///    - value: value to store
        ///    - key: specifies the path of the key
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        ///    - cas: Specifies to use a Check-And-Set operation.
        ///    - lockOp: Supply a session ID to use in a lock acquisition or releasing operation.
        /// - Returns: EventLoopFuture<Bool> to deliver result
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/kv#create-update-key
        ///
        public func updateValue(
            _ value: String,
            forKey key: String,
            inDatacenter datacenter: String? = nil,
            cas: Int? = nil,
            lockOp: LockOp? = nil
        ) -> EventLoopFuture<Bool> {
            var components = URLComponents()
            components.path = "/v1/kv/\(key)"

            var queryItems = [URLQueryItem]()
            if let datacenter, !datacenter.isEmpty {
                queryItems.append(URLQueryItem(name: "dc", value: datacenter))
            }

            if let cas {
                queryItems.append(URLQueryItem(name: "cas", value: "\(cas)"))
            }

            if let lockOp {
                let queryItem = switch lockOp {
                case .acquire(let session): URLQueryItem(name: "acquire", value: session)
                case .release(let session): URLQueryItem(name: "release", value: session)
                }
                queryItems.append(queryItem)
            }

            if !queryItems.isEmpty {
                components.queryItems = queryItems
            }

            var requestBody = ByteBufferAllocator().buffer(capacity: value.count)
            requestBody.writeString(value)

            let promise = impl.makePromise(of: Bool.self)
            if let requestURI = components.string {
                impl.request(method: .PUT, uri: requestURI, body: requestBody, handler: ResponseHandler(promise))
            } else {
                promise.fail(ConsulError.error("Can not build Consul API request string"))
            }

            return promise.futureResult
        }

        /// Returns the value for specified key.
        /// - Parameters
        ///    - key: specifies the path of the key
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        /// - Returns: EventLoopFuture<Value?> to deliver result, future will sucess with 'nil' if key does not exist
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/kv#read-key
        ///
        public func valueForKey(_ key: String, inDatacenter datacenter: String? = nil) -> EventLoopFuture<Value?> {
            struct ResponseHandler: ConsulResponseHandler {
                private let promise: EventLoopPromise<Value?>

                init(_ promise: EventLoopPromise<Value?>) {
                    self.promise = promise
                }

                func processResponse(_ buffer: ByteBuffer, withIndex: Int?) {
                    if buffer.readableBytes == 0 {
                        promise.succeed(nil)
                        return
                    }

                    do {
                        let values = try buffer.withUnsafeReadableBytes {
                            try JSONDecoder().decode([Value].self, from: Data($0))
                        }
                        if values.isEmpty {
                            promise.fail(ConsulError.error("Empty array received"))
                        } else {
                            let value = values[0]
                            if let valueValue = value.value {
                                if let data = Data(base64Encoded: valueValue), let str = String(data: data, encoding: .utf8) {
                                    let result = Value(flags: value.flags,
                                                       key: value.key,
                                                       value: str,
                                                       createIndex: value.createIndex,
                                                       modifyIndex: value.modifyIndex,
                                                       lockIndex: value.lockIndex,
                                                       session: value.session)
                                    promise.succeed(result)
                                } else {
                                    promise.fail(ConsulError.failedToDecodeValue(valueValue))
                                }
                            } else {
                                // nothing to decode
                                promise.succeed(value)
                            }
                        }
                    } catch {
                        guard let str = buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes) else {
                            fatalError("Internal error: failed to fetch string from the buffer")
                        }
                        promise.fail(ConsulError.error("Failed to decode response '\(str)': \(error)"))
                    }
                }

                func fail(_ error: Error) {
                    if let error = error as? ConsulError,
                       case let .httpResponseError(responseStatus, _) = error,
                       responseStatus == .notFound {
                        promise.succeed(nil)
                    } else {
                        promise.fail(error)
                    }
                }
            }

            var components = URLComponents()
            components.path = "/v1/kv/\(key)"

            var queryItems = [URLQueryItem]()
            if let datacenter, !datacenter.isEmpty {
                queryItems.append(URLQueryItem(name: "dc", value: datacenter))
            }

            if !queryItems.isEmpty {
                components.queryItems = queryItems
            }

            if let requestURI = components.string {
                let promise = impl.makePromise(of: Value?.self)
                impl.request(method: .GET, uri: requestURI, body: nil, handler: ResponseHandler(promise))
                return promise.futureResult
            } else {
                return impl.makeFailedFuture(ConsulError.error("Can not build Consul API request string"))
            }
        }

        /// Deletes a single key or all keys sharing a prefix.
        /// - Parameters
        ///    - key: specifies the path of the key
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        ///    - cas: Specifies to use a Check-And-Set operation.
        ///    - recurse: Specifies to delete all keys which have the specified prefix. Without this, only a key with an exact match will be deleted.
        /// - Returns: EventLoopFuture<Bool> to deliver result
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/kv#delete-key
        ///
        public func removeValue(
            forKey key: String,
            inDatacenter datacenter: String? = nil,
            cas: Int? = nil,
            recurse: Bool? = nil
        ) -> EventLoopFuture<Bool> {
            var components = URLComponents()
            components.path = "/v1/kv/\(key)"

            var queryItems = [URLQueryItem]()
            if let datacenter, !datacenter.isEmpty {
                queryItems.append(URLQueryItem(name: "dc", value: datacenter))
            }

            if let cas {
                queryItems.append(URLQueryItem(name: "cas", value: "\(cas)"))
            }

            if let recurse, recurse {
                queryItems.append(URLQueryItem(name: "recurse", value: "true"))
            }

            if !queryItems.isEmpty {
                components.queryItems = queryItems
            }

            if let requestURI = components.string {
                let promise = impl.makePromise(of: Bool.self)
                impl.request(method: .DELETE, uri: requestURI, body: nil, handler: ResponseHandler(promise))
                return promise.futureResult
            } else {
                return impl.makeFailedFuture(ConsulError.error("Can not build Consul API request string"))
            }
        }
    }

    public struct SessionEndpoint: Sendable {
        struct CreateResponse: Decodable {
            let id: String

            enum CodingKeys: String, CodingKey {
                case id = "ID"
            }
        }

        private let impl: Impl

        fileprivate init(_ impl: Impl) {
            self.impl = impl
        }

        /// Creates new session
        /// - Parameters
        ///    - session: session to create
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        /// - Returns: EventLoopFuture<String> to deliver result
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/session#create-session
        ///
        public func create(_ session: Session, inDatacenter datacenter: String? = nil) -> EventLoopFuture<String> {
            struct ResponseHandler: ConsulResponseHandler {
                private let promise: EventLoopPromise<String>

                init(_ promise: EventLoopPromise<String>) {
                    self.promise = promise
                }

                func processResponse(_ buffer: ByteBuffer, withIndex _: Int?) {
                    do {
                        try buffer.withUnsafeReadableBytes { bytes in
                            let response = try JSONDecoder().decode(CreateResponse.self, from: Data(bytes))
                            promise.succeed(response.id)
                        }
                    } catch {
                        guard let str = buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes) else {
                            fatalError("Internal error: failed to fetch string from the buffer")
                        }
                        promise.fail(ConsulError.error("Failed to decode response '\(str)': \(error)"))
                    }
                }

                func fail(_ error: any Error) {
                    promise.fail(error)
                }
            }

            var components = URLComponents()
            components.path = "/v1/session/create"

            var queryItems = [URLQueryItem]()
            if let datacenter, !datacenter.isEmpty {
                queryItems.append(URLQueryItem(name: "dc", value: datacenter))
            }

            if !queryItems.isEmpty {
                components.queryItems = queryItems
            }

            do {
                let bytes = try JSONEncoder().encode(session)
                var requestBody = ByteBufferAllocator().buffer(capacity: bytes.count)
                requestBody.writeBytes(bytes)
                if let requestURI = components.string {
                    let promise = impl.makePromise(of: String.self)
                    impl.request(method: .PUT, uri: requestURI, body: requestBody, handler: ResponseHandler(promise))
                    return promise.futureResult
                } else {
                    return impl.makeFailedFuture(ConsulError.error("Can not build Consul API request string"))
                }
            } catch {
                return impl.makeFailedFuture(error)
            }
        }

        /// Destroys existing session
        /// - Parameters
        ///    - id: identifier of the session to destroy
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        /// - Returns: EventLoopFuture<Bool> to deliver result
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/session#delete-session
        ///
        public func destroy(_ id: String, inDatacenter datacenter: String? = nil) -> EventLoopFuture<Bool> {
            var components = URLComponents()
            components.path = "/v1/session/destroy/\(id)"

            var queryItems = [URLQueryItem]()
            if let datacenter, !datacenter.isEmpty {
                queryItems.append(URLQueryItem(name: "dc", value: datacenter))
            }

            if !queryItems.isEmpty {
                components.queryItems = queryItems
            }

            if let requestURI = components.string {
                let promise = impl.makePromise(of: Bool.self)
                impl.request(method: .PUT, uri: requestURI, body: nil, handler: ResponseHandler(promise))
                return promise.futureResult
            } else {
                return impl.makeFailedFuture(ConsulError.error("Can not build Consul API request string"))
            }
        }

        /// List existing sessions
        /// - Parameters
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        /// - Returns: EventLoopFuture<[Session]> to deliver result
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/session#list-sessions
        ///
        public func list(inDatacenter datacenter: String? = nil) -> EventLoopFuture<[Session]> {
            if let requestURI = Consul.requestURI("/v1/session/list", datacenter, nil) {
                let promise = impl.makePromise(of: [Session].self)
                impl.request(method: .PUT, uri: requestURI, body: nil, handler: ResponseHandler(promise))
                return promise.futureResult
            } else {
                return impl.makeFailedFuture(ConsulError.error("Can not build Consul API request string"))
            }
        }

        /// Renew existing sessions
        /// - Parameters
        ///    - id: session identifier
        ///    - datacenter: Specifies the datacenter to query. This will default to the datacenter of the agent being queried.
        /// - Returns: EventLoopFuture<Session> to deliver result
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/session#renew-session
        ///
        public func renew(_ id: String, inDatacenter datacenter: String? = nil) -> EventLoopFuture<Session> {
            if let requestURI = Consul.requestURI("/v1/session/renew/\(id)", datacenter, nil) {
                let promise = impl.makePromise(of: [Session].self)
                impl.request(method: .PUT, uri: requestURI, body: nil, handler: ResponseHandler(promise))
                return promise.futureResult.map { $0[0] }
            } else {
                return impl.makeFailedFuture(ConsulError.error("Can not build Consul API request string"))
            }
        }
    }

    public struct PeeringEndpoint: Sendable {
        private let impl: Impl

        fileprivate init(_ impl: Impl) {
            self.impl = impl
        }

        /// Lists all peerings known to the Consul servers.
        /// - Parameter poll: Optional blocking query parameters.
        /// - Returns: EventLoopFuture<(Int, [Peering])> to deliver result where first element of tuple is value of "X-Consul-Index" from HTTP header
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/peering#list-all-peerings
        ///
        public func list(poll: Poll? = nil) -> EventLoopFuture<(Int, [Peering])> {
            let promise = impl.makePromise(of: (Int, [Peering]).self)
            if let requestURI = Consul.requestURI("/v1/peerings", nil, poll) {
                impl.request(method: .GET, uri: requestURI, body: nil, handler: IndexedResponseHandler(promise))
            } else {
                promise.fail(ConsulError.error("Can not build Consul API request string"))
            }
            return promise.futureResult
        }
    }

    public struct StatusEndpoint: Sendable {
        private let impl: Impl

        fileprivate init(_ impl: Impl) {
            self.impl = impl
        }

        public func leader() -> EventLoopFuture<String> {
            let promise = impl.makePromise(of: String.self)
            let responseHandler = ResponseHandler(promise)
            impl.request(method: .GET, uri: "/v1/status/leader", body: nil, handler: responseHandler)
            return promise.futureResult
        }

        public func peers() -> EventLoopFuture<[String]> {
            let promise = impl.makePromise(of: [String].self)
            let responseHandler = ResponseHandler(promise)
            impl.request(method: .GET, uri: "/v1/status/peers", body: nil, handler: responseHandler)
            return promise.futureResult
        }

        public func nodes() -> EventLoopFuture<[Node]> {
            let promise = impl.makePromise(of: [Node].self)
            let responseHandler = ResponseHandler(promise)
            impl.request(method: .GET, uri: "/v1/catalog/nodes", body: nil, handler: responseHandler)
            return promise.futureResult
        }
    }

    public struct Poll {
        public let index: Int
        public let wait: String?

        public init(index: Int, wait: String? = nil) {
            self.index = index
            self.wait = wait
        }
    }

    public struct Node: Codable, Hashable, CustomStringConvertible, Sendable {
        enum CodingKeys: String, CodingKey {
            case name = "Node"
            case address = "Address"
            case datacenter = "Datacenter"
        }

        public let name: String
        public let address: String
        public let datacenter: String

        public init(name: String, address: String, datacenter: String) {
            self.name = name
            self.address = address
            self.datacenter = datacenter
        }

        public var description: String {
            name
        }
    }

    let impl: Impl

    public var serverHost: String { impl.serverHost }
    public var serverPort: Int { impl.serverPort }
    /// Whether requests go over TLS: true for non-loopback hosts or an `https` `CONSUL_HTTP_ADDR`.
    public var usesTLS: Bool { impl.tls != nil }

    public let agent: AgentEndpoint
    public let catalog: CatalogEndpoint
    public let health: HealthEndpoint
    public let kv: KeyValueEndpoint
    public let peering: PeeringEndpoint
    public let session: SessionEndpoint
    public let status: StatusEndpoint

    final class Impl: Sendable {
        let serverHost: String
        let serverPort: Int
        let connectionKeepAlive: ConnectionKeepAlive?
        let tls: TLS?
        let eventLoopGroup: EventLoopGroup
        let logger: Logger
        private let pendingConnects = Mutex(PendingConnects())

        private struct PendingConnects {
            var isClosed = false
            var inFlight = 0
            var drained: EventLoopPromise<Void>?
        }

        init(
            _ serverHost: String,
            _ serverPort: Int,
            _ connectionKeepAlive: ConnectionKeepAlive?,
            _ tls: TLS?,
            _ logLevel: Logger.Level,
            _ eventLoopGroup: EventLoopGroup
        ) {
            self.serverHost = serverHost
            self.serverPort = serverPort
            self.connectionKeepAlive = connectionKeepAlive
            self.tls = tls
            self.eventLoopGroup = eventLoopGroup
            var logger = Logger(label: "consul")
            logger.logLevel = logLevel
            self.logger = logger
        }

        func request(
            method requestMethod: HTTPMethod,
            uri requestURI: String,
            body requestBody: ByteBuffer?,
            handler: some ConsulResponseHandler
        ) {
            let accepted = pendingConnects.withLock { state in
                guard !state.isClosed else { return false }
                state.inFlight += 1
                return true
            }
            guard accepted else {
                handler.fail(ConsulError.error("Consul is shut down"))
                return
            }
            ClientBootstrap(group: eventLoopGroup)
                .connectionKeepAlive(connectionKeepAlive)
                .channelInitializer { channel in
                    do {
                        let pipeline = channel.pipeline.syncOperations
                        if let tls = self.tls {
                            try pipeline.addHandler(NIOSSLClientHandler(context: tls.context.get(),
                                                                        serverHostname: tls.serverName))
                        }
                        try pipeline.addHTTPClientHandlers(leftOverBytesStrategy: .fireError)
                        try pipeline.addHandler(HTTPHandler(self.serverHost,
                                                            self.serverPort,
                                                            requestMethod: requestMethod,
                                                            requestURI: requestURI,
                                                            requestBody: requestBody,
                                                            handler: handler,
                                                            self.logger))
                        return channel.eventLoop.makeSucceededVoidFuture()
                    } catch {
                        return channel.eventLoop.makeFailedFuture(error)
                    }
                }
                .connect(host: serverHost, port: serverPort)
                .whenComplete { result in
                    if case let .failure(error) = result {
                        let message = """
                            Failed to connect to consul API @ \
                            \(self.serverHost):\(self.serverPort): \(error)
                            """
                        handler.fail(ConsulError.failedToConnect(message))
                    }
                    let drained = self.pendingConnects.withLock { state in
                        state.inFlight -= 1
                        return state.inFlight == 0 ? state.drained.take() : nil
                    }
                    drained?.succeed()
                }
        }

        // NIO resolves the host on a dispatch thread that posts back to the loop, so the group must outlive every connect.
        // ponytail: a lookup outliving the connect timeout (NIO cannot cancel getaddrinfo) can still post to a dead loop.
        func stopAcceptingRequests() -> EventLoopFuture<Void>? {
            pendingConnects.withLock { state in
                state.isClosed = true
                guard state.inFlight > 0 else { return nil }
                if state.drained == nil {
                    state.drained = eventLoopGroup.next().makePromise()
                }
                return state.drained?.futureResult
            }
        }

        func makePromise<T>(of type: T.Type = T.self, file: StaticString = #fileID, line: UInt = #line) -> EventLoopPromise<T> {
            return eventLoopGroup.next().makePromise(of: type, file: file, line: line)
        }

        func makeFailedFuture<T>(_ error: Error) -> EventLoopFuture<T> {
            return eventLoopGroup.next().makeFailedFuture(error)
        }
    }

    private struct ResponseHandlerVoid: ConsulResponseHandler {
        private let promise: EventLoopPromise<Void>

        init(_ promise: EventLoopPromise<Void>) {
            self.promise = promise
        }

        func processResponse(_: ByteBuffer, withIndex _: Int?) {
            promise.succeed()
        }

        func fail(_ error: Error) {
            promise.fail(error)
        }
    }

    private struct ResponseHandler<T: Decodable & Sendable>: ConsulResponseHandler, Sendable {
        private let promise: EventLoopPromise<T>

        init(_ promise: EventLoopPromise<T>) {
            self.promise = promise
        }

        func processResponse(_ buffer: ByteBuffer, withIndex: Int?) {
            do {
                try buffer.withUnsafeReadableBytes { bytes in
                    let value = try JSONDecoder().decode(T.self, from: Data(bytes))
                    promise.succeed(value)
                }
            } catch {
                let str = buffer.hexDump(format: .detailed)
                promise.fail(ConsulError.error("Consult response is not a valid JSON: \(str)"))
            }
        }

        func fail(_ error: Error) {
            promise.fail(error)
        }
    }

    struct IndexedResponseHandler<T: Decodable & Sendable>: ConsulResponseHandler, Sendable {
        private let promise: EventLoopPromise<(Int, T)>

        init(_ promise: EventLoopPromise<(Int, T)>) {
            self.promise = promise
        }

        func processResponse(_ buffer: ByteBuffer, withIndex: Int?) {
            guard let withIndex else {
                promise.fail(ConsulError.error("Consul response has no index"))
                return
            }

            do {
                let value = try JSONDecoder().decode(T.self, from: buffer)
                promise.succeed((withIndex, value))
            } catch {
                let str = buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes)
                if let str {
                    promise.fail(ConsulError.error("Consul response '\(str)' is not a valid JSON: \(error)"))
                } else {
                    promise.fail(ConsulError.error("Can't parse response from Consul: \(error)"))
                }
            }
        }

        func fail(_ error: Error) {
            promise.fail(error)
        }
    }

    public init(
        host: String,
        port: Int,
        connectionKeepAlive: ConnectionKeepAlive?,
        logLevel: Logger.Level = .info
    ) {
        // We use EventLoopFuture<> as a result for most calls,
        // the problem here is the 'future' is tied to particular event loop,
        // and from SwiftNIO point of view it is an error if we fill the 'future'
        // while the event loop it is tied to is stopped.
        // We create the 'future' for the particular event loop, but that future
        // will be notified from another event loop (which used by ClientBootstrap)
        // The only way to workaround that issue now is to use an event loop group
        // with only one event loop.
        let eventLoopGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        impl = Impl(host, port, connectionKeepAlive, Self.makeTLS(for: host), logLevel, eventLoopGroup)
        agent = AgentEndpoint(impl)
        catalog = CatalogEndpoint(impl)
        health = HealthEndpoint(impl)
        kv = KeyValueEndpoint(impl)
        peering = PeeringEndpoint(impl)
        session = SessionEndpoint(impl)
        status = StatusEndpoint(impl)
    }

    public convenience init(
        host: String? = nil,
        port: Int? = nil,
        connectionKeepAlive: ConnectionKeepAlive? = defaultKeepAlive,
        logLevel: Logger.Level = .info
    ) {
        let host = host ?? Self.defaultHost
        self.init(
            host: host,
            port: port ?? Self.defaultPort(for: host),
            connectionKeepAlive: connectionKeepAlive,
            logLevel: logLevel
        )
    }

    static func parseAddress(_ address: String?) throws -> (host: String, port: Int) {
        if let address, !address.isEmpty {
            guard let colon = address.lastIndex(of: ":") else {
                return (address, Self.defaultPort(for: address))
            }

            let host = String(address[..<colon])
            if host.isEmpty {
                throw ConsulError.emptyHost
            }

            let str = address[address.index(after: colon)...]
            guard let port = Int(str) else {
                throw ConsulError.invalidPort(String(str))
            }
            guard (0...65_535).contains(port) else {
                throw ConsulError.portOutOfRange(String(str))
            }

            return (host, port)
        } else {
            return (Self.defaultHost, Self.defaultPort)
        }
    }

    public convenience init(
        address: String?,
        connectionKeepAlive: ConnectionKeepAlive? = defaultKeepAlive,
        logLevel: Logger.Level = .info
    ) throws {
        let (host, port) = try Self.parseAddress(address)
        self.init(host: host, port: port, connectionKeepAlive: connectionKeepAlive, logLevel: logLevel)
    }

    public func syncShutdown() throws {
        try impl.stopAcceptingRequests()?.wait()
        try impl.eventLoopGroup.syncShutdownGracefully()
    }

    /// For async callers: `syncShutdown()` parks its thread until a dispatch worker signals the end,
    /// which can deadlock a cooperative pool whose threads all wait like that.
    public func shutdown() async throws {
        try await impl.stopAcceptingRequests()?.get()
        try await impl.eventLoopGroup.shutdownGracefully()
    }
}

private final class HTTPHandler: @unchecked Sendable, ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let serverHost: String
    private let serverPort: Int
    private let requestMethod: HTTPMethod
    private let requestURI: String
    private let requestBody: ByteBuffer?
    private let handler: any ConsulResponseHandler
    private var responseStatus: HTTPResponseStatus?
    private var responseBody: ByteBuffer?
    private var consulIndex: Int?
    private let logger: Logger

    init(
        _ serverHost: String,
        _ serverPort: Int,
        requestMethod: HTTPMethod,
        requestURI: String,
        requestBody: ByteBuffer?,
        handler: any ConsulResponseHandler,
        _ logger: Logger
    ) {
        self.serverHost = serverHost
        self.serverPort = serverPort
        self.requestMethod = requestMethod
        self.requestURI = requestURI
        self.requestBody = requestBody
        self.responseBody = ByteBuffer()
        self.handler = handler
        self.logger = logger
    }

    func channelActive(context: ChannelHandlerContext) {
        logger.trace("\(logPrefix(context: context)): channelActive")

        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "\(serverHost):\(serverPort)")
        if let requestBody {
            headers.add(name: "Content-Length", value: "\(requestBody.readableBytes)")
        }

        let requestHead = HTTPRequestHead(version: .http1_1,
                                          method: requestMethod,
                                          uri: requestURI,
                                          headers: headers)

        context.write(wrapOutboundOut(.head(requestHead)), promise: nil)

        if let requestBody {
            context.write(wrapOutboundOut(.body(.byteBuffer(requestBody))), promise: nil)
        }

        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        logger.trace("\(logPrefix(context: context)): channelInactive")
        if responseBody != nil {
            handler.fail(ConsulError.error("Unexpected connection closed"))
            responseBody = nil
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let response = unwrapInboundIn(data)
        switch response {
        case let .head(responseHead):
            logger.trace("\(logPrefix(context: context)): channelRead: head: \(responseHead))")

            // store consul index from the header to propagate later to the response handler
            if let consulIndex = responseHead.headers.first(name: "X-Consul-Index") {
                self.consulIndex = Int(consulIndex)
            }

            self.responseStatus = responseHead.status
        case var .body(buffer):
            logger.trace("\(logPrefix(context: context)): channelRead: body \(buffer.readableBytes) bytes")
            responseBody?.writeBuffer(&buffer)
        case .end:
            logger.trace("\(logPrefix(context: context)): channelRead: end, close channel")
            if let responseStatus {
                if responseStatus == .ok {
                    if let responseBody = self.responseBody.take() {
                        handler.processResponse(responseBody, withIndex: consulIndex)
                    } else {
                        handler.fail(ConsulError.error("HTTP end without body"))
                    }
                } else {
                    if let responseBody = self.responseBody.take(),
                       let str = responseBody.getString(at: 0, length: responseBody.readableBytes) {
                        handler.fail(ConsulError.httpResponseError(responseStatus, str))
                    } else {
                        handler.fail(ConsulError.httpResponseError(responseStatus, nil))
                    }
                }
            } else {
                handler.fail(ConsulError.error("HTTP end without head"))
            }
            context.close(promise: nil)
        }
    }

    private func logPrefix(context: ChannelHandlerContext) -> String {
        let addr = (context.remoteAddress != nil)
            ? context.remoteAddress!.description
            : "\(serverHost):\(serverPort)"
        return "\(addr)/\(requestURI)"
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.debug("\(logPrefix(context: context)): \(error)")
        if responseBody != nil {
            handler.fail(error)
            responseBody = nil
        }
        context.close(promise: nil)
    }
}

extension Consul {
    static func requestURI(_ path: String, _ datacenter: String?, _ poll: Poll?) -> String? {
        var queryItems: [URLQueryItem] = []
        if let datacenter, !datacenter.isEmpty {
            queryItems.append(URLQueryItem(name: "dc", value: datacenter))
        }
        if let poll {
            queryItems.append(URLQueryItem(name: "index", value: "\(poll.index)"))
            if let wait = poll.wait {
                queryItems.append(URLQueryItem(name: "wait", value: wait))
            }
        }
        var components = URLComponents()
        components.path = path
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.string
    }
}
