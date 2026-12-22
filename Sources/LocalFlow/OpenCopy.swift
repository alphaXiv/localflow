import AppKit

/// A LocalFlow that is open. Two would both keep the dictation keys from other apps, and only one would answer them.
@MainActor
struct OpenCopy {
    enum Refusal { case alreadyOpen, stillOpen }

    let build: String
    let isInApplications: Bool
    let opened: Date
    let pid: pid_t
    let quit: () -> Void
    let hasQuit: () -> Bool

    /// Both copies may have to decide this at once, so they have to agree.
    private func stays(over other: OpenCopy) -> Bool {
        switch build.compare(other.build, options: .numeric) {
        case .orderedDescending: true
        case .orderedAscending: false
        case .orderedSame:
            isInApplications == other.isInApplications ? (opened, pid) < (other.opened, other.pid) : isInApplications
        }
    }

    /// Returns whether this copy is the only one left, after it has explained why it can't be. The others quit first,
    /// because a copy hands Fn back to macOS on its way out.
    func makeRoom(among others: [OpenCopy], patience: Duration = .seconds(30), explain: (Refusal) -> Void) async -> Bool {
        let stays = others.allSatisfy { self.stays(over: $0) }
        if stays { others.forEach { $0.quit() } }

        // One that loses waits a moment too, because the other may already be quitting, as in a restart by System Settings.
        let deadline = ContinuousClock.now + (stays ? patience : .seconds(1))
        while !others.allSatisfy({ $0.hasQuit() }) {
            guard .now < deadline else {
                explain(stays ? .stillOpen : .alreadyOpen)
                // The others can quit while that is being read.
                return others.allSatisfy { $0.hasQuit() }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }
}

extension OpenCopy {
    init(_ app: NSRunningApplication) {
        let bundle = app.bundleURL.flatMap(Bundle.init(url:))
        self.init(build: bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
                  isInApplications: bundle?.bundlePath.hasPrefix("/Applications/") == true,
                  opened: app.launchDate ?? .distantFuture, pid: app.processIdentifier,
                  quit: { app.terminate() }, hasQuit: { app.isTerminated })
    }
}
