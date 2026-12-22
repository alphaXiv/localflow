import AppKit

/// Draws the dictation mark over one display and moves it between resting places.
@MainActor
final class DictationIndicator: NSPanel {
    /// A resting place for the bead beside a caret.
    struct Place: Equatable {
        var center: NSPoint
        /// From the centre to the caret the bead grows out of.
        var stem: CGVector
        /// Points per bead unit: the bead shrinks beside small text.
        var unit: CGFloat
    }

    static let size: CGFloat = 24
    private static let noteSize: CGFloat = 11

    var onCancel: () -> Void = {}
    var onFinish: () -> Void = {}
    /// The bead has left the screen.
    var onHidden: () -> Void = {}

    let controls = DictationControls()
    private(set) var sim = MarkSim(reduced: false)
    private let bead = CALayer()
    private var link: CADisplayLink?
    private var lastFrame: TimeInterval = 0
    private var note = ""
    private var pressed = false
    /// When the last of the small beads has arrived.
    private var arrival: TimeInterval = 0

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        level = NSWindow.Level(NSWindow.Level.statusBar.rawValue + 1)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        let stage = NSView()
        stage.wantsLayer = true
        stage.setAccessibilityElement(false)
        stage.layer?.addSublayer(bead)
        contentView = stage

        controls.level = level
        controls.collectionBehavior = collectionBehavior
        controls.cancel.target = self
        controls.cancel.action = #selector(cancelRecording)
        controls.finish.target = self
        controls.finish.action = #selector(finishRecording)
        controls.onHover = { [weak self] hover in self?.sim.hover = hover }
    }

    required init?(coder: NSCoder) { nil }

    /// Where the bead rests for `caret`, or nil when it and `reach` bead units of tray don't fit on the caret's display.
    static func place(after caret: NSRect, atEnd: Bool = true, reach: CGFloat = 0, screens: [NSRect]) -> Place? {
        let side = min(size, max(18, 2 * floor(caret.height * 0.6)))
        let lift = min(2, max(0.5, (caret.height - 16) / 2))
        let unit = side / size
        let center = atEnd
            ? NSPoint(x: caret.maxX.rounded() + 2 + side / 2, y: floor(caret.midY + lift))
            : NSPoint(x: caret.maxX.rounded(), y: ceil(caret.maxY) + 2 + side / 2)
        let room = NSRect(x: center.x - side / 2, y: center.y - side / 2,
                          width: max(side, side / 2 + reach * unit), height: side)
        guard screens.contains(where: { $0.contains(caret) && $0.contains(room) }) else { return nil }
        let stem = atEnd ? CGVector(dx: caret.maxX - center.x, dy: 0) : CGVector(dx: 0, dy: caret.maxY - center.y)
        return Place(center: center, stem: stem, unit: unit)
    }

    var isActive: Bool { sim.phase == .listening || sim.phase == .finalizing }

    func begin(at place: Place, handsFree: Bool,
               reduced: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        sim = MarkSim(reduced: reduced)
        sim.begin(at: V2(place.center.x, place.center.y), stem: V2(place.stem.dx, place.stem.dy), unit: place.unit)
        pressed = false
        home(to: place)
        if handsFree {
            controls.place(at: place)
            controls.orderFrontRegardless()
        }
        run()
        draw()
    }

    /// Shows a check where the words went.
    func land(at place: Place) {
        sim = MarkSim(reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        sim.land(at: V2(place.center.x, place.center.y), stem: V2(place.stem.dx, place.stem.dy), unit: place.unit)
        home(to: place)
        run()
        draw()
    }

    /// Small beads fly from the hourglass to the places that want an answer.
    func scatter(to places: [(center: NSPoint, isSmall: Bool)]) {
        guard sim.phase == .finalizing, !sim.reduced, let stage = contentView?.layer else { return }
        let start = CGPoint(x: sim.rest.x - frame.minX, y: sim.rest.y - frame.minY), now = CACurrentMediaTime()
        for (index, place) in places.enumerated() {
            let end = CGPoint(x: place.center.x - frame.minX, y: place.center.y - frame.minY), size: CGFloat = place.isSmall ? 7 : 10
            let dot = CAGradientLayer()
            dot.type = .radial
            dot.colors = [0xFFE9AE, 0xFBB62C, 0xD98200].map { (hex: UInt32) in
                let color = RGB(hex: hex)
                return CGColor(srgbRed: color.r, green: color.g, blue: color.b, alpha: 1)
            }
            dot.locations = [0, 0.45, 1]
            (dot.startPoint, dot.endPoint) = (CGPoint(x: 0.36, y: 0.72), CGPoint(x: 1.1, y: -0.02))
            dot.frame = CGRect(x: 0, y: 0, width: size, height: size)
            dot.cornerRadius = size / 2
            dot.opacity = 0
            stage.addSublayer(dot)

            let path = CGMutablePath(), lift = 2 * min(60, 14 + 0.16 * hypot(end.x - start.x, end.y - start.y))
            path.move(to: start)
            path.addQuadCurve(to: end, control: CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2 + lift))
            let flight = CAKeyframeAnimation(keyPath: "position"), light = CABasicAnimation(keyPath: "opacity")
            flight.path = path
            (light.fromValue, light.toValue) = (1, 1)
            for animation in [flight, light] {
                animation.beginTime = now + 0.018 * Double(index)
                animation.duration = 0.23
                animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.2, 0.4, 1)
            }
            CATransaction.begin()
            CATransaction.setCompletionBlock { dot.removeFromSuperlayer() }
            dot.add(flight, forKey: nil)
            dot.add(light, forKey: nil)
            CATransaction.commit()
        }
        arrival = now + 0.018 * Double(places.count) + 0.23
    }

    func follow(_ place: Place) {
        guard isActive else { return }
        sim.follow(V2(place.center.x, place.center.y), stem: V2(place.stem.dx, place.stem.dy), unit: place.unit)
        home(to: place)
        if controls.isVisible { controls.place(at: place) }
    }

    func meter(_ level: CGFloat) {
        sim.level = min(1, max(0, level))
    }

    func release() {
        controls.orderOut(nil)
        sim.release(pressed: pressed)
    }

    func complete() {
        controls.orderOut(nil)
        sim.complete()
    }

    func cancel() {
        controls.orderOut(nil)
        sim.cancel()
    }

    func dismiss() {
        controls.orderOut(nil)
        sim.dismiss()
    }

    /// Says `message` in the bead's tray, bringing the bead back to its last place if it has gone.
    func notice(_ message: String) {
        controls.orderOut(nil)
        note = message
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: message, attributes: [
            .font: NSFont.systemFont(ofSize: Self.noteSize, weight: .medium)
        ]))
        sim.notice(width: CTLineGetTypographicBounds(line, nil, nil, nil), within: frame.maxX)
        run()
    }

    /// Shows the stage and steps the simulation every frame until the bead has gone.
    private func run() {
        orderFrontRegardless()
        guard link == nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        lastFrame = CACurrentMediaTime()
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// The stage covers the display the bead rests on.
    private func home(to place: Place) {
        guard let display = NSScreen.screens.first(where: { $0.frame.contains(place.center) }),
              display.frame != frame else { return }
        setFrame(display.frame, display: false)
    }

    @objc private func tick(_ link: CADisplayLink) { step(to: link.targetTimestamp) }

    /// Draws the frame for `now`. The display link calls this; tests call it to run without a display.
    func step(to now: TimeInterval) {
        sim.advance(by: max(0, now - lastFrame))
        lastFrame = now
        draw()
        guard sim.phase == .hidden, now >= arrival else { return }
        link?.invalidate()
        link = nil
        orderOut(nil)
        onHidden()
    }

    private func draw() {
        let pose = sim.pose
        let shader = MarkShader(pose: pose, dark: NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
        let scale = Double(screen?.backingScaleFactor ?? 2)
        let bounds = shader.bounds
        let left = max(0, floor((bounds.min.x - frame.minX) * scale))
        let bottom = max(0, floor((bounds.min.y - frame.minY) * scale))
        let right = min(frame.width * scale, ceil((bounds.max.x - frame.minX) * scale))
        let top = min(frame.height * scale, ceil((bounds.max.y - frame.minY) * scale))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard pose.visible, right > left, top > bottom,
              let image = Self.image(shader, note: note, noteSize: Self.noteSize,
                                     origin: V2(frame.minX + left / scale, frame.minY + bottom / scale),
                                     width: Int(right - left), height: Int(top - bottom), scale: scale) else {
            bead.contents = nil
            return
        }
        bead.contentsScale = scale
        bead.frame = CGRect(x: left / scale, y: bottom / scale, width: (right - left) / scale, height: (top - bottom) / scale)
        bead.contents = image
    }

    /// Shades `width` by `height` pixels whose bottom-left corner is at `origin`, then letters the note onto the tray.
    static func image(_ shader: MarkShader, note: String, noteSize: CGFloat, origin: V2, width: Int, height: Int,
                      scale: Double) -> CGImage? {
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let data = context.data else { return nil }

        nonisolated(unsafe) let pixels = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let bands = min(height, 8)
        DispatchQueue.concurrentPerform(iterations: bands) { band in
            for row in (band * height / bands)..<((band + 1) * height / bands) {
                let y = origin.y + (Double(height - row) - 0.5) / scale
                for column in 0..<width {
                    let color = shader.color(at: V2(origin.x + (Double(column) + 0.5) / scale, y), pixel: 1 / scale)
                    guard color.a > 0 else { continue }
                    let offset = (row * width + column) * 4
                    pixels[offset] = UInt8(min(1, color.b) * 255 + 0.5)
                    pixels[offset + 1] = UInt8(min(1, color.g) * 255 + 0.5)
                    pixels[offset + 2] = UInt8(min(1, color.r) * 255 + 0.5)
                    pixels[offset + 3] = UInt8(min(1, color.a) * 255 + 0.5)
                }
            }
        }

        let pose = shader.pose
        if pose.note > 0.01, !note.isEmpty {
            // The tray uncovers its note as it slides out.
            let unit = pose.unit
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -origin.x, y: -origin.y)
            context.clip(to: CGRect(x: pose.center.x, y: pose.center.y - 11 * unit,
                                    width: max(0, shader.trayReach - 5) * unit, height: 22 * unit))
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: note, attributes: [
                .font: NSFont.systemFont(ofSize: noteSize * unit, weight: .medium),
                .foregroundColor: NSColor(white: 1, alpha: 0.94 * pose.note * pose.opacity)
            ]))
            context.textPosition = CGPoint(x: pose.center.x + MarkSim.noteStart * unit, y: pose.center.y - 3.9 * unit)
            CTLineDraw(line, context)
        }
        return context.makeImage()
    }

    @objc private func cancelRecording() { onCancel() }

    @objc private func finishRecording() {
        pressed = true
        onFinish()
    }
}

