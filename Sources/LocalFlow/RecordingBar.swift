import AppKit
import SwiftUI

@MainActor
final class RecordingBar: NSPanel {
    var onCancel: () -> Void = {}
    var onFinish: () -> Void = {}

    private var edge: RecordingEdge {
        get { RecordingEdge(rawValue: UserDefaults.standard.string(forKey: "recordingEdge") ?? "") ?? .bottom }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "recordingEdge") }
    }

    private var caption: DraftCaption? {
        willSet { caption?.orderOut(nil) }
    }
    private let indicator = DictationIndicator()
    private var releaseLayout: (() -> Void)?
    private var target: Destination? {
        didSet {
            releaseLayout?()
            releaseLayout = target?.requestTextLayout()
        }
    }
    private var guides: NSPanel?
    private var motion: OverlayMotion?
    private var displayLink: CADisplayLink?
    private var lastFrameTime: TimeInterval = 0
    private var dragPoint: CGPoint?

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
    }

    required init?(coder: NSCoder) { nil }

    func listen(handsFree: Bool, at target: Destination?) {
        guard let display = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })
                ?? NSScreen.main else { return }
        let capsule = RecordingCapsule(mode: handsFree ? .handsFree : .hold, edge: edge)
        let frame = edge.frame(for: capsule.frame.size, in: display.visibleFrame)
        let start = edge.frame(for: edge.capsuleSize(length: 72), in: display.visibleFrame)
        show(capsule, label: "Listening", action: .appear, start: start,
             to: OverlayPose(frame: frame, controls: handsFree ? 1 : 0))
        indicator.mark.acceptedAt = nil
        followDraft(at: target)
    }

    func meter(_ level: CGFloat) {
        (contentView as? RecordingCapsule)?.meter(level)
    }

    func preview(_ text: String) {
        guard !ignoresMouseEvents, contentView is RecordingCapsule else { return }
        target = nil
        if caption == nil { caption = DraftCaption() }
        caption?.update(text)
        if guides == nil, motion?.action != .dock {
            caption?.present(beside: self, edge: edge)
            followDraft()
        }
    }

    func followDraft(at editor: Destination? = nil) {
        if let editor { target = editor }
        guard !ignoresMouseEvents, guides == nil, motion?.action != .dock,
              contentView is RecordingCapsule else { return }
        let location: NSRect
        if let caret = target?.trailingCaret,
           let rect = DictationIndicator.frame(after: caret.bounds, atEnd: caret.atEnd,
                                               screens: NSScreen.screens.map(\.visibleFrame)) {
            location = rect
        } else {
            let center: NSPoint
            if let caption, caption.isVisible {
                center = caption.indicatorCenter
            } else {
                let bar = motion?.to.frame ?? frame
                center = NSPoint(x: edge == .right ? bar.minX - 16 : bar.maxX + 16, y: bar.midY)
            }
            let side = DictationIndicator.size
            location = NSRect(x: (center.x - side / 2).rounded(), y: (center.y - side / 2).rounded(),
                              width: side, height: side)
        }
        if location != indicator.frame { indicator.setFrame(location, display: false) }
        if !indicator.isVisible {
            indicator.mark.update(at: CACurrentMediaTime())
            indicator.orderFrontRegardless()
        }
    }

    func processing() {
        guard let capsule = contentView as? RecordingCapsule, let display = screen ?? NSScreen.main else { return }
        clearGuides()
        capsule.beginProcessing()
        indicator.mark.acceptedAt = CACurrentMediaTime()
        announce("Transcribing")
        let frame = edge.frame(for: edge.capsuleSize(length: 84), in: display.visibleFrame)
        animate(.process, to: OverlayPose(frame: frame, processing: 1))
    }

    func notice(_ message: String) {
        guard let display = screen ?? NSScreen.main else { return }
        let view = NSHostingView(rootView: Text(message)
            .font(.callout.weight(.medium)).foregroundStyle(.white)
            .padding(.horizontal, 14).frame(height: 30).background(.black, in: Capsule()))
        let frame = edge.frame(for: view.fittingSize, in: display.visibleFrame)
        show(view, label: message, action: .card, start: frame, to: OverlayPose(frame: frame))
        Task { [weak self, weak view] in
            try? await Task.sleep(for: .seconds(2))
            if let view, self?.contentView === view { self?.hide() }
        }
    }

    func offer(_ text: String, reason: String) {
        guard let display = screen ?? NSScreen.main else { return }
        let card = TranscriptCard(text: text, reason: reason)
        let frame = edge.frame(for: card.frame.size, in: display.visibleFrame)
        let start = frame.offsetBy(dx: edge == .bottom ? 0 : (edge == .left ? -12 : 12),
                                   dy: edge == .bottom ? -12 : 0)
        show(card, label: reason, action: .card, start: start, to: OverlayPose(frame: frame))
    }

    func hide() {
        target = nil
        indicator.orderOut(nil)
        caption = nil
        guard isVisible, motion?.action != .dismiss else { return }
        clearGuides()
        ignoresMouseEvents = true
        var end = pose
        end.opacity = 0
        end.controls = 0
        if contentView is RecordingCapsule {
            let length = min(54, max(frame.width, frame.height))
            let size = edge.capsuleSize(length: length)
            end.frame = NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2,
                               width: size.width, height: size.height)
        }
        animate(.dismiss, to: end)
    }

    private var pose: OverlayPose {
        let capsule = contentView as? RecordingCapsule
        return OverlayPose(frame: frame, opacity: alphaValue, controls: capsule?.controls ?? 0,
                           processing: capsule?.processing ?? 0)
    }

    private func announce(_ label: String) {
        title = label
        NSAccessibility.post(element: self, notification: .announcementRequested, userInfo: [
            .announcement: label, .priority: NSAccessibilityPriorityLevel.medium.rawValue
        ])
    }

    private func show(_ view: NSView, label: String, action: OverlayMotion.Action, start: NSRect, to: OverlayPose) {
        target = nil
        indicator.orderOut(nil)
        caption = nil
        clearGuides()
        ignoresMouseEvents = false
        alphaValue = 0.01
        contentView = nil
        setFrame(start, display: false)
        contentView = view
        (view as? RecordingCapsule)?.present(controls: 0, processing: 0)
        orderFrontRegardless()
        announce(label)
        animate(action, to: to)
    }

    private func animate(_ action: OverlayMotion.Action, to destination: OverlayPose) {
        let now = CACurrentMediaTime()
        motion = OverlayMotion(action: action, from: pose, to: destination, start: now,
                               reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if displayLink == nil {
            let link = self.displayLink(target: self, selector: #selector(tick(_:)))
            lastFrameTime = now
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        let dt = max(0, now - lastFrameTime)
        let refreshCaret = Int(now * 2) != Int(lastFrameTime * 2)
        lastFrameTime = now
        let capsule = contentView as? RecordingCapsule
        if let motion {
            var next = motion.sample(at: now)
            if let dragPoint {
                next.frame.origin = NSPoint(x: dragPoint.x - next.frame.width / 2,
                                            y: dragPoint.y - next.frame.height / 2)
            }
            let scale = screen?.backingScaleFactor ?? 1
            let rect = NSRect(x: (next.frame.minX * scale).rounded() / scale,
                              y: (next.frame.minY * scale).rounded() / scale,
                              width: (next.frame.width * scale).rounded() / scale,
                              height: (next.frame.height * scale).rounded() / scale)
            if rect.size != frame.size { setFrame(rect, display: false) }
            else if rect.origin != frame.origin { setFrameOrigin(rect.origin) }
            let opacity = max(0.01, next.opacity)
            if alphaValue != opacity { alphaValue = opacity }
            capsule?.present(controls: next.controls, processing: next.processing)

            if now >= motion.start + motion.duration {
                self.motion = nil
                invalidateShadow()
                if motion.action == .dock || motion.action == .process {
                    caption?.present(beside: self, edge: edge)
                }
                if motion.action != .dismiss { followDraft() }
                if motion.action == .dismiss {
                    orderOut(nil)
                    contentView = nil
                }
            }
        }
        (guides?.contentView as? EdgeGuides)?.advance(by: dt)
        if let capsule, isVisible {
            capsule.advance(by: dt)
            if refreshCaret, target != nil { followDraft() }
            if indicator.isVisible { indicator.mark.update(at: now) }
        } else if motion == nil {
            link.invalidate()
            displayLink = nil
        }
    }

    private func clearGuides() {
        dragPoint = nil
        guard let panel = guides else { return }
        guides = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            panel.animator().alphaValue = 0
        } completionHandler: {
            Task { @MainActor in panel.orderOut(nil) }
        }
    }

    fileprivate func drag(to point: NSPoint, capsule: RecordingCapsule) {
        guard !ignoresMouseEvents, capsule === contentView, let display = screen else { return }
        if guides == nil {
            indicator.orderOut(nil)
            caption?.orderOut(nil)
            let panel = NSPanel(contentRect: display.frame, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: true)
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = collectionBehavior
            panel.level = level
            panel.contentView = EdgeGuides(screenSize: display.frame.size,
                                           area: panel.convertFromScreen(display.visibleFrame),
                                           length: capsule.length)
            panel.alphaValue = 0
            panel.order(.below, relativeTo: windowNumber)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                panel.animator().alphaValue = 1
            }
            guides = panel
            let dot = NSRect(x: point.x - 15, y: point.y - 15, width: 30, height: 30)
            animate(.collect, to: OverlayPose(frame: dot))
        }

        guard let guides, let overlay = guides.contentView as? EdgeGuides else { return }
        overlay.highlight(at: guides.convertPoint(fromScreen: point))
        let area = display.visibleFrame
        let center = NSPoint(x: min(max(point.x, area.minX + 15), area.maxX - 15),
                             y: min(max(point.y, area.minY + 15), area.maxY - 15))
        dragPoint = center
        setFrameOrigin(NSPoint(x: center.x - frame.width / 2, y: center.y - frame.height / 2))
    }

    fileprivate func drop(_ capsule: RecordingCapsule) {
        guard capsule === contentView, let guides, let overlay = guides.contentView as? EdgeGuides,
              let target = overlay.nearest else { return }
        edge = target.edge
        let destination = guides.convertToScreen(target.frame)
        clearGuides()
        animate(.dock, to: OverlayPose(frame: destination, controls: capsule.handsFree ? 1 : 0))
    }
}

