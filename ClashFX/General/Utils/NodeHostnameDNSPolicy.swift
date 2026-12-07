import CommonCrypto
import Foundation

/// Opt-in override of `dns.proxy-server-nameserver`, the resolver the core uses
/// for the host names of proxy nodes.
///
/// Many subscriptions point it back at the core's own DNS listener, which in
/// turn asks the provider's DoH servers. When one of those answers a node host
/// name with an empty NOERROR reply the core accepts it (first reply wins) and
/// every node stops connecting. Mainstream clients keep this resolver separate
/// from the provider's, defaulting to public resolvers, and never replace a
/// subscription's own value without the user agreeing to that subscription.
/// This policy does the same: nothing changes unless the user enabled it, and a
/// subscription that sets its own resolver is only overridden after the user
/// confirmed that exact value.
enum NodeHostnameDNSPolicy {
    /// Plain IPs: no bootstrap lookup, reachable without any proxy.
    static let publicResolvers = ["223.5.5.5", "119.29.29.29"]
    static let key = "proxy-server-nameserver"

    enum Decision: Equatable {
        /// Setting is off, or the configuration has no active DNS section.
        case notApplicable
        /// The configuration already uses exactly the public resolvers.
        case alreadyApplied
        /// Written into the configuration.
        case applied
        /// The subscription sets its own value and the user has not confirmed
        /// it. Nothing was changed; ask the user, then store `fingerprint`.
        case needsConfirmation(fingerprint: String, subscriptionValue: [String])
    }

    @discardableResult
    static func apply(
        to root: inout [String: Any],
        profileID: String,
        enabled: Bool,
        confirmedFingerprint: String
    ) -> Decision {
        guard enabled,
              var dns = root["dns"] as? [String: Any],
              (dns["enable"] as? Bool) == true else { return .notApplicable }

        let existing = resolverList(dns[key])
        if existing == publicResolvers { return .alreadyApplied }
        if !existing.isEmpty {
            let fingerprint = fingerprint(profileID: profileID, value: existing)
            guard !confirmedFingerprint.isEmpty, confirmedFingerprint == fingerprint else {
                return .needsConfirmation(fingerprint: fingerprint, subscriptionValue: existing)
            }
        }
        dns[key] = publicResolvers
        root["dns"] = dns
        return .applied
    }

    /// Identifies "this subscription's own value", so a confirmation stops
    /// applying as soon as the subscription changes it.
    static func fingerprint(profileID: String, value: [String]) -> String {
        var data = Data(profileID.utf8)
        data.append(0)
        data.append(Data(value.joined(separator: "\n").utf8))
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(data.count), &digest) }
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func resolverList(_ value: Any?) -> [String] {
        let raw: [String]
        switch value {
        case let list as [String]: raw = list
        case let list as [Any]: raw = list.compactMap { $0 as? String }
        case let single as String: raw = [single]
        default: raw = []
        }
        return raw
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}