/// The hands-free bead's cancel and finish buttons, offered while the pointer is on the bead. The stage ignores the
/// mouse, so they get a small panel of their own.
@MainActor
final class DictationControls: NSPanel {
    let cancel = NSButton()
    let finish = NSButton()
    var onHover: (MarkSim.Hover?) -> Void = { _ in }
    private var place: DictationIndicator.Place?
    private(set) var hover: MarkSim.Hover? {
        didSet {
            guard hover != oldValue else { return }
            arrange()
            onHover(hover)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        // A clear window passes clicks through unless it says otherwise.
        ignoresMouseEvents = false
        hidesOnDeactivate = false
        animationBehavior = .none
        title = "LocalFlow dictation"
        let content = HoverView()
        content.controls = self
        contentView = content
        for (button, label) in [(cancel, "Cancel"), (finish, "Finish")] {
            button.isTransparent = true
            button.title = ""
            button.setAccessibilityLabel(label)
            button.toolTip = label
            content.addSubview(button)
        }
    }

    func place(at place: DictationIndicator.Place) {
        self.place = place
        arrange()
        // The bead can slide out from under a pointer that isn't moving.
        if hover != nil, !frame.contains(NSEvent.mouseLocation) { hover = nil }
    }

    /// Covers only the bead until the pointer arrives, so clicks beside it still reach the text.
    private func arrange() {
        guard let place else { return }
        let unit = place.unit
        let bead = NSRect(x: (place.center.x - 12 * unit).rounded(), y: (place.center.y - 12 * unit).rounded(),
                          width: (24 * unit).rounded(), height: (24 * unit).rounded())
        guard hover != nil else { return setFrame(bead, display: false) }

        // The tray, with a margin that forgives a pointer drifting off its edge.
        let right = (place.center.x + (MarkSim.controlsEnd + 2) * unit).rounded() + 5
        let tray = NSRect(x: bead.minX - 5, y: place.center.y.rounded() - 17, width: right - bead.minX + 5, height: 34)
        let middle = (place.center.x + 35 * unit).rounded()
        setFrame(tray, display: false)
        cancel.frame = NSRect(x: bead.maxX - tray.minX, y: 0, width: middle - bead.maxX, height: tray.height)
        finish.frame = NSRect(x: middle - tray.minX, y: 0, width: tray.maxX - middle, height: tray.height)
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        hover = nil
    }

    private final class HoverView: NSView {
        weak var controls: DictationControls?

        override func updateTrackingAreas() {
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                           owner: self))
        }

        /// The buttons take clicks only once the tray is out.
        override func hitTest(_ point: NSPoint) -> NSView? {
            controls?.hover == nil ? self : super.hitTest(point)
        }

        override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

        override func mouseMoved(with event: NSEvent) {
            guard let controls else { return }
            NSCursor.arrow.set()
            // Opening moves the window, so the pointer is placed on the screen.
            let x = controls.convertPoint(toScreen: event.locationInWindow).x - controls.frame.minX
            controls.hover = controls.hover == nil || x < controls.cancel.frame.minX ? .bead
                : x < controls.finish.frame.minX ? .cancel : .finish
        }

        override func mouseExited(with event: NSEvent) { controls?.hover = nil }
    }
}