@MainActor
final class DraftCaption: NSPanel {
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 368, height: 36),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        let background = NSBox(frame: frame)
        background.boxType = .custom
        background.titlePosition = .noTitle
        background.contentViewMargins = .zero
        background.fillColor = .black
        background.borderWidth = 0
        background.cornerRadius = 18
        contentView = background

        let tag = NSTextField(labelWithString: "Preview")
        tag.font = .systemFont(ofSize: 12, weight: .semibold)
        tag.textColor = NSColor.white.withAlphaComponent(0.72)
        tag.sizeToFit()
        tag.setFrameOrigin(NSPoint(x: 14, y: floor((frame.height - tag.frame.height) / 2)))
        background.contentView?.addSubview(tag)

        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingHead
        label.maximumNumberOfLines = 1
        label.setAccessibilityLabel("Live draft")
        let x = tag.frame.maxX + 8
        let height = label.intrinsicContentSize.height
        label.frame = NSRect(x: x, y: floor((frame.height - height) / 2), width: frame.width - x - 36, height: height)
        background.contentView?.addSubview(label)
    }

    var indicatorCenter: NSPoint {
        let end = label.frame.minX + min(label.frame.width, label.intrinsicContentSize.width)
        return NSPoint(x: frame.minX + end + 18, y: frame.midY + 1)
    }

    func update(_ text: String) {
        label.setAccessibilityValue(text)
        var tail = text.suffix(100)
        while true {
            label.stringValue = tail.startIndex == text.startIndex ? String(tail) : "… " + tail
            guard label.intrinsicContentSize.width > label.frame.width,
                  let space = tail.firstIndex(of: " ") else { break }
            tail = tail[tail.index(after: space)...]
        }
    }

    func origin(beside bar: NSRect, edge: RecordingEdge, in area: NSRect) -> NSPoint? {
        var point = NSPoint(x: bar.maxX + 10, y: bar.midY - frame.height / 2)
        if edge == .right {
            point.x = bar.minX - 10 - frame.width
        } else if edge == .bottom, point.x + frame.width > area.maxX {
            point = NSPoint(x: bar.midX - frame.width / 2, y: bar.maxY + 10)
        }
        return area.contains(NSRect(origin: point, size: frame.size)) ? point : nil
    }

    func present(beside bar: RecordingBar, edge: RecordingEdge) {
        guard !isVisible, let area = bar.screen?.visibleFrame,
              let origin = origin(beside: bar.frame, edge: edge, in: area) else { return }
        setFrameOrigin(origin)
        level = bar.level
        collectionBehavior = bar.collectionBehavior
        alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 0
        order(.above, relativeTo: bar.windowNumber)
        if alphaValue == 0 {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                animator().alphaValue = 1
            }
        }
    }
}

