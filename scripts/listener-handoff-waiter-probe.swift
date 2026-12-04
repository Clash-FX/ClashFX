import Foundation

// Runs the app's own port handoff wait as the unprivileged user and reports how
// long it took. Arguments: config JSON path, timeout seconds.
let arguments = CommandLine.arguments
guard arguments.count == 3,
      let data = FileManager.default.contents(atPath: arguments[1]),
      let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let timeout = TimeInterval(arguments[2]) else { exit(2) }

let endpoints = RuntimePortHandoffWaiter.endpoints(in: config)
let started = ProcessInfo.processInfo.systemUptime
RuntimePortHandoffWaiter.wait(for: endpoints, timeout: timeout, isCurrent: { true }) { error in
    let report: [String: Any] = [
        "elapsedSeconds": ProcessInfo.processInfo.systemUptime - started,
        "endpoints": endpoints.map { "\($0.host):\($0.port)/\($0.transport.rawValue)" },
        "error": error ?? ""
    ]
    if let output = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(output)
    }
    exit(error == nil && !endpoints.isEmpty ? 0 : 1)
}

dispatchMain()
