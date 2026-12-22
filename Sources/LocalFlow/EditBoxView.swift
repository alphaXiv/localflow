import AppKit

/// The box's colours, sizes and shapes, all in one place.
@MainActor
enum Look {
    static let width: CGFloat = 720
    static let radius: CGFloat = 22
    /// Text to the left and right edges of the box.
    static let inset: CGFloat = 26
    static let font = NSFont.systemFont(ofSize: 17)
    nonisolated static let line: CGFloat = 28
    /// From the top of a line to its baseline, with the text in the middle.
    nonisolated static let baseline = {
        let font = NSFont.systemFont(ofSize: 17)
        return (line + font.ascender + font.descender) / 2
    }()
    static let string: CGFloat = 20
    static let keys: CGFloat = 54
    static let note: CGFloat = 44
    static let ease = CAMediaTimingFunction(controlPoints: 0.33, 1, 0.68, 1)

    static let ink = color(0x1D1D1F, 0xF5F5F7), quiet = color(0x68686D, 0xA6A6AD), wash = color(0x000000, 0.055, 0xFFFFFF, 0.08)
    static let paper = color(0xFCFCFD, 0x28282B), rim = color(0x000000, 0.22, 0x000000, 0.70), shine = color(0xFFFFFF, 0, 0xFFFFFF, 0.20)
    static let amber = color(0xC67400, 0xF7AB2E), teal = color(0x0C9A74, 0x35CFA1), selection = color(0x0C9A74, 0.15, 0x35CFA1, 0.20)
    static let live = color(0xFFE9BD, 0x6B4A12), liveInk = color(0x33210A, 0xFFEECB)
    static let liveLine = color(0xC67400, 0.60, 0xF7AB2E, 0.75), divider = color(0xA06200, 0.32, 0xFFD68C, 0.30)
    static let waiting = color(0xFBA91A, 0.12, 0xF7AB2E, 0.16)
    static let smallLine = color(0xC67400, 0.70, 0xF7AB2E, 0.80), pointed = color(0xFFFFFF, 0.35, 0xFFFFFF, 0.12)
    static let cap = [color(0xFFFFFF, 0x4C4C51), color(0xF1F1F3, 0x3E3E43)], capInk = color(0x55555A, 0xD2D2D8)
    static let capRim = color(0x000000, 0.26, 0x000000, 0.70), capLip = color(0xCBCBD0, 0x161618)
    static let lit = [color(0x0C8466, 0x0E8465), color(0x086A50, 0x09694F)], litRim = color(0x06523E, 0x04382B), litLip = color(0x054D3A, 0x053F30)
    static let capShine = color(0xFFFFFF, 0, 0xFFFFFF, 0.24), litShine = color(0xFFFFFF, 0.30, 0xFFFFFF, 0.28)
    static let litShadow = color(0x004634, 0.24, 0x000000, 0.36)
    static let litCap = solid(0x00281C, 0.28), litCapShadow = solid(0x001E14, 0.10), litCapShine = solid(0xFFFFFF, 0.24)
    static let tile = [color(0xFFFFFF, 0x5E5E65), color(0xF4F4F6, 0x505056)], tileRim = color(0x000000, 0.20, 0x000000, 0.55)
    static let tileShine = color(0xFFFFFF, 0, 0xFFFFFF, 0.28), tileShadow = color(0x000000, 0.16, 0x000000, 0.34), thread = color(0x000000, 0.17, 0xFFFFFF, 0.20)

    /// The colours of a pearl from its shine to its rim: plain, in doubt, or answered.
    static func pearl(_ kind: Int, isDark: Bool) -> [NSColor] {
        let light: [[UInt32]] = [[0xFFFFFF, 0xEEEEF2, 0xC4C4CC, 0x8E8E98], [0xFFE7A6, 0xFBB12A, 0xE08A00, 0xA96400], [0x8BF0D1, 0x1FC493, 0x0B9B77, 0x057356]]
        let dark: [[UInt32]] = [[0xFFFFFF, 0xD4D4DA, 0x8A8A93, 0x4C4C54], [0xFFEDBB, 0xFFC048, 0xEA9A13, 0x8A5400], [0xA4F7DD, 0x35D6A5, 0x12A27D, 0x044E3B]]
        return (isDark ? dark : light)[kind].map { solid($0) }
    }

