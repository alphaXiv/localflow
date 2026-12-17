import AppKit
import AVFoundation
import Carbon.HIToolbox
import IOKit.hidsystem
import ServiceManagement

@MainActor
package final class LocalFlow: NSObject, NSApplicationDelegate, NSMenuDelegate {
    package static func run() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        let delegate = LocalFlow()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    var settings = SettingsState()
    private var settingsPort: String?
    private var settingsMonitor: Task<Void, Never>?
    private var permissionSetup = false

    private func updateFnAction() {
        let options = settings.options
        FnKey.reserve(settings.shortcutsAllowed && (options.toggle == .fn || options.hold == .fn))
    }

    private lazy var status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private lazy var bar = RecordingBar()
    private lazy var listener = ShortcutListener(toggle: settings.options.toggle, hold: settings.options.hold)
    private lazy var permissionGuide = PermissionGuide()
    private var dictation: Dictation?
    private var pendingDraft: Task<Void, Never>?
    private var recognizer: Recognizer?
    private var handsFree = false

    package func applicationDidFinishLaunching(_ notification: Notification) {
        status.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "LocalFlow")
        status.button?.toolTip = "LocalFlow"
        let menu = NSMenu()
        menu.delegate = self
        status.menu = menu

        bar.indicator.onFinish = { [weak self] in self?.finish() }
        bar.indicator.onCancel = { [weak self] in self?.cancel() }
        listener.onAction = { [weak self] action in self?.handle(action) }
        refreshPermissions()
        if let revision = Bundle.main.object(forInfoDictionaryKey: "LocalFlowModelRevision") as? String,
           UserDefaults.standard.string(forKey: "downloadConsent") != revision {
            settings.state = .needsDownload
        } else {
            prepare()
        }
        settings.login = SMAppService.mainApp.status == .enabled
        if let name = UserDefaults.standard.string(forKey: "settingsPort"),
           CFMessagePortCreateRemote(nil, name as CFString) != nil {
            attachSettings(name)
        } else if settings.state == .needsDownload || !settings.microphoneAllowed {
            showSettings()
        }
    }

    package func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    package func applicationWillTerminate(_ notification: Notification) {
        if permissionSetup { detachSettings() } else { closeSettings() }
        if settings.state == .recording { cancel() }
        if settings.state == .transcribing { bar.hide() }
        listener.stop()
        FnKey.reserve(false)
        Destination.releaseSwitched()
    }

    package func applicationDidBecomeActive(_ notification: Notification) {
        refreshPermissions()
    }

    private func showPermissionGuide(_ permission: PermissionGuide.Permission) {
        permissionGuide.show(permission) { [weak self] in self?.refreshPermissions() }
    }

    private func refreshPermissions() {
        settings.microphoneAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        settings.shortcutsAllowed = listener.start()
        settings.pasteAllowed = AXIsProcessTrusted()
        updateFnAction()
    }

    private func prepare() {
        if settings.state == .needsDownload {
            UserDefaults.standard.set(Bundle.main.object(forInfoDictionaryKey: "LocalFlowModelRevision"),
                                      forKey: "downloadConsent")
        }
        settings.issue = nil
        settings.progress = 0
        settings.state = .installing
        let contents = Bundle.main.bundleURL.appending(path: "Contents")
        Task {
            do {
                let models = try await Models.prepare(contents: contents) { self.settings.progress = $0 }
                settings.state = .loading
                let engine = Recognizer(contents: contents, models: models)
                recognizer = engine
                try await engine.start()
                settings.state = .ready
            } catch {
                await recognizer?.stop()
                recognizer = nil
                settings.issue = settings.state == .installing
                    ? "Couldn’t install the models. Check your connection and free disk space, then retry."
                    : "Couldn’t load the speech models. If Retry fails, reinstall LocalFlow."
                settings.state = .failed
                showSettings()
            }
        }
    }

    package func menuNeedsUpdate(_ menu: NSMenu) {
        refreshPermissions()
        menu.removeAllItems()
        let title = settings.microphoneAllowed ? "LocalFlow" : "Allow Microphone in Settings"
        menu.addItem(withTitle: settings.state == .ready ? title : settings.state.rawValue, action: nil, keyEquivalent: "")
        if settings.state == .ready && settings.microphoneAllowed {
            menu.addItem(withTitle: "Start Dictation", action: #selector(startFromMenu), keyEquivalent: "").target = self
        } else if settings.state == .recording {
            menu.addItem(withTitle: "Finish Dictation", action: #selector(finish), keyEquivalent: "").target = self
        }
        if settings.state == .recording || settings.state == .transcribing {
            menu.addItem(withTitle: "Cancel Dictation", action: #selector(cancel), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Quit LocalFlow", action: #selector(quit), keyEquivalent: "q").target = self
    }

    @objc private func quit() {
        permissionSetup = false
        NSApp.terminate(nil)
    }

    @objc func showSettings() {
        if let settingsPort, CFMessagePortCreateRemote(nil, settingsPort as CFString) != nil {
            attachSettings(settingsPort)
            return
        }
        if settingsPort != nil { closeSettings() }
        guard settingsMonitor == nil else { return }
        let name = "org.alphaxiv.localflow." + UUID().uuidString
        let host = Process()
        host.executableURL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/LocalFlowSettings")
        host.environment = ["LOCALFLOW_SETTINGS_PORT": name, "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory()]
        do { try host.run() } catch { NSSound.beep(); return }
        settingsMonitor = Task {
            while host.isRunning, !Task.isCancelled {
                if CFMessagePortCreateRemote(nil, name as CFString) != nil {
                    UserDefaults.standard.set(name, forKey: "settingsPort")
                    attachSettings(name)
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            settingsMonitor = nil
        }
    }

    func attachSettings(_ name: String) {
        settingsMonitor?.cancel()
        settingsPort = name
        settingsMonitor = Task {
            var present = true
            var nextCheck = ContinuousClock.now
            while !Task.isCancelled {
                if .now >= nextCheck {
                    if AXIsProcessTrusted() != settings.pasteAllowed || (!settings.shortcutsAllowed && CGPreflightListenEventAccess()) {
                        refreshPermissions()
                    }
                    settings.microphoneAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                    nextCheck = .now + .seconds(1)
                }

                let update: SettingsUpdate = present ? .present(settings) : .update(settings)
                guard let actions = await Self.exchange(update, with: name) else { break }
                if Task.isCancelled { return }
                present = false
                for action in actions { apply(action) }
                try? await Task.sleep(for: .milliseconds(150))
            }
            if !Task.isCancelled { closeSettings() }
        }
    }

    func detachSettings() {
        settingsMonitor?.cancel()
        settingsMonitor = nil
    }

    private func closeSettings() {
        detachSettings()
        if let name = settingsPort, let port = CFMessagePortCreateRemote(nil, name as CFString),
           let data = try? JSONEncoder().encode(SettingsUpdate.close) {
            CFMessagePortSendRequest(port, 0, data as CFData, 0.05, 0, nil, nil)
        }
        settingsPort = nil
        permissionSetup = false
        UserDefaults.standard.removeObject(forKey: "settingsPort")
    }

    @concurrent
    private static func exchange(_ update: SettingsUpdate, with name: String) async -> [SettingsAction]? {
        guard let port = CFMessagePortCreateRemote(nil, name as CFString),
              let data = try? JSONEncoder().encode(update) else { return nil }
        var reply: Unmanaged<CFData>?
        let result = CFMessagePortSendRequest(port, 0, data as CFData, 0.1, 1,
                                              CFRunLoopMode.defaultMode.rawValue, &reply)
        guard result == kCFMessagePortSuccess, let data = reply?.takeRetainedValue() else {
            return CFMessagePortIsValid(port) ? [] : nil
        }
        return try? JSONDecoder().decode([SettingsAction].self, from: data as Data)
    }

    private func apply(_ action: SettingsAction) {
        switch action {
        case .prepare:
            if settings.state == .needsDownload || settings.state == .failed { prepare() }
        case .reveal:
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                Task {
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                    refreshPermissions()
                }
            } else { openPane("Microphone") }
        case .shortcuts:
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            refreshPermissions()
            if !settings.shortcutsAllowed {
                openPane("ListenEvent")
                showPermissionGuide(.shortcuts)
            }
        case .paste:
            openPane("Accessibility")
            showPermissionGuide(.accessibility)
        case .login(let enabled):
            let service = SMAppService.mainApp
            do {
                if enabled { try service.register() } else { try service.unregister() }
                if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            } catch {
                settings.issue = "Login settings couldn’t change. Check Login Items in System Settings."
            }
            settings.login = service.status == .enabled
        case .options(let options):
            guard settings.options != options, options.toggle != options.hold else { return }
            settings.options = options
            let defaults = UserDefaults.standard
            defaults.set(options.toggle.rawValue, forKey: "toggle")
            defaults.set(options.hold.rawValue, forKey: "hold")
            defaults.set(options.microphoneUID, forKey: "microphone")
            defaults.set(options.lowercase, forKey: "lowercase")
            listener.toggle = options.toggle
            listener.hold = options.hold
            updateFnAction()
        }
    }

    private func openPane(_ pane: String) {
        permissionSetup = true
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func startFromMenu() {
        Task { begin(handsFree: true) }
    }

    private func handle(_ action: ShortcutGesture.Action) {
        switch action {
        case .toggle:
            if settings.state == .recording { finish() } else { begin(handsFree: true) }
        case .beginHold:
            if settings.state == .ready { begin(handsFree: false) }
        case .cancelHold, .tap:
            if settings.state == .recording && !handsFree { cancel() }
            if action == .tap, settings.options.hold == .fn { FnKey.showEmoji() }
        case .endHold:
            if !handsFree { finish() }
        case .cancel: cancel()
        case .waitForHold: break
        }
    }

    private func begin(handsFree: Bool) {
        guard settings.state == .ready, settings.microphoneAllowed else {
            if settings.state != .recording && settings.state != .transcribing && settings.state != .discarding { showSettings() }
            return
        }
        let target = Destination.focused()
        guard !IsSecureEventInputEnabled(), target?.secure != true else { return }

        let mic = Microphone { [weak self] mic, event in
            guard let self, let take = self.dictation, take.mic === mic, self.settings.state == .recording else { return }
            switch event {
            case .level(let level, let count):
                self.bar.meter(level)
                self.preview(take, count: count, level: level)
            case .disconnected: self.finish()
            case .unavailable:
                self.cancel()
                self.settings.issue = "The microphone couldn’t start. Choose another input and try again."
                self.showSettings()
            }
        }

        self.handsFree = handsFree
        let take = Dictation(mic: mic, target: target)
        dictation = take
        settings.issue = nil
        settings.state = .recording
        mic.start(uid: settings.options.microphoneUID)
        bar.listen(handsFree: handsFree, at: take.draft == nil ? nil : target)

        // Focus can arrive after the microphone starts: at once in a newly activated editor, two seconds on in Chromium.
        if target == nil, let pending = Destination.windowAwaitingFocus() {
            let search = Task {
                for _ in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard dictation === take, settings.state == .recording || settings.state == .transcribing else { return }
                    guard let target = Destination.focused(in: pending.window), !target.secure else { continue }

                    take.target = target
                    take.draft = target.makeDraft()
                    if take.draft != nil { bar.followDraft(at: target) }
                    return
                }
            }
            // Only Chromium's tree is sure to come, so the finished words wait for that search alone.
            if pending.building { take.search = search }
        }
    }

    private func preview(_ take: Dictation, count: Int, level: CGFloat) {
        if level > 0.04 { take.lastVoice = count }
        let first = take.lastUpdate == 0
        let stride = first ? 8_960 : 4_480
        guard let engine = recognizer, pendingDraft == nil, count - take.lastUpdate >= stride,
              take.lastUpdate < take.lastVoice + 8_000 else { return }

        take.lastUpdate = count
        pendingDraft = Task {
            defer { pendingDraft = nil }
            let audio = await take.mic.preview(from: take.rolling.offset)
            guard dictation === take, settings.state == .recording else { return }
            let result = try? await engine.transcribe(audio, pass: first ? .first : .continuation) { words in
                await self.show(words, for: take, partial: true)
            }
            if let result { await show(result.text, for: take, consumed: result.consumed) }
        }
    }

    private func show(_ words: String, for take: Dictation, consumed: Int = 0, partial: Bool = false) async {
        guard dictation === take,
              let next = take.rolling.append(words, consumed: consumed, partial: partial) else { return }
        let text = settings.options.lowercase ? next.lowercased() : next
        let inserted = await take.draft?.update(text)
        guard dictation === take else { return }
        bar.draft(text, typed: inserted == true)
    }

    @objc private func cancel() {
        if let recognizer { Task { await recognizer.interruptDraft(discard: true) } }
        if settings.state == .recording {
            dictation?.mic.stop()
            settings.state = .ready
        } else if settings.state == .transcribing {
            settings.state = .discarding
        }
        bar.cancel()
        discardDraft(dictation?.draft)
        dictation = nil
    }

    private func discardDraft(_ draft: LiveDraft?) {
        draft?.cancel { [weak self, weak draft] in
            guard let self, self.dictation == nil || self.dictation?.draft === draft else { return }
            self.bar.notice("Check the field for leftover draft text")
        }
    }

    @objc private func finish() {
        guard settings.state == .recording, let take = dictation, let engine = recognizer else { return }
        settings.state = .transcribing
        bar.processing()
        take.mic.stop { [self] samples in
            Task {
                // The decoder has a single reply stream. Drain a pending draft even on cancellation.
                if let pendingDraft {
                    await engine.interruptDraft()
                    await pendingDraft.value
                }
                defer {
                    dictation = nil
                    if settings.state != .failed { settings.state = .ready }
                }
                guard settings.state == .transcribing else { return }
                guard !samples.isEmpty else {
                    bar.hide()
                    settings.issue = "No audio arrived. Check your microphone and try again."
                    showSettings()
                    return
                }

                do {
                    let text = try await take.rolling.finish(samples, using: engine) { words in
                        await self.show(words, for: take, partial: true)
                    }
                    guard settings.state == .transcribing else { return }
                    await deliver(settings.options.lowercase ? text.lowercased() : text, for: take)
                } catch {
                    await engine.stop()
                    recognizer = nil
                    settings.state = .failed
                    bar.hide()
                    settings.issue = "Transcription stopped. Reload the models and try again."
                    showSettings()
                }
            }
        }
    }

    private func deliver(_ text: String, for take: Dictation) async {
        guard !text.isEmpty else {
            bar.notice("No speech detected")
            discardDraft(take.draft)
            return
        }
        await take.search?.value
        guard dictation === take else { return }
        guard let target = take.target else {
            let reason = AXIsProcessTrusted()
                ? "LocalFlow couldn’t access a text field. Copy your text to paste it yourself."
                : "Copy your text or enable automatic paste in LocalFlow settings."
            bar.offer(text, reason: reason)
            return
        }
        if let draft = take.draft, draft.state == .interrupted || !draft.text.isEmpty {
            let updated = await draft.update(text)
            guard dictation === take else { return }
            if updated {
                bar.done()
            } else {
                bar.offer(text, reason: "Your field may still contain a draft. Check it before pasting the full transcript.")
            }
            return
        }

        let delivery = await target.insert(text, pasteOnly: take.draft?.state == .preview)
        guard settings.state == .transcribing else { return }
        switch delivery {
        case .inserted, .posted: bar.done()
        case .changed: bar.offer(text, reason: "Couldn’t verify the cursor. Copy your text to keep it.")
        case .unconfirmed: bar.offer(text, reason: "Check your document before pasting again.")
        }
    }
}

@MainActor
private final class Dictation {
    let mic: Microphone
    var target: Destination?
    var draft: LiveDraft?
    var search: Task<Void, Never>?
    var rolling = RollingPreview()
    var lastUpdate = 0
    var lastVoice = -12_000

    init(mic: Microphone, target: Destination?) {
        self.mic = mic
        self.target = target
        draft = target?.makeDraft()
    }
}
