import AppKit
import AVFoundation

@MainActor
final class OverlayPanel: NSPanel {
    let status = NSTextField(labelWithString: "")
    let prompt = NSTextField(labelWithString: "")
    let editor = NSTextView(usingTextLayoutManager: false)
    let record = NSButton(title: "Record", target: nil, action: nil)
    let replay = NSButton(title: "Play", target: nil, action: nil)
    let discard = NSButton(title: "Discard", target: nil, action: nil)
    let save = NSButton(title: "Save clip", target: nil, action: nil)

    override var canBecomeKey: Bool { true }

    init() {
        let frame = NSRect(x: 0, y: 0, width: 560, height: 224)
        super.init(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        title = "LocalFlow Capture"
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true

        let overlay = NSVisualEffectView(frame: frame)
        overlay.material = .popover
        overlay.blendingMode = .behindWindow
        overlay.state = .active
        overlay.wantsLayer = true
        overlay.layer?.cornerRadius = 16
        overlay.layer?.masksToBounds = true
        contentView = overlay

        let name = NSTextField(labelWithString: title)
        name.font = .systemFont(ofSize: 13, weight: .semibold)
        status.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        prompt.textColor = .secondaryLabelColor
        prompt.font = .systemFont(ofSize: 13)

        editor.font = .systemFont(ofSize: 15)
        editor.textColor = .labelColor
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.textContainerInset = NSSize(width: 6, height: 8)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        editor.autoresizingMask = .width
        editor.textContainer?.widthTracksTextView = true
        editor.setAccessibilityLabel("Verbatim transcript")

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 528, height: 90))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        editor.frame = scroll.contentView.bounds
        editor.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        scroll.documentView = editor

        let quit = NSButton(title: "Quit", target: NSApp, action: #selector(NSApplication.terminate(_:)))
        let controls = NSStackView(views: [record, replay, discard, save])
        controls.spacing = 8
        record.keyEquivalent = "r"
        replay.keyEquivalent = "p"
        save.keyEquivalent = "s"
        quit.keyEquivalent = "q"
        for button in [record, replay, save, quit] {
            button.keyEquivalentModifierMask = .command
        }

        for view in [name, status, prompt, scroll, controls, quit] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(view)
        }
        NSLayoutConstraint.activate([
            name.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 16),
            name.leadingAnchor.constraint(equalTo: overlay.leadingAnchor, constant: 16),
            status.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            status.trailingAnchor.constraint(equalTo: overlay.trailingAnchor, constant: -16),
            prompt.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            prompt.trailingAnchor.constraint(equalTo: status.trailingAnchor),
            prompt.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 8),
            scroll.topAnchor.constraint(equalTo: prompt.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: status.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: controls.topAnchor, constant: -12),
            controls.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            controls.bottomAnchor.constraint(equalTo: overlay.bottomAnchor, constant: -14),
            quit.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            quit.trailingAnchor.constraint(equalTo: status.trailingAnchor),
        ])

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            let top = visible.maxY - visible.height * 0.22
            setFrameTopLeftPoint(NSPoint(x: visible.midX - frame.width / 2, y: top))
        }
    }
}

@main @MainActor
final class Capture: NSObject, NSApplicationDelegate, NSTextViewDelegate, AVAudioPlayerDelegate {
    private let timeLimit = 30
    private let session = Session(directory: URL.homeDirectory.appending(path: "LocalFlowData"))
    private let panel = OverlayPanel()
    private var engine: AVAudioEngine?
    private var samples: [Float] = []
    private var clip: Data?
    private var player: AVAudioPlayer?

    static func main() {
        umask(0o077)
        let app = NSApplication.shared
        let delegate = Capture()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel.editor.delegate = self
        for button in [panel.record, panel.replay, panel.save, panel.discard] {
            button.target = self
        }
        panel.record.action = #selector(toggleRecording)
        panel.replay.action = #selector(togglePlayback)
        panel.save.action = #selector(save)
        panel.discard.action = #selector(discard)
        reset("Ready")
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
    }

