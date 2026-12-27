import XCTest

final class ConnectionAlertTests: XCTestCase {
    private final class Harness {
        var enabled = true
        var records = [ConnectionRecord]()
        var sockets = [String: String]()
        var fetches = 0
        var lookups = 0
        var closed = [String]()
        var alerts = [(program: ConnectionProgramUsage, total: Int)]()
        var now = Date(timeIntervalSince1970: 1000)

        lazy var monitor = ConnectionAlertMonitor(dependencies: .init(
            isEnabled: { self.enabled },
            limit: { 10 },
            fetch: { self.fetches += 1; $0(self.records) },
            socketOwners: { self.lookups += 1; return self.sockets },
            close: { self.closed += $0 },
            alert: { self.alerts.append(($0, $1)) },
            now: { self.now }
        ))

        func open(_ count: Int, by program: String, host: String = "example.test") {
            records += (0 ..< count).map {
                ConnectionRecord(id: "\(program)-\($0)", processPath: "/bin/\(program)",
                                 sourceIP: "127.0.0.1", sourcePort: "\($0)", host: host)
            }
        }

        func run(seconds: Int) {
            for _ in 0 ..< seconds / 5 {
                now += 5
                monitor.sample()
            }
        }
    }

    func testBelowTheLimitNeverAlerts() {
        let harness = Harness()
        harness.open(10, by: "python")
        harness.run(seconds: 300)
        XCTAssertTrue(harness.alerts.isEmpty)
    }

    func testBriefSpikeDoesNotAlert() {
        let harness = Harness()
        harness.open(40, by: "python")
        harness.run(seconds: 15)
        harness.records = []
        harness.run(seconds: 5)
        harness.open(40, by: "python")
        harness.run(seconds: 15)
        XCTAssertTrue(harness.alerts.isEmpty)
    }

    func testSustainedExcessAlertsOnceAndNamesProgramAndHosts() {
        let harness = Harness()
        harness.open(12, by: "python", host: "a.test")
        harness.open(3, by: "curl", host: "b.test")
        harness.run(seconds: 3600)
        XCTAssertEqual(harness.alerts.count, 1)
        XCTAssertEqual(harness.alerts.first?.total, 15)
        XCTAssertEqual(harness.alerts.first?.program.name, "python")
        XCTAssertEqual(harness.alerts.first?.program.count, 12)
        XCTAssertEqual(harness.alerts.first?.program.hosts, [.init(name: "a.test", count: 12)])
    }

    func testSameProgramStaysQuietForTenMinutes() {
        let harness = Harness()
        harness.open(20, by: "python")
        harness.run(seconds: 30)
        harness.records = []
        harness.run(seconds: 5)
        harness.open(20, by: "python")
        harness.run(seconds: 300)
        XCTAssertEqual(harness.alerts.count, 1)
        harness.run(seconds: 300)
        XCTAssertEqual(harness.alerts.count, 2)
    }

    func testGapInSamplingRestartsTheWait() {
        var policy = ConnectionAlertPolicy()
        let start = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(policy.observe(total: 20, limit: 10, at: start))
        XCTAssertFalse(policy.observe(total: 20, limit: 10, at: start + 3600))
    }

    func testDisconnectClosesOnlyTheSelectedProgram() {
        let harness = Harness()
        harness.open(3, by: "python")
        harness.open(4, by: "curl")
        harness.monitor.disconnect(programKey: "/bin/python")
        XCTAssertEqual(harness.closed, ["python-0", "python-1", "python-2"])
    }

    func testOwnerIsRememberedAfterTheProgramCloses() {
        let harness = Harness()
        harness.records = (0 ..< 8).map {
            ConnectionRecord(id: "\($0)", processPath: "", sourceIP: "127.0.0.1", sourcePort: "\($0)", host: "h")
        }
        for port in 0 ..< 8 {
            harness.sockets[ConnectionAlertMonitor.socketKey(ip: "127.0.0.1", port: "\(port)")] = "/bin/python"
        }
        harness.run(seconds: 5)
        harness.sockets = [:]
        harness.monitor.disconnect(programKey: "/bin/python")
        XCTAssertEqual(harness.closed.count, 8)
    }

    func testOwnersAreNotLookedUpWhileWellBelowTheLimit() {
        let harness = Harness()
        harness.records = [ConnectionRecord(id: "1", processPath: "", sourceIP: "127.0.0.1",
                                            sourcePort: "1", host: "h")]
        harness.run(seconds: 60)
        XCTAssertEqual(harness.lookups, 0)
    }

    func testEachConnectionIsLookedUpOnlyOnce() {
        let harness = Harness()
        harness.records = (0 ..< 8).map {
            ConnectionRecord(id: "\($0)", processPath: "", sourceIP: "127.0.0.1", sourcePort: "\($0)", host: "h")
        }
        harness.run(seconds: 60)
        XCTAssertEqual(harness.lookups, 1)
    }

    func testDisabledAlertDoesNotSampleAtAll() {
        let harness = Harness()
        harness.open(40, by: "python")
        harness.enabled = false
        harness.monitor.refresh()
        XCTAssertFalse(harness.monitor.isRunning)
        harness.run(seconds: 60)
        XCTAssertEqual(harness.fetches, 0)

        harness.enabled = true
        harness.monitor.refresh()
        XCTAssertTrue(harness.monitor.isRunning)
        harness.enabled = false
        harness.monitor.refresh()
        XCTAssertFalse(harness.monitor.isRunning)
    }

    func testDashboardFileURLAndCorePathNameTheSameProgram() {
        XCTAssertEqual(ConnectionUsage.programKey("file:///Applications/A%20B.app/Contents/MacOS/A%20B"),
                       "/Applications/A B.app/Contents/MacOS/A B")
        XCTAssertNil(ConnectionUsage.programKey(""))
    }
}
