//
//  ConnectionAlertService.swift
//  ClashFX
//
//  Connects ConnectionAlertMonitor to the core, notifications and dialogs.
//

import Cocoa
import UserNotifications

final class ConnectionAlertService {
    static let shared = ConnectionAlertService()

    static let notificationCategory = "connectionAlert"
    static let disconnectAction = "disconnectProgram"
    static let programKeyInfo = "programKey"

    private lazy var monitor = ConnectionAlertMonitor(dependencies: .init(
        isEnabled: { Settings.connectionAlertEnabled },
        limit: { Settings.connectionAlertLimit },
        fetch: { completion in
            // A remote core's connections belong to programs on another machine.
            guard ConfigManager.shared.isRunning, RemoteControlManager.selectConfig == nil else {
                return completion(nil)
            }
            ApiRequest.getConnectionRecords(completeHandler: completion)
        },
        socketOwners: { ConnectionAlertService.socketOwners() },
        close: { ApiRequest.closeConnections($0) },
        alert: { [weak self] program, total in self?.notify(program: program, total: total) }
    ))

    private init() {}

    func refresh() {
        monitor.refresh()
        registerNotificationCategory()
    }

    private static func socketOwners() -> [String: String] {
        var paths = [String: String]()
        var owners = [String: String]()
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        // One "address port pid" line per local socket.
        for line in clash_getProggressInfo().toString().split(separator: "\n") {
            let fields = line.split(separator: " ").map(String.init)
            guard fields.count == 3, let pid = Int32(fields[2]) else { continue }
            if paths[fields[2]] == nil {
                let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
                paths[fields[2]] = length > 0 ? String(cString: buffer) : ""
            }
            if let path = paths[fields[2]], !path.isEmpty {
                owners[ConnectionAlertMonitor.socketKey(ip: fields[0], port: fields[1])] = path
            }
        }
        return owners
    }

    // MARK: - Notification

    private func registerNotificationCategory() {
        guard #available(macOS 10.14, *), Settings.connectionAlertEnabled else { return }
        let action = UNNotificationAction(
            identifier: Self.disconnectAction,
            title: NSLocalizedString("Disconnect This Program…", comment: ""),
            options: [.foreground]
        )
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: Self.notificationCategory, actions: [action],
                                   intentIdentifiers: [], options: [])
        ])
    }

    static func message(for program: ConnectionProgramUsage, total: Int) -> (title: String, body: String) {
        let title = String(format: NSLocalizedString("Too many connections: %d", comment: ""), total)
        let hosts = program.hosts.prefix(3)
            .map { "\($0.name) ×\($0.count)" }
            .joined(separator: ", ")
        let body = String(
            format: NSLocalizedString("%@ has %d connections: %@", comment: ""),
            program.name ?? NSLocalizedString("Unknown", comment: ""), program.count, hosts
        )
        return (title, body)
    }

    private func notify(program: ConnectionProgramUsage, total: Int) {
        let text = Self.message(for: program, total: total)
        Logger.log("Connection alert: total=\(total), busiest program has \(program.count)")
        guard #available(macOS 10.14, *) else {
            NSUserNotificationCenter.default.post(title: text.title, info: text.body)
            return
        }
        let center = UNUserNotificationCenter.current()
        center.delegate = UserNotificationCenterDelegate.shared
        center.requestAuthorization(options: .alert) { granted, _ in
            guard granted else {
                Logger.log("Connection alert not shown: notifications are not allowed", level: .warning)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = text.title
            content.body = text.body
            // An unidentified program cannot be disconnected on its own.
            if let key = program.key {
                content.categoryIdentifier = Self.notificationCategory
                content.userInfo = [Self.programKeyInfo: key]
            }
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    // MARK: - Disconnect

    func confirmDisconnect(programKey: String, knownIDs: Set<String> = []) {
        monitor.openConnections(of: programKey, knownIDs: knownIDs) { [weak self] ids in
            let name = (programKey as NSString).lastPathComponent
            let alert = NSAlert()
            if ids.isEmpty {
                alert.messageText = String(format: NSLocalizedString("%@ has no open connections.", comment: ""), name)
                alert.addButton(withTitle: NSLocalizedString("OK", comment: ""))
            } else {
                alert.messageText = String(
                    format: NSLocalizedString("Disconnect %d connections of %@?", comment: ""),
                    ids.count, name
                )
                alert.informativeText = NSLocalizedString(
                    "Only this program is affected. Its downloads, calls or games may be interrupted.",
                    comment: ""
                )
                alert.addButton(withTitle: NSLocalizedString("Disconnect", comment: ""))
                alert.addButton(withTitle: NSLocalizedString("Cancel", comment: ""))
            }
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn, !ids.isEmpty {
                self?.monitor.disconnect(programKey: programKey, knownIDs: knownIDs)
            }
        }
    }
}
