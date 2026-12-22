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
        let launch = Launch()
        app.setActivationPolicy(.accessory)
        app.delegate = launch
        withExtendedLifetime(launch) { app.run() }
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
    private let contents = Bundle.main.bundleURL.appending(path: "Contents")
    /// Which models to download. Nil in a build with models of its own.
    private let revision = Bundle.main.object(forInfoDictionaryKey: "LocalFlowModelRevision") as? String
    private var dictation: Dictation?
    /// The last one that began, even if it is over.
    private weak var newest: Dictation?
    /// The box with the last finished dictation, or with words that may be nowhere else, kept so they can be brought back.
    private var box: EditBox?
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
        listener.ownsReturn = { [weak self] in
            self?.settings.state == .recording && self?.dictation?.box != nil && !EditBox.onScreen.contains(where: \.isKeyWindow)
        }
        listener.canReopen = { [weak self] in self?.canReopen == true }
        listener.canStart = { [weak self] in self?.canStart == true }
        refreshPermissions()
        if let revision, (try? Models.isAccepted(revision, contents: contents)) != true {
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

    package func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            // Return can start another one meanwhile.
            var last: Task<Void, Never>?
            while last != PasteOffer.latest { last = PasteOffer.latest; await last?.value }
            sender.reply(toApplicationShouldTerminate: mayQuit())
        }
        return .terminateLater
    }

    private func mayQuit() -> Bool {
        let unsent = EditBox.unsent
        // System Settings opens LocalFlow again once it has quit, so a question would hold it up.
        if permissionSetup {
            guard !unsent.isEmpty else { return true }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(unsent.joined(separator: "\n"), forType: .string)
            return true
        }
        guard !unsent.isEmpty || settings.state == .recording || settings.state == .transcribing else { return true }

        let front = NSWorkspace.shared.frontmostApplication, alert = NSAlert()
        alert.messageText = "Quit without pasting?"
        alert.informativeText = "Words that haven’t been pasted will be lost."
        for title in ["Go Back", "Quit"] { alert.addButton(withTitle: title) }
        // The box would cover it.
        alert.window.level = .statusBar
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return true }
        if let front {
            NSApp.yieldActivation(to: front)
            front.activate()
        }
        return false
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
        let checking = settings.state == .failed && revision != nil
        settings.issue = nil
        settings.downloaded = 0
        settings.state = .installing
        Task {
            do {
                let models = try await Models.install(contents: contents, checking: checking) { self.settings.downloaded = $0 }
                settings.state = .loading
                let engine = Recognizer(contents: contents, models: models)
                recognizer = engine
                try await engine.start()
                settings.state = .ready
            } catch {
                await recognizer?.stop()
                recognizer = nil
                settings.issue = revision == nil
                    ? "Couldn’t load the speech models. If Retry fails, build LocalFlow again with LOCALFLOW_MODELS."
                    : settings.state == .installing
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
        if canStart {
            menu.addItem(withTitle: "Start Dictation", action: #selector(startFromMenu), keyEquivalent: "").target = self
        } else if settings.state == .recording {
            menu.addItem(withTitle: "Finish Dictation", action: #selector(finish), keyEquivalent: "").target = self
        }
        if settings.state == .recording || settings.state == .transcribing {
            menu.addItem(withTitle: "Cancel Dictation", action: #selector(cancel), keyEquivalent: "").target = self
        }
        if canReopen {
            menu.addItem(withTitle: "Reopen Last Dictation", action: #selector(reopen), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Quit LocalFlow", action: #selector(quit), keyEquivalent: "q").target = self
    }

    @objc private func quit() {
        permissionSetup = false
        // Quitting waits for tasks, so it would never end if it began inside one.
        NSApp.perform(#selector(NSApplication.terminate), with: nil, afterDelay: 0)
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
                    settings.saved = FileManager.default.fileExists(atPath: SavedDictation.folder.path)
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
        case .openSaved:
            NSWorkspace.shared.open(SavedDictation.folder)
        case .deleteSaved:
            EditBox.deletions += 1
            do {
                try FileManager.default.removeItem(at: SavedDictation.folder)
                settings.saved = false
            } catch {
                settings.issue = "Couldn’t delete your saved dictations. Open the folder and move them to the Trash."
            }
        case .options(let options):
            guard settings.options != options, options.toggle != options.hold else { return }
            settings.options = options
            if options.secondInput(beside: nil) == nil {
                dictation?.second?.stop()
                dictation?.second = nil
                settings.secondMicrophone = nil
            }
            let defaults = UserDefaults.standard
            defaults.set(options.toggle.rawValue, forKey: "toggle")
            defaults.set(options.hold.rawValue, forKey: "hold")
            defaults.set(options.microphoneUID, forKey: "microphone")
            defaults.set(options.secondMicrophoneUID, forKey: "secondMicrophone")
            defaults.set(options.lowercase, forKey: "lowercase")
            defaults.set(options.words, forKey: "words")
            defaults.set(options.buildsDataset, forKey: "buildsDataset")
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
            if settings.state == .recording { finish() } else { begin(handsFree: true, pressed: listener.pressed) }
        case .finish: finish()
        case .takeBack:
            if settings.state == .recording { cancel() }
        case .beginHold:
            if settings.state == .ready { begin(handsFree: false, pressed: listener.pressed) }
        case .cancelHold, .tap:
            if settings.state == .recording && !handsFree { cancel() }
            if action == .tap, settings.options.hold == .fn { FnKey.showEmoji() }
        case .endHold:
            if !handsFree { finish() }
        case .cancel:
            // A box hears Esc itself while it has the keyboard.
            if !EditBox.onScreen.contains(where: \.isKeyWindow) { cancel() }
        case .paste: dictation?.box?.commit()
        case .reopen: if canReopen { reopen() }
        case .waitForHold: break
        }
    }

    private var canStart: Bool { settings.state == .ready && settings.microphoneAllowed }

    private func begin(handsFree: Bool, pressed: CMTime = .invalid) {
        guard canStart else {
            if settings.state != .recording && settings.state != .transcribing && settings.state != .discarding { showSettings() }
            return
        }
        let checked = settings.options.buildsDataset || !EditBox.onScreen.isEmpty
        let target = checked ? nil : Destination.focused()
        guard !IsSecureEventInputEnabled(), target?.secure != true else {
            return bar.refuse("A password field is blocking dictation")
        }

        let mic = Microphone { [weak self] mic, event in
            guard let self, let take = self.dictation, take.mic === mic, self.settings.state == .recording else { return }
            switch event {
            case .starting(let uid, let isWireless):
                take.isWireless = isWireless
                guard let other = self.settings.options.secondInput(beside: uid) else { return }
                take.second = Microphone(on: Microphone.secondQueue) { _, _ in }
                take.second?.start(uid: other)
            case .level(let level, let count):
                self.bar.meter(level)
                take.box?.view.string.level = CGFloat(level)
                self.preview(take, count: count, level: level)
            case .disconnected: self.finish()
            case .unavailable:
                self.cancel()
                self.settings.issue = "The microphone couldn’t start. Choose another input and try again."
                self.showSettings()
            }
        }

        self.handsFree = handsFree
        let take = Dictation(mic: mic, target: target, words: DictationWords(DictationWords.entries(in: settings.options.words)))
        dictation = take
        newest = take
        // The card makes way for this dictation.
        if let words = bar.heldWords { keep(words) }
        settings.issue = nil
        settings.secondMicrophone = nil
        settings.state = .recording
        // A new dictation comes before anything the engine still does for the last one.
        if pendingDraft != nil, let recognizer { Task { await recognizer.interruptDraft() } }
        mic.start(uid: settings.options.microphoneUID, pressed: pressed)
        if checked {
            let box = EditBox.inUse ?? makeBox()
            take.box = box
            // The box adds its own space before new words.
            let before = (box.text.string as NSString).substring(to: box.text.selectedRange().location)
            take.wordContext = .init(beforeCaret: before + " ")
            let key = handsFree ? settings.options.toggle : settings.options.hold
            box.finishKey = key == .dictation ? "F5" : key.label.lowercased()
            box.isFirst = !UserDefaults.standard.bool(forKey: "pastedFromBox")
            box.listen()
            return bar.listen(handsFree: handsFree, in: box)
        }
        bar.listen(handsFree: handsFree, at: take.draft == nil ? nil : target)

        // Focus can arrive after the microphone starts: at once in a newly activated editor, two seconds on in Chromium.
        if target == nil, let pending = Destination.windowAwaitingFocus() {
            let search = Task {
                for _ in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard dictation === take, settings.state == .recording || settings.state == .transcribing else { return }
                    guard let target = Destination.focused(in: pending.window), !target.secure else { continue }

                    take.target = target
                    take.wordContext = target.wordsContext
                    take.draft = target.makeDraft()
                    if take.draft != nil { bar.followDraft(at: target) }
                    return
                }
            }
            // Only Chromium's tree is sure to come, so the finished words wait for that search alone.
            if pending.building { take.search = search }
        }
    }

    private func makeBox() -> EditBox {
        let box = EditBox(folder: { [weak self] in self?.settings.options.buildsDataset == true ? SavedDictation.folder : nil })
        box.score = { [weak self] samples, texts in await self?.whenIdle { try await $0.score(samples, against: texts) } }
        box.onFinishRecording = { [weak self] in self?.finish() }
        box.onCancelRecording = { [weak self] in self?.cancel() }
        box.onBead = { [weak self, weak box] cue in
            if let box { self?.bar.cue(cue, from: box) }
        }
        box.onLanded = { [weak self] in
            UserDefaults.standard.set(true, forKey: "pastedFromBox")
            Task {
                // The app is still taking the words in. Asked about its caret now, it could only answer late.
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, self.settings.state == .ready, let target = Destination.focused(), !target.secure else { return }
                self.bar.land(at: target)
            }
        }
        box.editWords = { [weak self] change in
            guard let self else { return "" }
            var options = settings.options
            let before = options.words
            options.words = change(before)
            apply(.options(options))
            return before
        }
        box.onSettings = { [weak self] in self?.showSettings() }
        return box
    }

    private func keep(_ words: String, pastedInto app: String? = nil) {
        if box?.isWaiting != true { box = makeBox() }
        box?.keep(words, pastedInto: app)
    }

    private var canReopen: Bool { box.map { !$0.isOpen && !$0.text.string.isEmpty } ?? false }

    @objc private func reopen() { box?.reopen() }

    /// Asks the engine once nobody is dictating. Nil if it couldn't answer.
    private func whenIdle<Answer: Sendable>(_ ask: @escaping @Sendable (Recognizer) async throws -> Answer) async -> Answer? {
        while settings.state != .ready || pendingDraft != nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let engine = recognizer else { return nil }

        let asking = Task { () -> Answer? in
            do { return try await ask(engine) } catch {
                // An engine that stopped can't take the next dictation either.
                if settings.state == .ready { prepare() }
                await engine.stop()
                return nil
            }
        }
        pendingDraft = Task {
            _ = await asking.value
            pendingDraft = nil
        }
        return await asking.value
    }

    /// Lets the other listeners write each phrase too, to point at the words worth checking. Nothing waits for this.
    /// Returns whether they heard everything.
    private func reconsider(_ take: Dictation, _ samples: [Float], in box: EditBox, as index: Int) async -> Bool {
        var start = 0
        for (phrase, spoken) in take.phrases.enumerated() where start < samples.count {
            let sound = Array(samples[start...].prefix(spoken.samples))
            start += spoken.samples
            guard !spoken.text.isEmpty else { continue }
            guard var opinion = await secondOpinion(on: spoken, in: sound, for: box) else { return false }

            for doubt in opinion.doubts.indices {
                // Alone, the listeners began every phrase with a capital.
                let context = opinion.doubts[doubt].start > 0 ? DictationWords.Context()
                    : phrase == 0 ? take.wordContext : .init(beforeCaret: box.sentence(before: phrase, of: index))
                for reading in opinion.doubts[doubt].readings.indices {
                    let words = opinion.doubts[doubt].readings[reading].text
                    opinion.doubts[doubt].readings[reading].text = styled(words, for: take, after: context)
                }
            }
            await box.consider(opinion, on: phrase, of: index)
        }
        return true
    }

    private func secondOpinion(on phrase: Recognizer.Phrase, in sound: [Float], for box: EditBox) async -> Recognizer.SecondOpinion? {
        while box.wantsOpinions, let answer = await whenIdle({ try await $0.secondOpinion(on: phrase, in: sound) }) {
            // A new dictation can come first. Then this one waits its turn again.
            if let answer { return answer }
        }
        return nil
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
            if let result {
                take.phrases += result.phrases
                await show(result.text, for: take, joint: result.joint, consumed: result.consumed)
            }
        }
    }

    /// The engine's words as they are typed or shown.
    private func styled(_ words: String, for take: Dictation, after context: DictationWords.Context? = nil, final: Bool = true) -> String {
        take.words.format(words, after: context ?? take.wordContext, lowercase: settings.options.lowercase, final: final)
    }

    private func show(_ words: String, for take: Dictation, joint: String? = nil, consumed: Int = 0, partial: Bool = false) async {
        guard dictation === take,
              let next = take.rolling.append(words, joint: joint, consumed: consumed, partial: partial) else { return }
        let text = styled(next, for: take, final: false)
        let inserted = await take.draft?.update(text)
        guard dictation === take else { return }
        take.box?.write(text)
        bar.draft(text, typed: inserted == true || take.box != nil)
    }

    @objc private func cancel() {
        if let recognizer { Task { await recognizer.interruptDraft(discard: true) } }
        if settings.state == .recording {
            dictation?.mic.stop()
            dictation?.second?.stop()
            settings.state = .ready
        } else if settings.state == .transcribing {
            settings.state = .discarding
        }
        bar.cancel()
        dictation?.box?.abandon()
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
        let ended = ContinuousClock.now
        settings.state = .transcribing
        bar.processing()
        take.box?.takeKeyboard()
        // A wireless microphone hears the last word late.
        take.secondAudio = take.second.map { second in
            Task { await withCheckedContinuation { result in second.stop(after: 0.5) { result.resume(returning: $0) } } }
        }
        take.mic.stop(after: take.isWireless ? 0.5 : 0) { [self] audio in
            Task {
                let samples = audio.samples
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
                    take.box?.abandon()
                    settings.issue = "No audio arrived. Check your microphone and try again."
                    showSettings()
                    return
                }

                do {
                    let (words, phrases) = try await take.rolling.finish(samples, using: engine) { words in
                        await self.show(words, for: take, partial: true)
                    }
                    guard settings.state == .transcribing else { return }
                    take.phrases += phrases
                    if take.box == nil {
                        await deliver(words, for: take)
                    } else if words.isEmpty {
                        take.box?.abandon()
                        bar.notice("No speech detected")
                    } else {
                        settle(styled(words, for: take), audio: audio, for: take, textAfter: (.now - ended) / .seconds(1))
                        bar.follow()
                    }
                } catch {
                    await engine.stop()
                    recognizer = nil
                    settings.state = .failed
                    bar.hide()
                    settings.issue = "Transcription stopped. Reload the models and try again."
                    let words = styled(take.rolling.visible, for: take), isWanted = dictation === take && !words.isEmpty
                    let problem = "Transcription stopped early. Check for missing words before you paste."
                    if isWanted, take.box != nil {
                        settle(words, audio: audio, for: take, problem: problem)
                    } else {
                        // Words typed into a field stay there.
                        if isWanted, take.draft?.text.isEmpty != false { bar.offer(words, reason: problem) }
                        take.box?.abandon()
                        showSettings()
                    }
                }
            }
        }
    }

    private func settle(_ text: String, audio: Microphone.Audio, for take: Dictation, textAfter: Double? = nil, problem: String? = nil) {
        guard let box = take.box else { return }
        let second = take.secondAudio.map { recording in
            Task {
                let second = await recording.value
                guard newest === take else { return second }
                settings.secondMicrophone = switch second.problem(beside: audio) {
                case nil: "Both microphones recorded your last dictation."
                case .nothingArrived: "Nothing arrived from your second microphone in your last dictation, so check that it’s connected."
                case .silent: "Your second microphone was silent in your last dictation, so check that it isn’t muted."
                case .noSharedClock: "Your second microphone worked, but its recording couldn’t be matched to your last dictation and wasn’t kept."
                }
                return second
            }
        }
        self.box = box
        guard let index = box.settle(text, phrases: take.phrases, audio: audio, began: take.began, textAfter: textAfter,
                                     second: second, problem: problem) else { return }
        Task {
            // An engine that stopped has nobody left to listen.
            let heard = problem == nil ? await reconsider(take, audio.samples, in: box, as: index) : false
            box.finishChecking(heard: heard)
        }
    }

    private func deliver(_ words: String, for take: Dictation) async {
        guard !words.isEmpty else {
            bar.notice("No speech detected")
            discardDraft(take.draft)
            return
        }
        await take.search?.value
        guard dictation === take else { return }
        let text = styled(words, for: take)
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

        let delivery = await take.target?.insert(text, pasteOnly: take.draft?.state == .preview)
        guard dictation === take else { return }
        let reason: String
        switch delivery {
        case .inserted, .posted: return bar.done()
        case .unconfirmed: return bar.offer(text, reason: "Check your document before pasting again.")
        case .changed: reason = "Couldn’t verify the cursor. Copy your text to keep it."
        case nil: reason = AXIsProcessTrusted()
            ? "LocalFlow couldn’t access a text field. Copy your text to paste it yourself."
            : "Copy your text or enable automatic paste in LocalFlow settings."
        }
        // Finder makes a file of any text pasted into it, and words never belong in a password field.
        guard take.app?.bundleIdentifier != "com.apple.finder", Destination.focused()?.secure != true else {
            return bar.offer(text, reason: reason)
        }

        // LocalFlow can't see the cursor, but the app may know where it is.
        let outcome = await withCheckedContinuation { result in
            PasteOffer.paste(text, into: take.app, in: .init(), while: { self.dictation === take }) { result.resume(returning: $0) }
        }
        guard dictation === take else { return }
        guard outcome == .taken else { return bar.offer(text, reason: reason) }
        // An app can read the words and put them nowhere.
        keep(text, pastedInto: take.app?.localizedName ?? "the app")
        bar.done()
    }
}

/// Keeps LocalFlow away from Fn, the keys and the settings until no other copy is open.
@MainActor
private final class Launch: NSObject, NSApplicationDelegate {
    private var flow: LocalFlow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let copies = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
        let others = copies.filter { $0 != .current }.map { OpenCopy($0) }
        Task {
            guard await OpenCopy(.current).makeRoom(among: others, explain: explain) else { return NSApp.terminate(nil) }

            let flow = LocalFlow()
            self.flow = flow
            NSApp.delegate = flow
            flow.applicationDidFinishLaunching(notification)
        }
    }

    private func explain(_ refusal: OpenCopy.Refusal) {
        let alert = NSAlert()
        switch refusal {
        case .alreadyOpen:
            alert.messageText = "LocalFlow is already open"
            alert.informativeText = "Look for the waveform in the menu bar."
        case .stillOpen:
            alert.messageText = "Another LocalFlow is still open"
            alert.informativeText = "Quit it from the waveform in the menu bar, then open this one again."
        }
        // The copy that stays can still ask this one to quit.
        alert.window.preventsApplicationTerminationWhenModal = false
        NSApp.activate()
        alert.runModal()
    }
}

@MainActor
private final class Dictation {
    let mic: Microphone
    var isWireless = false
    var second: Microphone?
    var secondAudio: Task<Microphone.Audio, Never>?
    /// The app in front when it began.
    let app = NSWorkspace.shared.frontmostApplication
    var target: Destination?
    var draft: LiveDraft?
    var search: Task<Void, Never>?
    var box: EditBox?
    let began = Date.now
    var phrases: [Recognizer.Phrase] = []
    let words: DictationWords
    var wordContext: DictationWords.Context
    var rolling = RollingPreview()
    var lastUpdate = 0
    var lastVoice = -12_000

    init(mic: Microphone, target: Destination?, words: DictationWords) {
        self.mic = mic
        self.target = target
        self.words = words
        wordContext = target?.wordsContext ?? .init()
        draft = target?.makeDraft()
    }
}