enum RecordingEdge: String, CaseIterable {
    case bottom, left, right

    func capsuleSize(length: CGFloat) -> NSSize {
        self == .bottom ? NSSize(width: length, height: 30) : NSSize(width: 30, height: length)
    }

    func frame(for size: NSSize, in area: NSRect) -> NSRect {
        var frame = NSRect(x: area.midX - size.width / 2, y: area.midY - size.height / 2,
                           width: size.width, height: size.height)
        switch self {
        case .left: frame.origin.x = area.minX + 14
        case .right: frame.origin.x = area.maxX - size.width - 14
        case .bottom: frame.origin.y = area.minY + 14
        }
        frame.origin.x.round()
        frame.origin.y.round()
        return frame
    }
}

final class EdgeGuides: NSView {
    private var strengths = [RecordingEdge: CGFloat]()
    private let targets: [(edge: RecordingEdge, frame: NSRect)]
    private(set) var nearest: (edge: RecordingEdge, frame: NSRect)?

    init(screenSize: NSSize, area: NSRect, length: CGFloat) {
        targets = RecordingEdge.allCases.map { edge in
            let size = edge.capsuleSize(length: length)
            return (edge, edge.frame(for: size, in: area))
        }
        super.init(frame: NSRect(origin: .zero, size: screenSize))
    }

