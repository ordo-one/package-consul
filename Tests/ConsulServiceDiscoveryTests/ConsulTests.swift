@testable import ConsulServiceDiscovery
import class NIOCore.EventLoopFuture
import NIOPosix
import XCTest

final class ConsulTests: XCTestCase {
    func testAgentSelf() throws {
        let consul = Consul()
        let agentSelf = try consul.agent.`self`().wait()
        XCTAssertFalse(agentSelf.config.datacenter.isEmpty)
        XCTAssertFalse(agentSelf.config.nodeName.isEmpty)
        XCTAssertFalse(agentSelf.config.version.isEmpty)
        try consul.syncShutdown()
    }

    func testCatalogDatacenters() throws {
        let consul = Consul()
        let datacenters = try consul.catalog.datacenters().wait()
        XCTAssertFalse(datacenters.isEmpty)
        try consul.syncShutdown()
    }

    func testPeeringList() throws {
        let consul = Consul()
        _ = try consul.peering.list().wait()
        try consul.syncShutdown()
    }

    func testPeeringListPoll() throws {
        let consul = Consul()
        let (index, _) = try consul.peering.list().wait()
        let (newIndex, _) = try consul.peering.list(poll: Consul.Poll(index: index, wait: "1s")).wait()
        XCTAssertGreaterThanOrEqual(newIndex, index)
        try consul.syncShutdown()
    }

    func testRegisterDeregister() throws {
        let consul = Consul()

        let serviceName = "test_service"
        let processInfo = ProcessInfo.processInfo
        let serviceID = "\(processInfo.hostName)-\(processInfo.processIdentifier)-\(serviceName)-\(#line)"

        let check = Check(deregisterCriticalServiceAfter: "1m", name: "\(serviceName)-health-check", status: .passing, ttl: "30s")
        let service = Service(checks: [check], id: serviceID, name: serviceName, port: 12_345)

        let registerFuture = consul.agent.registerService(service)
        try registerFuture.wait()

        do {
            let servicesFuture = consul.catalog.services()
            let services = try servicesFuture.wait()
            XCTAssertTrue(services.contains(where: { $0 == serviceName }))
        }

        do {
            let (index, services) = try consul.catalog.services(poll: Consul.Poll(index: 0)).wait()
            XCTAssertTrue(services.contains(serviceName))
            let start = ContinuousClock.now
            let (nextIndex, _) = try consul.catalog.services(poll: Consul.Poll(index: index, wait: "1s")).wait()
            // Parallel tests share the agent and may change the catalog, which ends the wait early with a new index.
            XCTAssertTrue(nextIndex != index || ContinuousClock.now - start > .milliseconds(500))
        }

        do {
            let nodesFuture = consul.catalog.nodes(withService: serviceName)
            let (_, services) = try nodesFuture.wait()
            let service = services.first(where: { ($0.serviceName == serviceName) && ($0.serviceID == serviceID) })
            XCTAssertNotNil(service)
        }

        let deregisterFuture = consul.agent.deregisterServiceID(serviceID)
        try deregisterFuture.wait()

        try consul.syncShutdown()
    }

