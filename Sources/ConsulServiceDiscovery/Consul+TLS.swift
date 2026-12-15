import Foundation
import NIOCore
import NIOSSL

extension URL {
    // URL schemes are case-insensitive; Foundation keeps the case as written.
    var isHTTPS: Bool { scheme?.lowercased() == "https" }
}

extension Consul {
    // The consul CLI treats an empty variable as unset.
    static var environment: [String: String] {
        ProcessInfo.processInfo.environment.filter { !$0.value.isEmpty }
    }

    static var urlFromEnv: URL? {
        guard let consulHTTPAddress = environment["CONSUL_HTTP_ADDR"] else {
            return nil
        }

        let urlString = consulHTTPAddress.contains("://") ? consulHTTPAddress : "http://\(consulHTTPAddress)"

        return URL(string: urlString)
    }

    static func defaultPort(for host: String) -> Int {
        guard let url = envURL(matching: host) else { return defaultHTTPPort }
        return url.port ?? (url.isHTTPS ? defaultHTTPSPort : defaultHTTPPort)
    }

    // Consul agent `ports.http` and `ports.https` defaults.
    static let defaultHTTPPort = 8_500
    static let defaultHTTPSPort = 8_501

    // TLS only for the host and port an `https` `CONSUL_HTTP_ADDR` names.
    static func usesTLS(for host: String, port: Int) -> Bool {
        envURL(matching: host)?.isHTTPS == true && port == defaultPort(for: host)
    }

    private static func envURL(matching host: String) -> URL? {
        // Compares IP literals in normalized form: Foundation drops IPv6 brackets.
        let key = { (host: String) in ipAddress(host) ?? host.lowercased() }
        return urlFromEnv.flatMap { $0.host.map(key) == key(host) ? $0 : nil }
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
    static func makeTLS(for host: String) -> TLS {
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
        let name = env["CONSUL_TLS_SERVER_NAME"] ?? host
        return TLS(context: context, serverName: ipAddress(name) == nil ? name : nil)
    }
}