    required init?(coder: NSCoder) { nil }

    func highlight(at point: NSPoint) {
        func distance(_ frame: NSRect) -> CGFloat {
            hypot(frame.midX - point.x, frame.midY - point.y)
        }
        let candidate = targets.min { distance($0.frame) < distance($1.frame) }
        if candidate?.edge != nearest?.edge {
            nearest = candidate
            if window == nil || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                advance(by: 1)
            }
        }
    }

    func advance(by elapsed: TimeInterval) {
        for (edge, rect) in targets {
            let level = strengths[edge] ?? 0
            let target: CGFloat = edge == nearest?.edge ? 1 : 0
            guard abs(level - target) > 0.001 else { continue }
            strengths[edge] = target + (level - target) * exp(-elapsed / 0.045)
            setNeedsDisplay(rect.insetBy(dx: -10, dy: -10))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.36).setFill()
        bounds.fill()
        for (edge, rect) in targets {
            let level = strengths[edge] ?? 0
            let rim = 3 + 3 * level
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: -rim, dy: -rim), xRadius: 15 + rim, yRadius: 15 + rim)
            NSColor.white.withAlphaComponent(0.07 + 0.23 * level).setFill()
            path.fill()
            NSColor.white.withAlphaComponent(0.55 + 0.45 * level).setStroke()
            path.lineWidth = 1 + level
            path.stroke()
        }
    }
}

final class RecordingCapsule: NSView {
    enum Mode { case handsFree, hold, processing }

