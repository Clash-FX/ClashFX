import XCTest

/// Pure dictionary transformations only: no prompts, no I/O, no core.
final class NodeHostnameDNSPolicyTests: XCTestCase {
    private let publicResolvers = NodeHostnameDNSPolicy.publicResolvers

    private func root(dnsEnable: Bool = true, resolver: Any? = nil) -> [String: Any] {
        var dns: [String: Any] = ["enable": dnsEnable, "nameserver": ["https://example.invalid/dns-query"]]
        if let resolver { dns[NodeHostnameDNSPolicy.key] = resolver }
        return ["dns": dns, "proxies": []]
    }

    private func resolver(in root: [String: Any]) -> Any? {
        (root["dns"] as? [String: Any])?[NodeHostnameDNSPolicy.key]
    }

    func testDisabledSettingNeverChangesAnything() {
        var config = root(resolver: ["udp://127.0.0.1:7874"])
        let before = config as NSDictionary
        XCTAssertEqual(NodeHostnameDNSPolicy.apply(to: &config, profileID: "p", enabled: false, confirmedFingerprint: ""), .notApplicable)
        XCTAssertEqual(config as NSDictionary, before)
    }

    func testConfigurationWithoutActiveDNSIsLeftAlone() {
        var noSection: [String: Any] = ["proxies": []]
        XCTAssertEqual(NodeHostnameDNSPolicy.apply(to: &noSection, profileID: "p", enabled: true, confirmedFingerprint: ""), .notApplicable)
        XCTAssertNil(noSection["dns"])

        var disabled = root(dnsEnable: false)
        XCTAssertEqual(NodeHostnameDNSPolicy.apply(to: &disabled, profileID: "p", enabled: true, confirmedFingerprint: ""), .notApplicable)
        XCTAssertNil(resolver(in: disabled))
    }

    func testMissingOrEmptyResolverIsFilledWithoutAsking() {
        for existing: Any? in [nil, [String](), [""], "  "] {
            var config = root(resolver: existing)
            XCTAssertEqual(NodeHostnameDNSPolicy.apply(to: &config, profileID: "p", enabled: true, confirmedFingerprint: ""), .applied)
            XCTAssertEqual(resolver(in: config) as? [String], publicResolvers)
        }
    }

    func testOtherDNSKeysSurvive() {
        var config = root()
        _ = NodeHostnameDNSPolicy.apply(to: &config, profileID: "p", enabled: true, confirmedFingerprint: "")
        let dns = config["dns"] as? [String: Any]
        XCTAssertEqual(dns?["nameserver"] as? [String], ["https://example.invalid/dns-query"])
        XCTAssertEqual(dns?["enable"] as? Bool, true)
        XCTAssertNotNil(config["proxies"])
    }

    func testAlreadyUsingThePublicResolversIsRecognised() {
        var config = root(resolver: publicResolvers)
        XCTAssertEqual(NodeHostnameDNSPolicy.apply(to: &config, profileID: "p", enabled: true, confirmedFingerprint: ""), .alreadyApplied)
    }

    func testSubscriptionResolverIsNotReplacedWithoutConfirmation() {
        var config = root(resolver: ["udp://127.0.0.1:7874"])
        let decision = NodeHostnameDNSPolicy.apply(to: &config, profileID: "p", enabled: true, confirmedFingerprint: "")
        guard case let .needsConfirmation(fingerprint, value) = decision else {
            return XCTFail("expected needsConfirmation, got \(decision)")
        }
        XCTAssertEqual(value, ["udp://127.0.0.1:7874"])
        XCTAssertEqual(fingerprint, NodeHostnameDNSPolicy.fingerprint(profileID: "p", value: value))
        XCTAssertEqual(resolver(in: config) as? [String], ["udp://127.0.0.1:7874"], "must not be modified")
    }

    func testConfirmedFingerprintAllowsTheReplacement() {
        let value = ["udp://127.0.0.1:7874"]
        let confirmed = NodeHostnameDNSPolicy.fingerprint(profileID: "p", value: value)
        var config = root(resolver: value)
        XCTAssertEqual(NodeHostnameDNSPolicy.apply(to: &config, profileID: "p", enabled: true, confirmedFingerprint: confirmed), .applied)
        XCTAssertEqual(resolver(in: config) as? [String], publicResolvers)
    }

    func testConfirmationDoesNotCarryToAnotherSubscriptionOrAChangedValue() {
        let value = ["udp://127.0.0.1:7874"]
        let confirmed = NodeHostnameDNSPolicy.fingerprint(profileID: "p", value: value)

        var otherProfile = root(resolver: value)
        if case .needsConfirmation = NodeHostnameDNSPolicy.apply(to: &otherProfile, profileID: "other", enabled: true, confirmedFingerprint: confirmed) {} else {
            XCTFail("another subscription must be asked again")
        }

        var changed = root(resolver: ["udp://127.0.0.1:9999"])
        if case .needsConfirmation = NodeHostnameDNSPolicy.apply(to: &changed, profileID: "p", enabled: true, confirmedFingerprint: confirmed) {} else {
            XCTFail("a changed value must be asked again")
        }
    }

    func testResolverValueShapes() {
        var asAnyList = root(resolver: ["udp://10.0.0.1"] as [Any])
        if case .needsConfirmation = NodeHostnameDNSPolicy.apply(to: &asAnyList, profileID: "p", enabled: true, confirmedFingerprint: "") {} else {
            XCTFail("[Any] list of strings must be read")
        }
        var single = root(resolver: "udp://10.0.0.1")
        if case .needsConfirmation = NodeHostnameDNSPolicy.apply(to: &single, profileID: "p", enabled: true, confirmedFingerprint: "") {} else {
            XCTFail("a single string must be read")
        }
    }

    func testFingerprintIsStableAndSensitiveToOrderAndProfile() {
        let a = NodeHostnameDNSPolicy.fingerprint(profileID: "p", value: ["x", "y"])
        XCTAssertEqual(a, NodeHostnameDNSPolicy.fingerprint(profileID: "p", value: ["x", "y"]))
        XCTAssertNotEqual(a, NodeHostnameDNSPolicy.fingerprint(profileID: "p", value: ["y", "x"]))
        XCTAssertNotEqual(a, NodeHostnameDNSPolicy.fingerprint(profileID: "q", value: ["x", "y"]))
        XCTAssertEqual(a.count, 64)
    }
}
