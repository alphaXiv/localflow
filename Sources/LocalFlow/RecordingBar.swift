import AppKit

/// Shows a dictation where its words land: a bead beside the caret, or on a card of its own when no field can show it.
@MainActor
final class RecordingBar: NSPanel {
    let indicator = DictationIndicator()
    private var caretPoll: Timer?
    private var target: Destination? {
        didSet {
            caretPoll?.invalidate()
            guard target != nil else { return }
            // Scrolling or moving a window moves the caret without a draft update.
            caretPoll = .scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.follow() }
            }
        }
    }
    private weak var box: EditBox?
    private var handsFree = false
    private var motion: OverlayMotion?
    private var displayLink: CADisplayLink?
    private var lastStep: TimeInterval = 0

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        // One level under the bead, which rests on the card when there is no caret.
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        indicator.onHidden = { [weak self] in
            if self?.card?.live == true { self?.dismiss() }
        }
    }

    required init?(coder: NSCoder) { nil }

    private var card: TranscriptCard? { contentView as? TranscriptCard }

    func listen(handsFree: Bool, at target: Destination?) {
        self.handsFree = handsFree
        self.target = target
        contentView = nil
        orderOut(nil)
        guard let place = caretPlace ?? openCard() else { return }
        indicator.begin(at: place, handsFree: handsFree)
        announce("Listening")
    }

    /// The words go into `box`, so only the bead is shown.
    func listen(handsFree: Bool, in box: EditBox) {
        self.box = box
        listen(handsFree: handsFree, at: nil)
    }

    /// The words on a card that nobody has copied or discarded yet.
    var heldWords: String? {
        guard let card, !card.live, motion?.action != .dismiss else { return nil }
        return card.transcript.string
    }

    func meter(_ level: CGFloat) {
        indicator.meter(level)
    }

    /// The draft changed. Words that weren't typed into the field are shown on the card.
    func draft(_ text: String, typed: Bool) {
        if !typed {
            target = nil
            if card == nil, indicator.isActive { _ = openCard() }
        }
        if let card, card.live {
            card.update(text)
            run()
        }
        follow()
    }

    func followDraft(at editor: Destination) {
        target = editor
        follow()
    }

    /// What became of the words in `box`. A bead that is busy with another dictation stays with that one.
    func cue(_ cue: EditBox.BeadCue, from box: EditBox) {
        guard self.box === box else { return }
        switch cue {
        case .scatter(let places):
            // The questions may have moved the words that the bead rests after.
            follow()
            return indicator.scatter(to: places)
        case .check: indicator.complete()
        case .leave: indicator.dismiss()
        }
        self.box = nil
    }

    /// The words went into another app, so a check shows at its caret.
    func land(at target: Destination) {
        guard !indicator.isActive, let caret = target.trailingCaret,
              let place = place(after: caret.bounds, atEnd: caret.atEnd) else { return }
        indicator.land(at: place)
    }

    func follow() {
        if let place = caretPlace {
            if card?.live == true { dismiss() }
            indicator.follow(place)
        } else if let card, card.live, let place = place(on: card) {
            indicator.follow(place)
        }
    }

    private var caretPlace: DictationIndicator.Place? {
        if let box { return box.beadPlace }
        guard let caret = target?.trailingCaret else { return nil }
        return place(after: caret.bounds, atEnd: caret.atEnd)
    }

    private func place(on card: TranscriptCard) -> DictationIndicator.Place? {
        card.caret.flatMap { place(after: $0, atEnd: true) }
    }

    private func place(after caret: NSRect, atEnd: Bool) -> DictationIndicator.Place? {
        DictationIndicator.place(after: caret, atEnd: atEnd, reach: handsFree ? MarkSim.controlsEnd + 4 : 0,
                                 screens: NSScreen.screens.map(\.visibleFrame))
    }

    func processing() {
        indicator.release()
        announce("Transcribing")
    }

    /// The final text is in the field.
    func done() {
        follow()
        target = nil
        indicator.complete()
    }

    func cancel() {
        target = nil
        box = nil
        indicator.cancel()
        dismiss()
    }

    /// Says why a dictation didn't start, on a card unless one is still holding text.
    func refuse(_ reason: String) {
        handsFree = false
        if card == nil, let place = openCard() { indicator.begin(at: place, handsFree: false) }
        notice(reason)
    }

    func notice(_ message: String) {
        target = nil
        box = nil
        indicator.notice(message)
        announce(message)
    }

    /// The text couldn't go into a field, so the card keeps it for copying.
    func offer(_ text: String, reason: String) {
        target = nil
        indicator.dismiss()
        if card?.live != true { _ = openCard() }
        guard let card else { return }

        card.offer(text, reason: reason)
        ignoresMouseEvents = false
        let grown = NSRect(x: frame.minX, y: frame.minY - TranscriptCard.liveInset, width: frame.width, height: card.height)
        animate(.card, to: OverlayPose(frame: grown))
        announce(reason)
    }

    func hide() {
        target = nil
        box = nil
        indicator.dismiss()
        dismiss()
    }

    /// Opens the card on the pointer's display, and returns the bead's place on it.
    private func openCard() -> DictationIndicator.Place? {
        guard let area = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame
        else { return nil }
        let card = TranscriptCard(handsFree: handsFree)
        alphaValue = 0.01
        setFrame(NSRect(x: (area.midX - TranscriptCard.width / 2).rounded(), y: area.minY + 14 + TranscriptCard.liveInset,
                        width: TranscriptCard.width, height: card.height), display: false)
        contentView = card
        ignoresMouseEvents = true
        orderFrontRegardless()
        animate(.card, to: OverlayPose(frame: frame))
        return place(on: card)
    }

    private func announce(_ label: String) {
        title = label
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: label, .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }

    private func dismiss() {
        guard isVisible, motion?.action != .dismiss else { return }
        ignoresMouseEvents = true
        animate(.dismiss, to: OverlayPose(frame: frame, opacity: 0))
    }

    private func animate(_ action: OverlayMotion.Action, to destination: OverlayPose) {
        motion = OverlayMotion(action: action, from: OverlayPose(frame: frame, opacity: alphaValue), to: destination,
                               start: CACurrentMediaTime(), reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        run()
    }

    /// Steps every frame until the card has stopped moving.
    private func run() {
        guard displayLink == nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        lastStep = CACurrentMediaTime()
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick(_ link: CADisplayLink) { step(to: link.targetTimestamp) }

    /// Moves the card to its frame for `now`. The display link calls this; tests call it to run without a display.
    func step(to now: TimeInterval) {
        var next = frame
        var moving = false

        if let motion {
            let pose = motion.sample(at: now)
            next = pose.frame
            alphaValue = max(0.01, pose.opacity)
            moving = now < motion.start + motion.duration
            if !moving {
                self.motion = nil
                invalidateShadow()
            }
        }

        // A live card is as tall as the text it has brought into view, and grows upward.
        if let card, card.live {
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            moving = card.scroll(by: max(0, now - lastStep), reduced: reduced) || moving
            next.size.height = card.height
        }
        lastStep = now

        let scale = screen?.backingScaleFactor ?? 1
        next = NSRect(x: (next.minX * scale).rounded() / scale, y: (next.minY * scale).rounded() / scale,
                      width: (next.width * scale).rounded() / scale, height: (next.height * scale).rounded() / scale)
        if next != frame { setFrame(next, display: true) }

        guard !moving else { return }
        displayLink?.invalidate()
        displayLink = nil
        if alphaValue <= 0.01 {
            orderOut(nil)
            contentView = nil
        }
    }
}

/// A card for words that have no field to go into. It opens as a few lines of live draft with the bead after them and
/// grows with the draft. When the final text needs copying, it grows a heading and its buttons around those lines.
final class TranscriptCard: NSView {
    static let width: CGFloat = 420
    /// How far the live card's lower edge sits above the full card's, so the text stays put when the card grows.
    static let liveInset: CGFloat = 44
    /// The text area starts four lines tall and grows to thirteen, about two and a half times the opening card.
    private static let shown: ClosedRange<CGFloat> = 68...221

    let transcript = NSTextView()
    private(set) var live = true
    /// The height the card wants: its text area and margins while live, then the whole transcript card.
    private(set) var height: CGFloat = TranscriptCard.shown.lowerBound + 32
    /// How tall the card was when it began growing its heading and buttons.
    private var liveHeight: CGFloat = 0
    /// How much of the text, measured from its top, has come into view. It eases after the text's height.
    private var reveal: CGFloat = 0
    private let scroll = NSScrollView(frame: NSRect(x: 18, y: 16, width: 384, height: TranscriptCard.shown.lowerBound))
    private let fades = EdgeFades()
    private let heading = NSTextField(wrappingLabelWithString: "")
    private let hint = NSTextField(labelWithString: "Scroll for more")
    private let copyButton = NSButton(title: "Copy", target: nil, action: #selector(copyTranscript))
    private let discardButton = NSButton(title: "Discard", target: nil, action: #selector(closeCard))

    init(handsFree: Bool) {
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: height))
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(fade), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)

        transcript.frame = NSRect(origin: .zero, size: scroll.contentSize)
        transcript.autoresizingMask = .width
        transcript.isVerticallyResizable = true
        transcript.isHorizontallyResizable = false
        transcript.textContainer?.widthTracksTextView = false
        transcript.textContainer?.lineFragmentPadding = 0
        transcript.isEditable = false
        transcript.isSelectable = false
        transcript.drawsBackground = false
        transcript.font = .systemFont(ofSize: 14)
        transcript.textColor = .labelColor
        transcript.setAccessibilityLabel("Live draft")
        // Lines end clear of the scroller a long transcript gains, and of the hands-free tray.
        transcript.textContainer?.containerSize = NSSize(width: handsFree ? 338 : 368, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = transcript
        addSubview(scroll)
        addSubview(fades)

        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        hint.textColor = .secondaryLabelColor
        hint.font = .systemFont(ofSize: 12)
        hint.frame.size = NSSize(width: 160, height: 17)
        copyButton.bezelColor = .controlAccentColor
        copyButton.frame.size = NSSize(width: 90, height: 30)
        discardButton.frame.size = NSSize(width: 84, height: 30)
        for view in [heading, hint, copyButton, discardButton] {
            (view as? NSButton)?.target = self
            view.isHidden = true
            addSubview(view)
        }
        arrange()
    }

    required init?(coder: NSCoder) { nil }

    func update(_ text: String) {
        transcript.string = text
    }

    private var textHeight: CGFloat {
        guard let layout = transcript.layoutManager, let container = transcript.textContainer else { return 0 }
        layout.ensureLayout(for: container)
        transcript.sizeToFit()
        return ceil(layout.usedRect(for: container).height)
    }

    /// Eases the view toward the end of the text over `elapsed` seconds. Returns whether it is still moving.
    func scroll(by elapsed: TimeInterval, reduced: Bool) -> Bool {
        let target = textHeight
        let next = reduced ? target : reveal + (target - reveal) * (1 - exp(-elapsed / 0.065))
        reveal = abs(target - next) < 0.25 ? target : next
        show()
        return reveal != target
    }

    /// Sizes the text area to what has come into view, and scrolls once it is as tall as it gets.
    private func show() {
        let shown = min(max(reveal, Self.shown.lowerBound), Self.shown.upperBound)
        scroll.frame.size.height = shown
        if live { height = shown + 32 }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, reveal - shown)))
        scroll.reflectScrolledClipView(scroll.contentView)
        fade()
    }

    @objc private func fade() {
        let visible = scroll.contentView.bounds
        fades.frame = NSRect(x: scroll.frame.minX, y: scroll.frame.minY, width: 368, height: scroll.frame.height)
        // The live view follows the end of the text, so only finished text can have more below.
        fades.strengths = (top: min(1, max(0, visible.minY / 20)),
                           bottom: live ? 0 : min(1, max(0, (transcript.frame.height - visible.maxY) / 20)))
    }

    /// Where the live text ends on screen once the view has caught up with it. The bead waits there for a new line.
    var caret: NSRect? {
        guard let window, let layout = transcript.layoutManager, let container = transcript.textContainer else { return nil }
        let bottom = max(textHeight, Self.shown.lowerBound)
        // Empty text and text ending in a newline get a line fragment of their own.
        var end = layout.extraLineFragmentRect
        if end.height == 0, layout.numberOfGlyphs > 0 {
            let last = layout.boundingRect(forGlyphRange: NSRange(location: layout.numberOfGlyphs - 1, length: 1), in: container)
            end = NSRect(x: last.maxX, y: last.minY, width: 0, height: last.height)
        }
        return NSRect(x: window.frame.minX + scroll.frame.minX + end.minX, y: window.frame.minY + 16 + bottom - end.maxY,
                      width: 0, height: end.height)
    }

    func offer(_ text: String, reason: String) {
        let cold = transcript.string.isEmpty
        live = false
        liveHeight = bounds.height
        heading.stringValue = reason
        let available = NSRect(x: 0, y: 0, width: 388, height: CGFloat.greatestFiniteMagnitude)
        heading.frame.size = NSSize(width: 388, height: ceil(heading.cell?.cellSize(forBounds: available).height ?? 17))

        transcript.string = text
        transcript.isSelectable = true
        transcript.setAccessibilityLabel("Transcript")
        reveal = textHeight
        show()
        height = heading.frame.height + 86 + scroll.frame.height
        scroll.hasVerticalScroller = reveal > scroll.frame.height
        // A scroller that stays visible shows there is more than these lines.
        scroll.scrollerStyle = .legacy
        // A card that showed the draft stays with its end; one that opens on finished text starts at its beginning.
        if cold { transcript.scrollRangeToVisible(NSRange(location: 0, length: 0)) }

        copyButton.title = scroll.hasVerticalScroller ? "Copy All" : "Copy"
        for view in [heading, copyButton, discardButton] { view.isHidden = false }
        hint.isHidden = !scroll.hasVerticalScroller
        arrange()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        arrange()
        needsDisplay = true
    }

    /// The text keeps its place on screen while the card grows down by `liveInset` and up to its full height.
    private func arrange() {
        let grown = live ? 0 : height > liveHeight ? min(1, max(0, (bounds.height - liveHeight) / (height - liveHeight))) : 1
        scroll.frame.origin.y = 16 + Self.liveInset * grown
        heading.frame.origin = NSPoint(x: 16, y: scroll.frame.maxY + 11)
        hint.frame.origin = NSPoint(x: 18, y: scroll.frame.minY - 40)
        discardButton.frame.origin = NSPoint(x: 222, y: scroll.frame.minY - 48)
        copyButton.frame.origin = NSPoint(x: 314, y: scroll.frame.minY - 48)
        for view in [heading, hint, copyButton, discardButton] { view.alphaValue = grown }
        fade()
    }

    override func draw(_ dirtyRect: NSRect) {
        let background = NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16)
        NSColor.windowBackgroundColor.setFill()
        background.fill()
        NSColor.separatorColor.setStroke()
        background.stroke()
    }

    @objc private func copyTranscript() {
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        if clipboard.setString(transcript.string, forType: .string) {
            closeCard()
        } else {
            heading.stringValue = "Couldn’t copy. Select the text and Control-click to copy."
        }
    }

    @objc private func closeCard() { (window as? RecordingBar)?.hide() }
}

