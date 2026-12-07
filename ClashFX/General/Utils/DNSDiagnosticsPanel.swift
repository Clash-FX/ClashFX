import Cocoa

/// "DNS Diagnostics…" in the Help menu: query the core's resolver and clear its
/// caches without restarting anything. Every action is a single REST call to the
/// running core; nothing is started, rebound or reconfigured.
enum DNSDiagnosticsPanel {
    private static var isPresented = false

    static func present() {
        guard !isPresented else { return }
        guard ConfigManager.shared.isRunning else {
            let alert = NSAlert()
            alert.messageText = NSLocalizedString("DNS Diagnostics", comment: "")
            alert.informativeText = NSLocalizedString("The proxy core is not running.", comment: "")
            alert.addButton(withTitle: NSLocalizedString("Close", comment: ""))
            alert.runModal()
            return
        }
        isPresented = true
        show(domain: "", report: nil)
    }

    private enum Choice: Int {
        case query = 1000, flushDNS, flushFakeIP, close
    }

    private static func show(domain: String, report: String?) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = NSLocalizedString("DNS Diagnostics", comment: "")
        alert.informativeText = report ?? NSLocalizedString(
            "Ask the core's own DNS about a host name, for example a proxy node's server. An empty answer means the upstream DNS returned no address.",
            comment: ""
        )

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = NSLocalizedString("Host name, e.g. node.example.com", comment: "")
        field.stringValue = domain
        alert.accessoryView = field

        alert.addButton(withTitle: NSLocalizedString("Query", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Flush DNS Cache", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Flush Fake-IP Cache", comment: ""))
        alert.addButton(withTitle: NSLocalizedString("Close", comment: ""))
        alert.window.initialFirstResponder = field

        let raw = alert.runModal()
        let entered = field.stringValue
        switch Choice(rawValue: raw.rawValue) {
        case .query?:
            query(entered)
        case .flushDNS?:
            ApiRequest.flushDNSCache { ok in
                show(domain: entered, report: NSLocalizedString(ok ? "DNS cache cleared." : "Could not clear the DNS cache.", comment: ""))
            }
        case .flushFakeIP?:
            ApiRequest.resetFakeIpCache { ok in
                show(domain: entered, report: NSLocalizedString(ok ? "Fake-IP cache cleared." : "Could not clear the Fake-IP cache.", comment: ""))
            }
        default:
            isPresented = false
        }
    }

    private static func query(_ entered: String) {
        guard let name = DNSDiagnostics.normalizedQueryName(entered) else {
            show(domain: entered, report: NSLocalizedString("Enter a valid host name.", comment: ""))
            return
        }
        ApiRequest.queryDNS(name: name, type: "A") { outcome in
            let text: String
            switch outcome {
            case let .success(result):
                text = DNSDiagnostics.report(
                    name: name,
                    type: "A",
                    result: result,
                    explainEmpty: NSLocalizedString(
                        "No address returned. If this is a proxy node's server, nodes will fail until the upstream DNS answers; try clearing the DNS cache.",
                        comment: ""
                    )
                )
            case let .failure(failure):
                text = String(
                    format: NSLocalizedString("Query failed (%@).", comment: ""),
                    failure.message.isEmpty ? "HTTP \(failure.statusCode ?? -1)" : failure.message
                )
            }
            show(domain: entered, report: text)
        }
    }
}