    private(set) var mode: Mode
    private var samples = [CGFloat](repeating: 0, count: 10)
    private var levels = [CGFloat](repeating: 0, count: 10)
    private var spin: CGFloat = 0
    private var dragging = false
    private lazy var cancel = NSButton()
    private lazy var finish = NSButton()
    private(set) var controls: CGFloat
    private(set) var processing: CGFloat

    var handsFree: Bool { mode == .handsFree }
    var length: CGFloat {
        switch mode {
        case .handsFree: 102
        case .hold: 72
        case .processing: 84
        }
    }

    init(mode: Mode, edge: RecordingEdge) {
        self.mode = mode
        controls = mode == .handsFree ? 1 : 0
        processing = mode == .processing ? 1 : 0
        super.init(frame: .zero)
        appearance = NSAppearance(named: .darkAqua)
        toolTip = "Drag to the bottom or either side of your screen"
        if handsFree {
            configure(cancel, symbol: "xmark", size: 10, label: "Cancel", action: #selector(cancelRecording))
            configure(finish, symbol: "checkmark.circle.fill", size: 18, label: "Finish", action: #selector(finishRecording))
        }
        orient(edge: edge)
        if mode == .processing { beginProcessing() }
    }

    required init?(coder: NSCoder) { nil }

    private func configure(_ button: NSButton, symbol: String, size: CGFloat, label: String, action: Selector) {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.image = image?.withSymbolConfiguration(.init(pointSize: size, weight: .bold))
        button.imagePosition = .imageOnly
        button.isBordered = false
        button.contentTintColor = .white
        button.setAccessibilityLabel(label)
        button.toolTip = label
        button.target = self
        button.action = action
        addSubview(button)
    }

    func orient(edge: RecordingEdge) {
        setFrameSize(edge.capsuleSize(length: length))
        present(controls: controls, processing: processing)
    }

    func present(controls: CGFloat, processing: CGFloat) {
        self.controls = controls
        self.processing = processing
        if !subviews.isEmpty {
            cancel.frame = NSRect(x: 0, y: bounds.maxY - 30, width: 30, height: 30)
            finish.frame = NSRect(x: bounds.maxX - 30, y: 0, width: 30, height: 30)
            let room = min(1, max(0, (max(bounds.width, bounds.height) - 72) / 25))
            for button in [cancel, finish] {
                button.alphaValue = controls * room
                button.isHidden = button.alphaValue < 0.01
            }
        }
        needsDisplay = true
    }

    func beginProcessing() {
        mode = .processing
        dragging = false
        toolTip = "Transcribing"
        setAccessibilityLabel("Transcribing")
        window?.invalidateCursorRects(for: self)
    }

    func meter(_ level: CGFloat) {
        guard mode != .processing else { return }
        samples.removeFirst()
        samples.append(min(1, max(0, level)))
    }

    func advance(by elapsed: TimeInterval) {
        for i in levels.indices {
            let delta = samples[i] - levels[i]
            let response = delta > 0 ? 0.027 : 0.065
            levels[i] += delta * (1 - exp(-elapsed / response))
        }
        if mode == .processing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            spin = (spin + elapsed * 1.2).truncatingRemainder(dividingBy: 1)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 15, yRadius: 15).fill()

        let vertical = bounds.height > bounds.width
        let length = max(bounds.width, bounds.height)
        let shift = max(0, (processing - 0.4) / 0.6)
        for (index, level) in levels.enumerated() {
            let offset = (CGFloat(index) - CGFloat(levels.count - 1) / 2) * 4 - 11 * shift
            let visibility = min(1, max(0, (length / 2 - abs(offset) - 3) / 3))
            guard visibility > 0 else { continue }
            NSColor.white.withAlphaComponent(visibility * (1 - processing * 0.62)).setFill()
            let height = 2 + level * 16 * min(1, length / 54)
            let rect = vertical
                ? NSRect(x: bounds.midX - height / 2, y: bounds.midY - offset - 1, width: height, height: 2)
                : NSRect(x: bounds.midX + offset - 1, y: bounds.midY - height / 2, width: 2, height: height)
            NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1).fill()
        }

        if shift > 0 && length >= 62 {
            let center = CGPoint(x: bounds.midX + (vertical ? 0 : 24), y: bounds.midY - (vertical ? 24 : 0))
            for i in 0..<9 {
                let angle = 2 * CGFloat.pi * (CGFloat(i) / 9 - spin)
                let dot = CGPoint(x: center.x + 5.6 * cos(angle), y: center.y + 5.6 * sin(angle))
                NSColor.white.withAlphaComponent((1 - CGFloat(i) * 0.095) * shift).setFill()
                NSBezierPath(ovalIn: CGRect(x: dot.x - 1.15, y: dot.y - 1.15, width: 2.3, height: 2.3)).fill()
            }
        }
    }