    private static func solid(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    private static func color(_ light: UInt32, _ dark: UInt32) -> NSColor { color(light, 1, dark, 1) }

    private static func color(_ light: UInt32, _ lightAlpha: CGFloat, _ dark: UInt32, _ darkAlpha: CGFloat) -> NSColor {
        let light = solid(light, lightAlpha), dark = solid(dark, darkAlpha)
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light }
    }

    static func fill(_ rect: NSRect, radius: CGFloat, _ colors: NSColor...) { fill(rect, radius: radius, colors) }

    /// One colour, or two from top to bottom. Everything in the box is drawn in flipped views.
    static func fill(_ rect: NSRect, radius: CGFloat, _ colors: [NSColor]) {
        let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        if colors.count > 1 { return NSGradient(colors: colors)?.draw(in: shape, angle: 90) ?? () }
        colors[0].setFill()
        shape.fill()
    }

    /// An outline that stays inside `rect`.
    static func stroke(_ rect: NSRect, radius: CGFloat, _ color: NSColor, _ width: CGFloat) {
        let shape = NSBezierPath(roundedRect: rect.insetBy(dx: width / 2, dy: width / 2), xRadius: radius - width / 2, yRadius: radius - width / 2)
        shape.lineWidth = width
        color.setStroke()
        shape.stroke()
    }

    static func line(from start: NSPoint, to end: CGFloat, _ color: NSColor, _ width: CGFloat, dotted step: CGFloat? = nil) {
        guard end > start.x else { return }
        let line = NSBezierPath()
        line.move(to: start)
        line.line(to: NSPoint(x: end, y: start.y))
        line.lineWidth = width
        line.lineCapStyle = .round
        if let step { line.setLineDash([0, step], count: 2, phase: 0) }
        color.setStroke()
        line.stroke()
    }

    /// The soft shadow of `rect`, in thin rings. How far an NSShadow falls, and which way, depends on what it is drawn into.
    static func shadow(_ rect: NSRect, radius: CGFloat, _ color: NSColor, down: CGFloat, blur: CGFloat) {
        let rect = rect.offsetBy(dx: 0, dy: down), depth = min(blur, rect.width / 2, rect.height / 2)
        func shape(_ spread: CGFloat) -> NSBezierPath {
            NSBezierPath(roundedRect: rect.insetBy(dx: -spread, dy: -spread), xRadius: max(0, radius + spread), yRadius: max(0, radius + spread))
        }

        NSGraphicsContext.saveGraphicsState()
        color.setFill()
        for spread in stride(from: blur, to: -depth, by: -1) {
            let ring = shape(spread), share = (blur - spread + 0.5) / (2 * blur)
            if spread - 1 > -depth { ring.append(shape(spread - 1)) }
            ring.windingRule = .evenOdd
            NSGraphicsContext.current?.cgContext.setAlpha(share * share * (3 - 2 * share))
            ring.fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// What `rect` covers and the same shape `height` lower doesn't: a thin line inside the top edge, or under the bottom one if it is negative.
    private static func edge(_ rect: NSRect, radius: CGFloat, _ color: NSColor, _ height: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        let rest = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
        rest.append(NSBezierPath(roundedRect: rect.offsetBy(dx: 0, dy: height), xRadius: radius, yRadius: radius))
        rest.windingRule = .evenOdd
        rest.addClip()
        fill(rect, radius: radius, color)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// The tile behind a lit word.
    static func raisedTile(_ rect: NSRect, radius: CGFloat) {
        shadow(rect, radius: radius, tileShadow, down: 2, blur: 7)
        fill(rect, radius: radius, tile)
        edge(rect, radius: radius, tileShine, 0.5)
        stroke(rect.insetBy(dx: -0.5, dy: -0.5), radius: radius + 0.5, tileRim, 0.5)
    }

    /// A raised key: its lip, its face and its rim.
    static func key(_ rect: NSRect, radius: CGFloat, lit: Bool = false) {
        let rect = rect.insetBy(dx: 0.5, dy: 0.5)
        fill(rect.offsetBy(dx: 0, dy: lit ? 2 : 1.5), radius: radius, lit ? litLip : capLip)
        fill(rect, radius: radius, lit ? self.lit : cap)
        edge(rect, radius: radius, lit ? litShine : capShine, lit ? 1 : 0.5)
        stroke(rect.insetBy(dx: -0.5, dy: -0.5), radius: radius + 0.5, lit ? litRim : capRim, 0.5)
    }

    /// The name of a key, pressed into the lit one.
    static func sunkCap(_ rect: NSRect, radius: CGFloat) {
        fill(rect, radius: radius, litCap)
        for height in [0.5, 1, 1.5, 2] { edge(rect, radius: radius, litCapShadow, height) }
        edge(rect.offsetBy(dx: 0, dy: 0.5), radius: radius, litCapShine, -0.5)
    }

    static func text(_ words: String, size: CGFloat = 13, _ weight: NSFont.Weight = .regular, _ color: NSColor) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        return NSAttributedString(string: words, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: paragraph
        ])
    }
}

/// How the box looks: the words, the row of keys and what they say. It knows nothing of pasting or saving.
final class EditBoxView: NSView {
    enum Note { case failed(String, String), plain(String) }

