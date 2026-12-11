import Foundation
import NIOCore

public extension Consul {
    struct HealthEndpoint: Sendable {
        private let impl: Impl

        /// Returns the checks in `state`, or every check when `state` is `nil`.
        /// - Returns: The `X-Consul-Index` header, to pass as `Poll.index` to block on the same query, and the checks.
        /// [apidoc]: https://developer.hashicorp.com/consul/api-docs/health#list-checks-in-state
        public func state(
            _ state: Status? = nil,
            inDatacenter datacenter: String? = nil,
            poll: Poll? = nil
        ) -> EventLoopFuture<(Int, [HealthCheck])> {
            let promise = impl.makePromise(of: (Int, [HealthCheck]).self)
            if let requestURI = Consul.requestURI("/v1/health/state/\(state?.rawValue ?? "any")", datacenter, poll) {
                impl.request(method: .GET, uri: requestURI, body: nil, handler: IndexedResponseHandler(promise))
            } else {
                promise.fail(ConsulError.error("Can not build Consul API request string"))
            }
            return promise.futureResult
        }
    }
}

extension Consul.HealthEndpoint {
    init(_ impl: Consul.Impl) {
        self.impl = impl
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