    private func reset(_ message: String) {
        stopPlayback()
        clip = nil
        samples = []
        panel.editor.string = ""
        panel.editor.undoManager?.removeAllActions()
        panel.editor.isEditable = false
        panel.status.textColor = .secondaryLabelColor
        panel.status.stringValue = message
        panel.prompt.stringValue = "Record a short phrase using the default microphone."
        panel.record.title = "Record"
        panel.record.isEnabled = true
        panel.replay.isEnabled = false
        panel.save.isEnabled = false
        panel.discard.isEnabled = false
    }

    @objc private func toggleRecording() {
        if engine != nil {
            stopRecording()
            return
        }

        panel.record.isEnabled = false
        panel.status.stringValue = "Waiting for microphone"
        Task { [self] in
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                reset("Microphone access denied")
                panel.prompt.stringValue = "Allow access in System Settings → Privacy & Security → Microphone."
                return
            }

            guard AVCaptureDevice.default(for: .audio) != nil else {
                reset("No microphone connected")
                return
            }

            let input = AVAudioEngine()
            do {
                try installMicrophoneTap(on: input.inputNode) { [weak self, weak input] chunk in
                    guard let self, let input, self.engine === input else { return }
                    let remaining = self.timeLimit * sampleRate - self.samples.count
                    self.samples.append(contentsOf: chunk.prefix(remaining))
                    if chunk.count >= remaining {
                        self.stopRecording()
                        return
                    }

                    let elapsed = Double(self.samples.count) / Double(sampleRate)
                    self.panel.status.stringValue = String(format: "● Recording  %.1f s", elapsed)
                }
                input.prepare()
                try input.start()
            } catch {
                reset("Microphone unavailable")
                panel.prompt.stringValue = "Check the input device in System Settings → Sound and try again."
                return
            }

            engine = input
            panel.record.isEnabled = true
            panel.record.title = "Stop"
            panel.prompt.stringValue = "Click Stop when you finish speaking. Recording stops after \(timeLimit) seconds."
            panel.status.textColor = .systemRed
            panel.status.stringValue = "● Recording"
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeLimit)) { [weak input] in
                if let input, self.engine === input { self.stopRecording() }
            }
        }
    }

    private func stopRecording() {
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        guard samples.contains(where: { abs($0) > 1e-6 }) else {
            reset("No audio received")
            panel.prompt.stringValue = "Check the microphone input level, then record again."
            return
        }

        clip = wav(samples)
        panel.status.textColor = .labelColor
        panel.status.stringValue = String(format: "Review  %.1f s", Double(samples.count) / Double(sampleRate))
        samples = []
        panel.prompt.stringValue = "Play the clip and type exactly what you said, including filler words."
        panel.record.title = "Record"
        panel.record.isEnabled = false
        panel.editor.isEditable = true
        panel.replay.isEnabled = true
        panel.discard.isEnabled = true
        panel.makeFirstResponder(panel.editor)
    }

    private var transcript: String {
        panel.editor.string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func textDidChange(_ notification: Notification) {
        panel.save.isEnabled = clip != nil && !transcript.isEmpty
    }

    @objc private func togglePlayback() {
        if player != nil {
            stopPlayback()
            return
        }

        guard let clip else { return }
        let audio = try? AVAudioPlayer(data: clip)
        audio?.delegate = self
        guard let audio, audio.play() else {
            panel.status.stringValue = "Playback unavailable"
            return
        }
        player = audio
        panel.replay.title = "Stop playback"
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            if let current = self.player, ObjectIdentifier(current) == finished {
                self.stopPlayback()
            }
        }
    }

    private func stopPlayback() {
        player?.stop()
        player = nil
        panel.replay.title = "Play"
    }

    @objc private func discard() {
        reset("Discarded")
    }

    @objc private func save() {
        guard let clip, !transcript.isEmpty else { return }
        do {
            try session.save(audio: clip, text: transcript)
            reset("Saved to ~/LocalFlowData")
        } catch {
            stopPlayback()
            NSAlert(error: error).beginSheetModal(for: panel)
        }
    }
}