    struct State {
        var note: Note?
        /// The left of the key row says one thing at a time.
        var left: [(parts: [BoxButton.Part], action: () -> Void)] = []
        var play: String?
        var cancel = ""
        var main: [BoxButton.Part] = []
        var isLit = false
        /// What a stranger reads before the first word.
        var hello: String?
    }

    private let text: EditTextView
    let scroll = NSScrollView()
    private let fades = EdgeFades(Look.paper, depth: 48, radius: Look.radius - 1)
    private let hello = NSTextField(labelWithString: "")
    private let note = NSTextField(labelWithString: "")
    private let spot = NSImageView()
    private var left: [BoxButton] = []
    let string = BeadString(frame: .zero)
    let play = BoxButton(), copy = BoxButton(), cancel = BoxButton(), main = BoxButton()
    private var hasNote = false

    init(_ text: EditTextView, width: CGFloat) {
        self.text = text
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Look.string + Look.keys))
        text.prepare(width: width)
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(fade), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        hello.font = Look.font
        hello.textColor = Look.quiet
        note.lineBreakMode = .byTruncatingMiddle
        spot.image = Self.greyBead
        main.isMain = true
        for view in [scroll, fades, string, hello, note, spot, play, copy, cancel, main] { addSubview(view) }
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    func show(_ state: State) {
        let key = (main.isLit, main.frame)
        hasNote = state.note != nil
        switch state.note {
        case .failed(let what, let then)?:
            let words = NSMutableAttributedString(attributedString: Look.text(what, size: 13.5, .semibold, Look.ink))
            words.append(Look.text(" " + then, size: 13.5, .regular, Look.quiet))
            note.attributedStringValue = words
        case .plain(let words)?: note.attributedStringValue = Look.text(words, size: 13.5, .regular, Look.quiet)
        case nil: break
        }
        if case .failed? = state.note {
            if spot.isHidden { shake() }
            spot.isHidden = false
        } else {
            spot.isHidden = true
        }
        note.isHidden = !hasNote
        text.top = hasNote ? 8 : 20
        hello.isHidden = state.hello == nil
        hello.stringValue = state.hello ?? ""

        // Buttons are reused, so a click that started on one still ends on it.
        while left.count < state.left.count {
            let button = BoxButton()
            left.append(button)
            addSubview(button)
        }
        for (index, button) in left.enumerated() {
            button.isHidden = index >= state.left.count
            guard !button.isHidden else { continue }
            button.parts = state.left[index].parts
            button.onPress = state.left[index].action
        }
        for (button, word, cap) in [(play, state.play, "⌘R"), (copy, spot.isHidden ? nil : "Copy", "⌘C"), (cancel, state.cancel, "esc")] {
            button.isHidden = word == nil
            if let word { button.parts = [.text(word), .cap(cap)] }
        }
        main.parts = state.main
        if state.isLit, !main.isLit { main.pop() }
        main.isLit = state.isLit
        arrange()
        // Its shadow falls on the box.
        if key != (main.isLit, main.frame) { needsDisplay = true }
    }

    /// How tall the words want to be, in whole lines, once the box is at most `limit` tall.
    func wordsHeight(within limit: CGFloat) -> CGFloat {
        let all = text.top + text.textHeight + 12, room = limit - Look.string - Look.keys - (hasNote ? Look.note : 0)
        return all <= room ? all : text.top + floor((room - text.top - 12) / Look.line) * Look.line
    }