    func testHealthStateAndNodeServices() throws {
        let consul = Consul()

        let serviceName = "test_service"
        let processInfo = ProcessInfo.processInfo
        let serviceID = "\(processInfo.hostName)-\(processInfo.processIdentifier)-\(serviceName)-\(#line)"

        addTeardownBlock { XCTAssertNoThrow(try consul.syncShutdown()) }

        let check = Check(deregisterCriticalServiceAfter: "1m", name: "\(serviceName)-health-check", status: .passing, ttl: "30s")
        let service = Service(checks: [check], id: serviceID, meta: ["key": "value"], name: serviceName, port: 12_345)
        try consul.agent.registerService(service).wait()
        addTeardownBlock { XCTAssertNoThrow(try consul.agent.deregisterServiceID(serviceID).wait()) }
        let portlessID = "\(serviceID)-portless"
        try consul.agent.registerService(Service(id: portlessID, name: "\(serviceName)-portless")).wait()
        addTeardownBlock { XCTAssertNoThrow(try consul.agent.deregisterServiceID(portlessID).wait()) }

        let nodeName = try consul.agent.`self`().wait().config.nodeName

        do {
            let (_, checks) = try consul.health.state().wait()
            let check = checks.first { $0.serviceID == serviceID }
            XCTAssertEqual(check?.status, Status.passing.rawValue)
            XCTAssertEqual(check?.node, nodeName)
            XCTAssertEqual(check?.serviceName, serviceName)

            let (index, critical) = try consul.health.state(.critical).wait()
            XCTAssertFalse(critical.contains { $0.serviceID == serviceID })

            // Parallel tests may change critical checks and end the wait early, hence either condition.
            let start = ContinuousClock.now
            let (newIndex, _) = try consul.health.state(.critical, poll: Consul.Poll(index: index, wait: "1s")).wait()
            XCTAssertTrue(newIndex != index || ContinuousClock.now - start > .milliseconds(500))
        }

        do {
            let (_, nodeServices) = try consul.catalog.services(onNode: nodeName).wait()
            XCTAssertEqual(nodeServices?.node.name, nodeName)
            let registered = nodeServices?.services.first { $0.id == serviceID }
            XCTAssertEqual(registered?.name, serviceName)
            XCTAssertEqual(registered?.port, 12_345)
            XCTAssertEqual(registered?.meta?["key"], "value")
            let portless = nodeServices?.services.first { $0.id == portlessID }
            XCTAssertNotNil(portless)
            XCTAssertNil(portless?.port)
        }

        do {
            let (_, nodeServices) = try consul.catalog.services(onNode: "no-such-node-\(#line)").wait()
            XCTAssertNil(nodeServices)
        }
    }

    func testHealthCheckDecodesCustomStatus() throws {
        let json = Data(#"{"Node": "n1", "CheckID": "c1", "Name": "c", "Status": "maintenance", "ServiceID": "", "ServiceName": ""}"#.utf8)
        let check = try JSONDecoder().decode(HealthCheck.self, from: json)
        XCTAssertEqual(check.status, "maintenance")
        XCTAssertNil(Status(rawValue: check.status))
    }

    func testHealthCheckError() async throws {
        // Try to update health status for service which has not been registered.
        let consul = Consul()

        let serviceName = "test_service"
        let processInfo = ProcessInfo.processInfo
        let serviceID = "\(processInfo.hostName)-\(processInfo.processIdentifier)-\(serviceName)-\(#line)"

        let checkID = "service:\(serviceID)"
        let future = consul.agent.check(checkID, status: .passing)
        let (stream, continuation) = AsyncStream.makeStream(of: Result<Void, Error>.self)

        future.whenComplete { result in
            continuation.yield(result)
        }

        for await result in stream {
            switch result {
            case .success:
                XCTFail("check update unexpectedly succeeded")
            case let .failure(error):
                if let error = error as? ConsulError,
                   case let .httpResponseError(responseStatus, _) = error,
                   responseStatus == .notFound {
                    // expected error
                } else {
                    XCTFail("unexpected error \(error)")
                }
            }
            break
        }

        try await consul.shutdown()
    }

    func testSC1936NonJsonResponseFromConsul() throws {
        let consul = Consul()
        let check = {
            let future = consul.catalog.nodes(withService: "")
            _ = try future.wait()
        }
        XCTAssertThrowsError(try check())
        try consul.syncShutdown()
    }

    func testKV() throws {
        let testValue = "test-value"
        let consul = Consul()

        let processInfo = ProcessInfo.processInfo
        let testKey = "test-key-\(processInfo.hostName)-\(processInfo.processIdentifier)"
        let future1 = consul.kv.updateValue(testValue, forKey: testKey)
        _ = try future1.wait()

        let future2 = consul.kv.keys()
        let keys2 = try future2.wait()
        XCTAssertTrue(keys2.contains(where: { $0 == testKey }))

        let future3 = consul.kv.valueForKey(testKey)
        let value = try XCTUnwrap(future3.wait(), "value is unexpectedly empty")

        let valueValue = try XCTUnwrap(value.value, "value.value is unexpectedly empty")
        XCTAssertEqual(valueValue, testValue)

        let future4 = consul.kv.removeValue(forKey: testKey)
        _ = try future4.wait()

        let future5 = consul.kv.keys()
        let keys5 = try future5.wait()
        XCTAssertFalse(keys5.contains(where: { $0 == testKey }))

        try consul.syncShutdown()
    }

    func testKVDoesNotExist() throws {
        let consul = Consul()
        let testKey = "test-key-does-not-exist"
        let future = consul.kv.valueForKey(testKey)
        let value = try future.wait()
        XCTAssertNil(value)
        try consul.syncShutdown()
    }

    func testKVLock() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let consul = Consul()

        let session1 = Session(lockDelay: 1 * 1_000_000_000, ttl: "10s")
        let session1Future = consul.session.create(session1)
        let session1Id = try session1Future.wait()
        // print("session1=\(session1Id)")

        let session2 = Session(lockDelay: 1 * 1_000_000_000, ttl: "10s")
        let session2Future = consul.session.create(session2)
        let session2Id = try session2Future.wait()
        // print("session2=\(session2Id)")

        let key = "key1-\(pid)"
        let update1Future = consul.kv.updateValue("value1", forKey: key, lockOp: .acquire(session1Id))
        let update1Result = try update1Future.wait()
        XCTAssertTrue(update1Result)

        let update2Future = consul.kv.updateValue("value2", forKey: key, lockOp: .acquire(session2Id))
        let update2Result = try update2Future.wait()
        XCTAssertFalse(update2Result)

        let removeValueFuture = consul.kv.removeValue(forKey: key)
        let removeValueResult = try removeValueFuture.wait()
        XCTAssertTrue(removeValueResult)

        let renewFuture = consul.session.renew(session1Id)
        let renewResult = try renewFuture.wait()
        // print("\(renewResult)")
        XCTAssertEqual(renewResult.lockDelay!.ns, 1_000_000_000)
        XCTAssertEqual(renewResult.ttl, "10s")
    }

