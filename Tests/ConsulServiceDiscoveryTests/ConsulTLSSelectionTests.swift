@testable import ConsulServiceDiscovery
import Foundation
import XCTest

final class ConsulTLSSelectionTests: XCTestCase {
    private func assertTLS(_ expected: Bool, host: String, port: Int? = nil, line: UInt = #line) throws {
        let consul = Consul(host: host, port: port)
        XCTAssertEqual(consul.usesTLS, expected, host, line: line)
        try consul.syncShutdown()
    }

    private func setEnvForTest(_ name: String, _ value: String) {
        let saved = ProcessInfo.processInfo.environment[name]
        setenv(name, value, 1)
        addTeardownBlock {
            if let saved { setenv(name, saved, 1) } else { unsetenv(name) }
        }
    }

    func testPlainHTTPUnlessEnvAddressIsHTTPS() throws {
        let envOverrides = Consul.urlFromEnv.map { $0.isHTTPS || ($0.port ?? Consul.defaultHTTPPort) != Consul.defaultHTTPPort } ?? false
        try XCTSkipIf(envOverrides || Consul.environment["CONSUL_TLS_SERVER_NAME"] != nil,
                      "CONSUL_HTTP_ADDR or CONSUL_TLS_SERVER_NAME overrides the defaults under test")
        for host in ["localhost", "127.0.0.1", "192.168.1.1", "consul.example.com"] {
            let consul = Consul(host: host)
            XCTAssertFalse(consul.usesTLS, host)
            XCTAssertEqual(consul.serverPort, 8_500, host)
            try consul.syncShutdown()
        }
        XCTAssertNil(Consul.makeTLS(for: "192.168.1.1").serverName)
        XCTAssertNil(Consul.makeTLS(for: "[2001:db8::1]").serverName)
        XCTAssertEqual(Consul.makeTLS(for: "consul.example.com").serverName, "consul.example.com")
    }

    func testTLSForHostAndPortOfHTTPSEnvAddress() throws {
        setEnvForTest("CONSUL_HTTP_ADDR", "https://consul.example.com")
        try assertTLS(true, host: "consul.example.com")
        try assertTLS(false, host: "consul.example.com", port: 8_500)
        try assertTLS(false, host: "192.168.1.1")
        setEnvForTest("CONSUL_TLS_SERVER_NAME", "10.0.0.1")
        XCTAssertNil(Consul.makeTLS(for: "consul.example.com").serverName)
    }
}
