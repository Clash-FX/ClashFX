import Foundation

/// Pure helpers behind the "DNS Diagnostics" panel: parsing the core's
/// `/dns/query` answer and turning user input into a safe query name.
/// Nothing here performs I/O.

struct DNSQueryAnswer: Equatable {
    let name: String
    let type: Int
    let ttl: Int
    let data: String
}

struct DNSQueryResult: Equatable {
    /// DNS RCODE: 0 NOERROR, 2 SERVFAIL, 3 NXDOMAIN, 5 REFUSED.
    let status: Int
    let answers: [DNSQueryAnswer]

    var statusName: String {
        switch status {
        case 0: return "NOERROR"
        case 1: return "FORMERR"
        case 2: return "SERVFAIL"
        case 3: return "NXDOMAIN"
        case 4: return "NOTIMP"
        case 5: return "REFUSED"
        default: return "RCODE \(status)"
        }
    }

    /// NOERROR with no records. The core accepts such a reply from whichever
    /// upstream answers first and caches it, which is how a node hostname can
    /// end up "resolving" to nothing.
    var isEmptyAnswer: Bool { status == 0 && answers.isEmpty }
}

enum DNSDiagnostics {
    static let supportedRecordTypes = ["A", "AAAA", "CNAME", "TXT"]
    static let maximumNameLength = 253

    /// Accepts a bare host, a `host:port`, or a pasted URL and returns the host
    /// name to query, or nil when the input cannot be a DNS name.
    static func normalizedQueryName(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let range = text.range(of: "://") {
            text = String(text[range.upperBound...])
        }
        if let slash = text.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            text = String(text[..<slash])
        }
        if let at = text.lastIndex(of: "@") {
            text = String(text[text.index(after: at)...])
        }
        if let colon = text.lastIndex(of: ":"), !text.contains("]"), text.filter({ $0 == ":" }).count == 1 {
            text = String(text[..<colon])
        }
        while text.hasSuffix(".") { text.removeLast() }
        guard !text.isEmpty, text.utf8.count <= maximumNameLength else { return nil }

        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.contains(where: { $0.isEmpty || $0.utf8.count > 63 }) else { return nil }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_*")
        for label in labels {
            if label.unicodeScalars.contains(where: { !allowed.contains($0) }) { return nil }
            if label.hasPrefix("-") || label.hasSuffix("-") { return nil }
        }
        return text
    }

    static func parseQueryResponse(_ data: Data) -> DNSQueryResult? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let status = root["Status"] as? Int else { return nil }
        var answers: [DNSQueryAnswer] = []
        for entry in (root["Answer"] as? [[String: Any]]) ?? [] {
            guard let name = entry["name"] as? String,
                  let value = entry["data"] as? String else { continue }
            answers.append(DNSQueryAnswer(
                name: name,
                type: entry["type"] as? Int ?? 0,
                ttl: entry["TTL"] as? Int ?? 0,
                data: value
            ))
        }
        return DNSQueryResult(status: status, answers: answers)
    }

    /// Plain-text report for the panel. `explainEmpty` is the localized hint
    /// shown when the core answers with no records.
    static func report(name: String, type: String, result: DNSQueryResult, explainEmpty: String) -> String {
        var lines = ["\(name) \(type): \(result.statusName)"]
        if result.answers.isEmpty {
            lines.append(result.isEmptyAnswer ? explainEmpty : "-")
        } else {
            for answer in result.answers {
                lines.append("\(answer.name) \(answer.ttl)s \(answer.data)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

struct DNSQueryFailure: Error, Equatable {
    let statusCode: Int?
    let message: String
}