    func testParseAddress() throws {
        var (host, port): (String, Int)

        (host, port) = try Consul.parseAddress(nil)
        XCTAssertEqual(host, Consul.defaultHost)
        XCTAssertEqual(port, Consul.defaultPort)

        (host, port) = try Consul.parseAddress("")
        XCTAssertEqual(host, Consul.defaultHost)
        XCTAssertEqual(port, Consul.defaultPort)

        (host, port) = try Consul.parseAddress("localhost")
        XCTAssertEqual(host, "localhost")
        XCTAssertEqual(port, Consul.defaultPort(for: "localhost"))

        (host, port) = try Consul.parseAddress("localhost:12345")
        XCTAssertEqual(host, "localhost")
        XCTAssertEqual(port, 12_345)

        (host, port) = try Consul.parseAddress("192.168.1.1")
        XCTAssertEqual(host, "192.168.1.1")
        XCTAssertEqual(port, Consul.defaultPort(for: "192.168.1.1"))

        XCTAssertThrowsError(try Consul.parseAddress(":8500")) { error in
            guard let error = error as? ConsulError, case .emptyHost = error else {
                XCTFail("expected ConsulError.emptyHost, got \(error)")
                return
            }
        }

        XCTAssertThrowsError(try Consul.parseAddress("localhost:")) { error in
            guard let error = error as? ConsulError, case let .invalidPort(value) = error else {
                XCTFail("expected ConsulError.invalidPort, got \(error)")
                return
            }
            XCTAssertEqual(value, "")
        }

        XCTAssertThrowsError(try Consul.parseAddress("localhost:abc")) { error in
            guard let error = error as? ConsulError, case let .invalidPort(value) = error else {
                XCTFail("expected ConsulError.invalidPort, got \(error)")
                return
            }
            XCTAssertEqual(value, "abc")
        }

        XCTAssertThrowsError(try Consul.parseAddress("localhost:999999")) { error in
            guard let error = error as? ConsulError, case let .portOutOfRange(value) = error else {
                XCTFail("expected ConsulError.portOutOfRange, got \(error)")
                return
            }
            XCTAssertEqual(value, "999999")
        }
    }
}

final class ConsulTLSSelectionTests: XCTestCase {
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
        for (host, port, tls) in [("consul.example.com", nil, true), ("consul.example.com", 8_500, false),
                                  ("192.168.1.1", nil, false)] as [(String, Int?, Bool)] {
            let consul = Consul(host: host, port: port)
            XCTAssertEqual(consul.usesTLS, tls, "\(host):\(port.map(String.init) ?? "-")")
            try consul.syncShutdown()
        }
        setEnvForTest("CONSUL_TLS_SERVER_NAME", "10.0.0.1")
        XCTAssertNil(Consul.makeTLS(for: "consul.example.com").serverName)
    }
}
