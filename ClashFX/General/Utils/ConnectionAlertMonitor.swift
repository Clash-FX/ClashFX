//
//  ConnectionAlertMonitor.swift
//  ClashFX
//
//  Samples the open connections while the alert is enabled. Everything that
//  touches the app is injected, so the behaviour can be tested on its own.
//

import Foundation

final class ConnectionAlertMonitor {
    static let interval: TimeInterval = 5

    struct Dependencies {
        var isEnabled: () -> Bool
        var limit: () -> Int
        /// Calls back on the main queue, with nil when there is nothing to sample.
        var fetch: (@escaping ([ConnectionRecord]?) -> Void) -> Void
        /// Returns the path of each local socket's program, keyed by `socketKey`.
        var socketOwners: () -> [String: String]
        var close: ([String]) -> Void
        var alert: (_ program: ConnectionProgramUsage, _ total: Int) -> Void
        var now: () -> Date = Date.init
    }

    private let dependencies: Dependencies
    private var policy = ConnectionAlertPolicy()
    private var timer: Timer?
    /// A program that exits leaves its connections without an owner, so the
    /// answer, found or not, is remembered for as long as the connection stays open.
    private var owners = [String: String]()
    private var isSampling = false

    var isRunning: Bool { timer != nil }

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    static func socketKey(ip: String, port: String) -> String {
        ip + " " + port
    }

    /// Starts or stops sampling to match the setting. Main thread.
    func refresh() {
        guard dependencies.isEnabled() else {
            timer?.invalidate()
            timer = nil
            policy = ConnectionAlertPolicy()
            owners.removeAll()
            return
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            self?.sample()
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func sample() {
        guard dependencies.isEnabled(), !isSampling else { return }
        isSampling = true
        dependencies.fetch { [weak self] records in
            guard let self else { return }
            isSampling = false
            guard let records, dependencies.isEnabled() else { return }
            evaluate(records)
        }
    }

    private func evaluate(_ records: [ConnectionRecord]) {
        let limit = dependencies.limit()
        let now = dependencies.now()
        // Looking up owners costs more than counting. Start at half the limit, so
        // that programs are already known by the time an alert has to name one.
        let resolved = records.count > limit / 2 ? attributed(records) : records
        if records.count <= limit / 2 { owners.removeAll() }
        guard policy.observe(total: records.count, limit: limit, at: now),
              let program = policy.takeAlert(for: ConnectionUsage.programs(resolved), at: now)
        else { return }
        dependencies.alert(program, records.count)
    }

    private func attributed(_ records: [ConnectionRecord]) -> [ConnectionRecord] {
        var sockets: [String: String]?
        var live = [String: String]()
        let result = records.map { record -> ConnectionRecord in
            var record = record
            if record.processPath.isEmpty {
                if let known = owners[record.id] {
                    record.processPath = known
                } else {
                    if sockets == nil { sockets = dependencies.socketOwners() }
                    record.processPath = sockets?[Self.socketKey(ip: record.sourceIP, port: record.sourcePort)] ?? ""
                }
            }
            live[record.id] = record.processPath
            return record
        }
        owners = live
        return result
    }

    // MARK: - Disconnecting one program

    /// Open connections of one program. `knownIDs` are connections the caller
    /// already attributed to it, such as rows of the connections panel.
    func openConnections(of programKey: String,
                         knownIDs: Set<String> = [],
                         completion: @escaping ([String]) -> Void) {
        dependencies.fetch { [weak self] records in
            guard let self, let records else { return completion([]) }
            var ids = Set(ConnectionUsage.connectionIDs(of: programKey, in: attributed(records)))
            ids.formUnion(records.lazy.map(\.id).filter(knownIDs.contains))
            completion(records.map(\.id).filter(ids.contains))
        }
    }

    /// Closes the program's connections that are open at this moment.
    func disconnect(programKey: String, knownIDs: Set<String> = []) {
        openConnections(of: programKey, knownIDs: knownIDs) { [weak self] ids in
            self?.dependencies.close(ids)
        }
    }
}