    @objc private func cancelRecording() { (window as? RecordingBar)?.onCancel() }
    @objc private func finishRecording() { (window as? RecordingBar)?.onFinish() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        dragging = mode != .processing
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragging, let bar = window as? RecordingBar else { return }
        bar.drag(to: bar.convertPoint(toScreen: event.locationInWindow), capsule: self)
    }

    override func mouseUp(with event: NSEvent) {
        dragging = false
        (window as? RecordingBar)?.drop(self)
    }

    override func resetCursorRects() {
        guard mode != .processing else { return }
        let inset: CGFloat = handsFree ? 30 : 0
        let rect = bounds.width > bounds.height ? bounds.insetBy(dx: inset, dy: 0) : bounds.insetBy(dx: 0, dy: inset)
        if !rect.isEmpty { addCursorRect(rect, cursor: .openHand) }
    }
}

final class TranscriptCard: NSView {
    let transcript = NSTextView()
    private let heading: NSTextField

    init(text: String, reason: String) {
        heading = NSTextField(wrappingLabelWithString: reason)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let available = NSRect(x: 0, y: 0, width: 388, height: CGFloat.greatestFiniteMagnitude)
        let height = ceil(heading.cell?.cellSize(forBounds: available).height ?? 17)
        super.init(frame: NSRect(x: 0, y: 0, width: 420, height: height + 154))
        heading.frame = NSRect(x: 16, y: 139, width: 388, height: height)
        addSubview(heading)

        let scroll = NSScrollView(frame: NSRect(x: 18, y: 60, width: 384, height: 68))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        scroll.scrollerStyle = .legacy
        scroll.drawsBackground = false

        transcript.frame = NSRect(origin: .zero, size: scroll.contentSize)
        transcript.autoresizingMask = .width
        transcript.isVerticallyResizable = true
        transcript.isHorizontallyResizable = false
        transcript.textContainer?.widthTracksTextView = true
        transcript.textContainer?.lineFragmentPadding = 0
        transcript.isEditable = false
        transcript.isSelectable = true
        transcript.drawsBackground = false
        transcript.font = .systemFont(ofSize: 14)
        transcript.textColor = .labelColor
        transcript.string = text
        transcript.setAccessibilityLabel("Transcript")
        scroll.documentView = transcript
        addSubview(scroll)

        if let container = transcript.textContainer, let layout = transcript.layoutManager {
            layout.ensureLayout(for: container)
            scroll.hasVerticalScroller = layout.usedRect(for: container).height > scroll.contentSize.height
        }
        transcript.scrollRangeToVisible(NSRange(location: 0, length: 0))

        if scroll.hasVerticalScroller {
            let hint = NSTextField(labelWithString: "Scroll for more")
            hint.textColor = .secondaryLabelColor
            hint.font = .systemFont(ofSize: 12)
            hint.frame = NSRect(x: 18, y: 20, width: 160, height: 17)
            addSubview(hint)
        }
        let copy = NSButton(title: scroll.hasVerticalScroller ? "Copy All" : "Copy",
                            target: self, action: #selector(copyTranscript))
        let close = NSButton(title: "Discard", target: self, action: #selector(closeCard))
        copy.bezelColor = .controlAccentColor
        copy.frame = NSRect(x: 314, y: 12, width: 90, height: 30)
        close.frame = NSRect(x: 222, y: 12, width: 84, height: 30)
        addSubview(copy)
        addSubview(close)
    }

    required init?(coder: NSCoder) { nil }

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
