import AppKit

let bundleID = CommandLine.arguments[1]

func runningApps() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { app in
        guard !app.isTerminated else { return false }
        if app.bundleIdentifier == bundleID { return true }
        guard let executable = app.executableURL?.resolvingSymlinksInPath(),
              executable.path.hasSuffix("/Contents/Helpers/LocalFlowSettings") else { return false }
        let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return Bundle(url: bundle)?.bundleIdentifier == bundleID
    }
}

let start = ProcessInfo.processInfo.systemUptime
var requested = Set<pid_t>()
while true {
    let apps = runningApps()
    if apps.isEmpty { exit(requested.isEmpty ? 2 : 0) }
    if ProcessInfo.processInfo.systemUptime - start >= 60 { exit(1) }
    for app in apps where requested.insert(app.processIdentifier).inserted {
        app.terminate()
    }
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
}