/// Dissolves text into the card at an edge that more of it lies beyond.
final class EdgeFades: NSView {
    private let color: NSColor
    private let depth: CGFloat
    private let radius: CGFloat
    var strengths = (top: CGFloat(0), bottom: CGFloat(0)) {
        didSet { if strengths != oldValue { needsDisplay = true } }
    }

    /// `radius` rounds the top corners.
    init(_ color: NSColor = .windowBackgroundColor, depth: CGFloat = 22, radius: CGFloat = 0) {
        self.color = color
        self.depth = depth
        self.radius = radius
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSBezierPath(roundedRect: NSRect(x: 0, y: -radius, width: bounds.width, height: bounds.height + radius), xRadius: radius, yRadius: radius).addClip()
        let depth = min(depth, bounds.height / 2)
        let edges = [(strengths.top, NSRect(x: 0, y: bounds.maxY - depth, width: bounds.width, height: depth), CGFloat(-90)),
                     (strengths.bottom, NSRect(x: 0, y: 0, width: bounds.width, height: depth), CGFloat(90))]
        for (strength, rect, angle) in edges where strength > 0 {
            NSGradient(starting: color.withAlphaComponent(strength), ending: color.withAlphaComponent(0))?.draw(in: rect, angle: angle)
        }
    }
}