    /// Lays everything out around words `height` tall, and returns the height of the box.
    func arrange(words height: CGFloat? = nil) -> CGFloat {
        if let height { scroll.frame.size.height = height }
        let top = hasNote ? Look.note : 0
        scroll.frame = NSRect(x: 0, y: top, width: bounds.width, height: scroll.frame.height)
        text.frame.size.height = max(text.top + text.textHeight + 12, scroll.frame.height)
        // The box's outline stays clear of them.
        fades.frame = NSRect(x: 1, y: max(1, top), width: bounds.width - 2, height: max(0, scroll.frame.maxY - max(1, top)))
        string.frame = NSRect(x: 0, y: scroll.frame.maxY + (Look.string - BeadString.height) / 2, width: bounds.width, height: BeadString.height)
        hello.sizeToFit()
        hello.frame.origin = NSPoint(x: 65, y: top + text.top + (Look.line - hello.frame.height) / 2)
        spot.frame = NSRect(x: 18, y: 12, width: 32, height: 32)
        copy.frame.size = copy.fittingSize
        copy.frame.origin = NSPoint(x: bounds.width - 18 - copy.frame.width, y: 28 - copy.frame.height / 2)
        note.sizeToFit()
        let start: CGFloat = spot.isHidden ? Look.inset - 2 : 54, end = copy.isHidden ? bounds.width - 20 : copy.frame.minX - 8
        note.frame = NSRect(x: start, y: 28 - note.frame.height / 2, width: min(note.frame.width, end - start), height: note.frame.height)

        let row = scroll.frame.maxY + Look.string + 26
        var right = bounds.width - 12
        for (button, gap) in [(main, 10), (cancel, 6), (play, 6)] as [(BoxButton, CGFloat)] where !button.isHidden {
            let size = button.fittingSize
            button.frame = NSRect(x: right - size.width, y: row - size.height / 2, width: size.width, height: size.height)
            right = button.frame.minX - gap
        }
        var x = Look.inset - 8
        for button in left where !button.isHidden {
            let size = button.fittingSize
            button.frame = NSRect(x: x, y: row - size.height / 2, width: min(size.width, right - x), height: size.height)
            x = button.frame.maxX - 10
        }
        fade()
        return row + 28
    }

    @discardableResult
    private func arrange() -> CGFloat { arrange(words: nil) }

    @objc private func fade() {
        let shown = scroll.contentView.bounds
        fades.strengths = (top: min(1, max(0, shown.minY / 12)), bottom: min(1, max(0, (text.frame.height - shown.maxY) / 12)))
    }

    private func shake() {
        guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        spot.wantsLayer = true
        let shake = CAKeyframeAnimation(keyPath: "transform.translation.x")
        shake.values = [0, 4, -3, 2, -1, 0]
        shake.duration = 0.35
        spot.layer?.add(shake, forKey: nil)
    }

    private static let greyBead: NSImage = {
        var pose = MarkPose()
        (pose.visible, pose.center, pose.scale, pose.amber, pose.grey) = (true, V2(16, 16), 1.2, 1, 1)
        (pose.glyph, pose.glyphScale) = (1, 0.9)
        let image = DictationIndicator.image(MarkShader(pose: pose, dark: false), note: "", noteSize: 0, origin: V2(0, 0),
                                             width: 64, height: 64, scale: 2)
        return image.map { NSImage(cgImage: $0, size: NSSize(width: 32, height: 32)) } ?? NSImage()
    }()

    override func draw(_ dirtyRect: NSRect) {
        Look.fill(bounds, radius: Look.radius, Look.rim)
        let face = bounds.insetBy(dx: 0.5, dy: 0.5)
        Look.fill(face, radius: Look.radius - 0.5, Look.paper)
        Look.stroke(face, radius: Look.radius - 0.5, Look.shine, 0.5)

        guard main.isLit else { return }
        NSBezierPath(roundedRect: face, xRadius: Look.radius - 0.5, yRadius: Look.radius - 0.5).addClip()
        Look.shadow(main.frame.insetBy(dx: 0.5, dy: 2.5), radius: 10, Look.litShadow, down: 6, blur: 14)
    }
}

/// A few words, a key or both, in the row under the text.
final class BoxButton: NSButton {
    enum Part: Equatable { case text(String), strong(String), cap(String), chip(String), lock }

    var parts: [Part] = [] {
        didSet {
            guard parts != oldValue else { return }
            let words = parts.compactMap { part in
                switch part {
                case .text(let words), .strong(let words), .chip(let words): words
                case .cap, .lock: nil
                }
            }
            setAccessibilityLabel((words.isEmpty ? caps : words).joined(separator: " "))
            needsDisplay = true
        }
    }
    var onPress: () -> Void = {}
    /// The key at the right is always the next one to press. It is lit once nothing is left to look at.
    var isMain = false
    var isLit = false { didSet { needsDisplay = true } }
    private var isPointed = false { didSet { needsDisplay = true } }

