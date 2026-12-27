//
//  ConnectionAlertPolicy.swift
//  ClashFX
//
//  Decides when the number of open connections is worth telling the user about.
//  Foundation only, so it is compiled into the test target as well.
//

import Foundation

struct ConnectionRecord: Equatable {
    let id: String
    var processPath: String
    let sourceIP: String
    let sourcePort: String
    let host: String
}

struct ConnectionProgramUsage: Equatable {
    struct Host: Equatable {
        let name: String
        let count: Int
    }

    /// Executable path. Nil when the owning program could not be identified.
    let key: String?
    let count: Int
    /// Busiest first.
    let hosts: [Host]

    var name: String? {
        key.map { ($0 as NSString).lastPathComponent }
    }
}

enum ConnectionUsage {
    /// The dashboard stores some paths as `file://` URLs.
    static func programKey(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        if path.hasPrefix("file://") { return URL(string: path)?.path }
        return path
    }

    static func programs(_ records: [ConnectionRecord]) -> [ConnectionProgramUsage] {
        Dictionary(grouping: records) { programKey($0.processPath) }
            .map { key, records in
                let hosts = Dictionary(grouping: records, by: \.host)
                    .map { ConnectionProgramUsage.Host(name: $0.key, count: $0.value.count) }
                    .sorted { ($1.count, $0.name) < ($0.count, $1.name) }
                return ConnectionProgramUsage(key: key, count: records.count, hosts: hosts)
            }
            .sorted { ($1.count, $0.key ?? "") < ($0.count, $1.key ?? "") }
    }

    static func connectionIDs(of programKey: String, in records: [ConnectionRecord]) -> [String] {
        records.filter { self.programKey($0.processPath) == programKey }.map(\.id)
    }
}

/// One alert per stretch above the limit, and at most one per program in ten minutes.
struct ConnectionAlertPolicy {
    static let defaultLimit = 500
    static let sustainDuration: TimeInterval = 15
    static let programCooldown: TimeInterval = 10 * 60
    /// A longer silence (sleep, core restart) says nothing about the time in between.
    static let maximumSampleGap: TimeInterval = 20

    private var overSince: Date?
    private var lastSample: Date?
    private var didAlert = false
    private var lastAlertByProgram = [String: Date]()

    /// True when the total has stayed above the limit long enough to alert.
    mutating func observe(total: Int, limit: Int, at now: Date) -> Bool {
        defer { lastSample = now }
        if let lastSample, now.timeIntervalSince(lastSample) > Self.maximumSampleGap {
            overSince = nil
        }
        guard total > limit else {
            overSince = nil
            didAlert = false
            return false
        }
        let since = overSince ?? now
        overSince = since
        return !didAlert && now.timeIntervalSince(since) >= Self.sustainDuration
    }

    /// The program to name, or nil while the busiest one is still cooling down.
    mutating func takeAlert(for programs: [ConnectionProgramUsage], at now: Date) -> ConnectionProgramUsage? {
        guard let busiest = programs.first else { return nil }
        let key = busiest.key ?? ""
        if let last = lastAlertByProgram[key], now.timeIntervalSince(last) < Self.programCooldown {
            return nil
        }
        lastAlertByProgram[key] = now
        didAlert = true
        return busiest
    }
}
