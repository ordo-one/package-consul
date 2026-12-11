import ConsulServiceDiscovery
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Testing

struct ConsulShutdownTests {
    @Test
    func shutdownReturnsAndASecondOneIsHarmless() async throws {
        let consul = Consul()
        try await consul.shutdown()
        try await consul.shutdown()
    }

    @Test
    func shutdownWaitsForAnInFlightConnect() async throws {
        // NIO only warns on a task scheduled on a dead loop; strict mode makes it crash. Read once, on first such task.
        setenv("SWIFTNIO_STRICT", "1", 1)
        for _ in 0..<100 {
            // Nothing listens on port 1, so the connect fails right after the address lookup.
            let consul = Consul(host: "127.0.0.1", port: 1)
            try await confirmation { failed in
                consul.status.leader().whenFailure { _ in failed() }
                try await consul.shutdown()
            }
        }
    }
}