    init() {
        super.init(frame: .zero)
        isBordered = false
        title = ""
        target = self
        action = #selector(press)
        refusesFirstResponder = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func mouseEntered(with event: NSEvent) { isPointed = true }
    override func mouseExited(with event: NSEvent) { isPointed = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    @objc private func press() { onPress() }

    private var caps: [String] {
        parts.compactMap { if case .cap(let name) = $0 { name } else { nil } }
    }

    private func words(_ part: Part) -> NSAttributedString {
        let ink = isMain ? (isLit ? NSColor.white : Look.ink) : isPointed ? Look.ink : Look.quiet
        return switch part {
        case .text(let words): Look.text(words, size: isMain ? 13.5 : 13, isMain ? .semibold : .regular, ink)
        case .strong(let words): Look.text(words, .semibold, Look.ink)
        case .cap(let name): Look.text(name, size: 11.5, .medium, isMain && isLit ? .white : Look.capInk)
        case .chip(let words): Look.text(words, .semibold, .white)
        case .lock: NSAttributedString()
        }
    }

    private func width(_ part: Part) -> CGFloat {
        let words = ceil(words(part).size().width)
        return switch part {
        case .text: words
        case .strong: min(words, 170)
        case .cap: max(22, words + 12)
        case .chip: min(words + 20, 170)
        case .lock: 11
        }
    }

    override var fittingSize: NSSize {
        let words = parts.reduce(0) { $0 + width($1) } + 6 * CGFloat(max(0, parts.count - 1))
        return isMain ? NSSize(width: min(320, max(200, words + 14 + 8 + 4)), height: 38) : NSSize(width: words + 16, height: 30)
    }

    override func draw(_ dirtyRect: NSRect) {
        // The key's lip hangs below it, so its button is a little taller.
        let face = isMain ? NSRect(x: 0, y: 2, width: bounds.width, height: 34) : bounds
        let sunk: CGFloat = isHighlighted ? 1.5 : 0
        if isMain {
            Look.key(face.offsetBy(dx: 0, dy: sunk), radius: 10, lit: isLit)
        } else if isPointed {
            Look.fill(bounds, radius: 8, Look.wash)
        }

        var x = isMain ? 14 : CGFloat(8)
        for part in parts {
            var width = width(part)
            if case .cap = part, isMain { x = face.maxX - 8 - width } else { width = min(width, face.maxX - 8 - x) }
            var box = NSRect(x: x, y: face.midY - 10.5 + sunk, width: width, height: 21)
            switch part {
            case .cap where isMain && isLit: Look.sunkCap(box, radius: 5)
            case .cap where isMain: Look.fill(box, radius: 5, Look.wash)
            case .cap: Look.key(box, radius: 5)
            case .chip: Look.fill(box, radius: 10.5, Look.lit)
            case .lock: drawLock(in: box)
            case .text, .strong: break
            }

            let words = words(part), size = words.size()
            if case .chip = part { box = box.insetBy(dx: 10, dy: 0) }
            let inset: CGFloat = if case .cap = part { (width - size.width) / 2 } else { 0 }
            words.draw(with: NSRect(x: box.minX + inset, y: box.midY - size.height / 2, width: box.width - inset, height: size.height),
                       options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            x += width + 6
        }
    }

    private func drawLock(in box: NSRect) {
        let symbol = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11.5, weight: .regular).applying(.init(paletteColors: [isPointed ? Look.ink : Look.quiet])))
        guard let symbol else { return }
        symbol.draw(in: NSRect(x: box.midX - symbol.size.width / 2, y: box.midY - symbol.size.height / 2, width: symbol.size.width, height: symbol.size.height),
                    from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// A small bounce when the last doubt is gone.
    func pop() {
        guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        wantsLayer = true
        guard let layer else { return }
        func scaled(_ scale: CGFloat) -> CATransform3D {
            let shift = CATransform3DMakeTranslation(bounds.midX * (1 - scale), bounds.midY * (1 - scale), 0)
            return CATransform3DScale(shift, scale, scale, 1)
        }
        let pop = CAKeyframeAnimation(keyPath: "transform")
        pop.values = [scaled(0.97), scaled(1.035), scaled(1)]
        pop.keyTimes = [0, 0.45, 1]
        pop.duration = 0.34
        layer.add(pop, forKey: nil)
    }
}
