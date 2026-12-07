import XCTest

/// Pure logic only: no sockets, no REST calls, no running core.
final class DNSDiagnosticsTests: XCTestCase {
    // MARK: query name normalisation

    func testNormalizesBareHostPortAndPastedURL() {
        XCTAssertEqual(DNSDiagnostics.normalizedQueryName(" node.example.com "), "node.example.com")
        XCTAssertEqual(DNSDiagnostics.normalizedQueryName("node.example.com:443"), "node.example.com")
        XCTAssertEqual(DNSDiagnostics.normalizedQueryName("https://node.example.com:8443/path?x=1"), "node.example.com")
        XCTAssertEqual(DNSDiagnostics.normalizedQueryName("user:pw@node.example.com"), "node.example.com")
        XCTAssertEqual(DNSDiagnostics.normalizedQueryName("node.example.com."), "node.example.com")
    }

    func testRejectsInputThatCannotBeADNSName() {
        for bad in ["", "   ", "a b.com", "-bad.com", "bad-.com", "a..com", "exa$mple.com",
                    String(repeating: "a", count: 64) + ".com",
                    String(repeating: "a.", count: 130) + "com"] {
            XCTAssertNil(DNSDiagnostics.normalizedQueryName(bad), bad)
        }
    }

    // MARK: response parsing

    func testParsesAnswerRecords() throws {
        let json = #"{"Status":0,"Answer":[{"name":"a.example.com.","type":1,"TTL":30,"data":"1.2.3.4"}]}"#
        let result = try XCTUnwrap(DNSDiagnostics.parseQueryResponse(Data(json.utf8)))
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.answers, [DNSQueryAnswer(name: "a.example.com.", type: 1, ttl: 30, data: "1.2.3.4")])
        XCTAssertFalse(result.isEmptyAnswer)
    }

    func testNoErrorWithoutAnswerIsAnEmptyAnswer() throws {
        let result = try XCTUnwrap(DNSDiagnostics.parseQueryResponse(Data(#"{"Status":0}"#.utf8)))
        XCTAssertTrue(result.isEmptyAnswer)
        XCTAssertEqual(result.statusName, "NOERROR")
    }

    func testNXDomainIsNotReportedAsEmptyAnswer() throws {
        let result = try XCTUnwrap(DNSDiagnostics.parseQueryResponse(Data(#"{"Status":3}"#.utf8)))
        XCTAssertFalse(result.isEmptyAnswer)
        XCTAssertEqual(result.statusName, "NXDOMAIN")
    }

    func testMalformedAndErrorBodiesAreNotParsed() {
        XCTAssertNil(DNSDiagnostics.parseQueryResponse(Data("not json".utf8)))
        XCTAssertNil(DNSDiagnostics.parseQueryResponse(Data(#"{"message":"DNS section is disabled"}"#.utf8)))
    }

    func testReportShowsHintOnlyForEmptyAnswers() {
        let empty = DNSQueryResult(status: 0, answers: [])
        XCTAssertTrue(DNSDiagnostics.report(name: "n.example", type: "A", result: empty, explainEmpty: "HINT").contains("HINT"))
        let nx = DNSQueryResult(status: 3, answers: [])
        XCTAssertFalse(DNSDiagnostics.report(name: "n.example", type: "A", result: nx, explainEmpty: "HINT").contains("HINT"))
    }

    // MARK: steady-state watchdog policy

    private let nodeResolution = ProxyPathVerdict.failing(.nodeResolution)

    func testSingleFailingVerdictDoesNotEscalate() {
        var policy = ProxyPathWatchdogPolicy(recoveryCooldown: 1800)
        XCTAssertFalse(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 0)))
    }

    func testTwoConsecutiveNodeResolutionFailuresEscalate() {
        var policy = ProxyPathWatchdogPolicy(recoveryCooldown: 1800)
        XCTAssertFalse(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 0)))
        XCTAssertTrue(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 120)))
    }

    func testAHealthyVerdictBreaksTheStreak() {
        var policy = ProxyPathWatchdogPolicy(recoveryCooldown: 1800)
        XCTAssertFalse(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 0)))
        XCTAssertFalse(policy.shouldEscalate(verdict: .healthy, now: Date(timeIntervalSince1970: 120)))
        XCTAssertFalse(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 240)))
    }

    func testOnlyNodeResolutionEscalates() {
        var policy = ProxyPathWatchdogPolicy(recoveryCooldown: 1800)
        for kind in [ProxyPathFailureKind.unreachable, .unknown] {
            for tick in 0 ..< 4 {
                XCTAssertFalse(policy.shouldEscalate(verdict: .failing(kind), now: Date(timeIntervalSince1970: Double(tick) * 120)))
            }
        }
        XCTAssertFalse(policy.shouldEscalate(verdict: .noSample, now: Date(timeIntervalSince1970: 1000)))
    }

    func testEscalationIsRateLimitedByTheCooldown() {
        var policy = ProxyPathWatchdogPolicy(recoveryCooldown: 1800)
        _ = policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 120)))
        // Still failing, but inside the cooldown.
        XCTAssertFalse(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 240)))
        XCTAssertFalse(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 360)))
        // The fault persisted through the cooldown, so the first check after it
        // ends escalates again, and the cooldown then restarts.
        XCTAssertTrue(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 2000)))
        XCTAssertFalse(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 2120)))
        XCTAssertFalse(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 2240)))
    }

    func testResetForgetsTheStreak() {
        var policy = ProxyPathWatchdogPolicy(recoveryCooldown: 1800)
        _ = policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 0))
        policy.reset()
        XCTAssertFalse(policy.shouldEscalate(verdict: nodeResolution, now: Date(timeIntervalSince1970: 120)))
    }

    // MARK: validator failure log line

    func testFailureLogLineKeepsValidatorOutputRedactedAndBounded() {
        let line = RuntimeConfigValidationRunner.failureLogLine(
            exitCode: 1,
            output: "Parse config error: bad\nsubscription https://example.com/sub?token=SECRET123 failed\n"
        )
        XCTAssertTrue(line.contains("exit_code=1"))
        XCTAssertTrue(line.contains("Parse config error"))
        XCTAssertFalse(line.contains("SECRET123"))
        XCTAssertFalse(line.contains("\n"))

        let huge = RuntimeConfigValidationRunner.failureLogLine(exitCode: 2, output: String(repeating: "x", count: 50_000))
        XCTAssertLessThan(huge.count, 1_000)
    }

    func testFailureLogLineShortensTheHomeDirectory() {
        let line = RuntimeConfigValidationRunner.failureLogLine(
            exitCode: 1,
            output: "Parse config error: path is not subpath: \(NSHomeDirectory())/.config/clashfx/dashboard"
        )
        XCTAssertFalse(line.contains(NSHomeDirectory()))
        XCTAssertTrue(line.contains("~/.config/clashfx/dashboard"))
    }

    func testFailureLogLineMarksEmptyOutput() {
        XCTAssertTrue(RuntimeConfigValidationRunner.failureLogLine(exitCode: 1, output: " \n").contains("<empty>"))
    }
}
