import AppKit
import SwiftUI

struct SettingsState: Codable, Equatable {
    enum State: String, Codable {
        case needsDownload = "Setup required"
        case installing = "Preparing models"
        case loading = "Loading speech models"
        case ready = "Ready"
        case recording = "Listening"
        case transcribing = "Transcribing"
        case discarding = "Cancelling"
        case failed = "Models unavailable"
    }

    struct Options: Codable, Equatable {
        var toggle = Trigger(rawValue: UserDefaults.standard.integer(forKey: "toggle")) ?? .dictation
        var hold = Trigger(rawValue: UserDefaults.standard.integer(forKey: "hold")) ?? .fn
        var microphoneUID = UserDefaults.standard.string(forKey: "microphone") ?? ""
        /// Nil until someone chooses, which means this Mac's own microphone. Empty means none.
        var secondMicrophoneUID = UserDefaults.standard.string(forKey: "secondMicrophone")
        var lowercase = UserDefaults.standard.bool(forKey: "lowercase")
        var words = UserDefaults.standard.string(forKey: "words") ?? "LocalFlow"
        /// Opens each dictation in a box, and keeps what is pasted from it.
        var buildsDataset = UserDefaults.standard.bool(forKey: "saveDictations")

        /// The microphone to record beside `main`, or nil if there is nothing to record.
        func secondInput(beside main: String?, builtIn: String? = Microphone.builtIn) -> String? {
            guard buildsDataset, let uid = secondMicrophoneUID ?? builtIn, !uid.isEmpty, uid != main else { return nil }
            return uid
        }
    }

    var options = Options()
    var state = State.loading
    /// How many bytes of the models are here.
    var downloaded = 0
    var issue: String?
    var microphoneAllowed = false
    var shortcutsAllowed = false
    var pasteAllowed = false
    var login = false
    /// How the second microphone did in the last dictation.
    var secondMicrophone: String?
    /// Whether the folder of saved dictations exists.
    var saved = false
}

enum SettingsAction: Codable {
    case microphone, shortcuts, paste, prepare, reveal, openSaved, deleteSaved, login(Bool), options(SettingsState.Options)
}

enum SettingsUpdate: Codable {
    case present(SettingsState), update(SettingsState), close
}

// System Settings can terminate the dictation process while this window is on screen.
@MainActor
package final class SettingsWindow: NSObject, NSApplicationDelegate, ObservableObject {
    @Published var flow = SettingsState()
    private var actions: [SettingsAction] = []
    private var panel: NSWindow?
    private var lastContact = ContinuousClock.now
    private var port: CFMessagePort?

    package static func run() {
        guard let name = ProcessInfo.processInfo.environment["LOCALFLOW_SETTINGS_PORT"] else { return }
        let app = NSApplication.shared
        let delegate = SettingsWindow()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        guard delegate.listen(name) else { return }
        withExtendedLifetime(delegate) { app.run() }
    }

    func listen(_ name: String) -> Bool {
        var context = CFMessagePortContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        guard let port = CFMessagePortCreateLocal(nil, name as CFString, { _, _, data, info in
            guard let data, let info, let message = try? JSONDecoder().decode(SettingsUpdate.self, from: data as Data) else { return nil }
            let host = Unmanaged<SettingsWindow>.fromOpaque(info).takeUnretainedValue()
            let reply = MainActor.assumeIsolated { host.receive(message) }
            return Unmanaged.passRetained(reply as CFData)
        }, &context, nil) else { return false }

        self.port = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMessagePortCreateRunLoopSource(nil, port, 0), .commonModes)
        return true
    }

    package func applicationWillTerminate(_ notification: Notification) {
        if let port { CFMessagePortInvalidate(port) }
    }

    package func applicationDidFinishLaunching(_ notification: Notification) {
        Task {
            while .now - lastContact < .seconds(15) {
                try? await Task.sleep(for: .seconds(1))
            }
            NSApp.terminate(nil)
        }
    }

    package func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private func receive(_ update: SettingsUpdate) -> Data {
        lastContact = .now
        switch update {
        case .close:
            DispatchQueue.main.async { self.panel?.close() }
        case let .present(state), let .update(state):
            var state = state
            for case .options(let pending) in actions { state.options = pending }
            if flow != state { flow = state }
            let firstPresentation = panel == nil
            if firstPresentation {
                let titleBar: CGFloat = 32
                let room = NSScreen.screens.map(\.visibleFrame.height).min().map { $0 - titleBar }
                let view = ScrollView { Preferences(host: self) }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: room)
                    .fixedSize()
                let window = NSWindow(contentViewController: NSHostingController(rootView: view))
                window.styleMask = [.titled, .closable, .miniaturizable]
                window.title = "LocalFlow"
                window.titlebarAppearsTransparent = true
                window.titleVisibility = .hidden
                window.isReleasedWhenClosed = false
                window.center()
                panel = window
            }
            if case .present = update {
                NSApp.activate()
                panel?.makeKeyAndOrderFront(nil)
                // macOS doesn't let a helper activate itself over the Finder that LocalFlow was opened from.
                panel?.orderFrontRegardless()
            } else if firstPresentation {
                panel?.orderFront(nil)
            }
        }
        defer { actions.removeAll() }
        return (try? JSONEncoder().encode(actions)) ?? Data()
    }

    func send(_ action: SettingsAction) {
        if case .options = action, case .options = actions.last { actions.removeLast() }
        actions.append(action)
    }
}
