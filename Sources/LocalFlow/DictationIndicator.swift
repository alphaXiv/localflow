import AppKit

@MainActor
final class DictationIndicator: NSPanel {
    static let size: CGFloat = 24
    let mark = DictationMark()

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.size, height: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        mark.setAccessibilityElement(false)
        contentView = mark
    }

    required init?(coder: NSCoder) { nil }

    static func frame(after caret: NSRect, atEnd: Bool = true, screens: [NSRect]) -> NSRect? {
        let side = min(size, max(18, 2 * floor(caret.height * 0.6)))
        let lift = min(2, max(0.5, (caret.height - 16) / 2))
        let x = caret.maxX.rounded() + (atEnd ? 2 : -side / 2)
        let y = atEnd ? floor(caret.midY + lift) - side / 2 : ceil(caret.maxY) + 2
        let rect = NSRect(x: x, y: y, width: side, height: side)
        guard screens.contains(where: { $0.contains(caret) && $0.contains(rect) }) else { return nil }
        return rect
    }
}

final class DictationMark: NSView {
    private static let morphDuration: TimeInterval = 0.36
    var acceptedAt: TimeInterval?
    private var pulse: CGFloat = 0
    private var elapsed: TimeInterval = 0

    func update(at time: TimeInterval, reduced: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        let age = acceptedAt.map { reduced ? Self.morphDuration : max(0, time - $0) } ?? 0
        let still = reduced || age >= Self.morphDuration
        let strength = still ? 0.5 : 0.5 + 0.5 * cos(time * .pi * 2 / 1.32)
        guard age != elapsed || strength != pulse else { return }
        elapsed = age
        pulse = strength
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }

        func ease(_ value: CGFloat) -> CGFloat {
            let t = min(1, max(0, value))
            return t * t * (3 - 2 * t)
        }

        let glass = ease(elapsed / Self.morphDuration)
        let mic = 1 - glass
        let flowTime = 1.52
        let flipTime = 0.82
        let settleTime = 0.24
        let cycle = max(0, elapsed - Self.morphDuration).truncatingRemainder(dividingBy: flowTime + flipTime + settleTime)
        let drain = ease(cycle / flowTime)
        let turn = cycle - flowTime
        let windUp = ease(1 + turn / 0.23)
        let flip = ease(turn / flipTime)
        let settle = ease((turn - flipTime) / settleTime)
        let angle = .pi * (-flip + 0.037 * (windUp - flip) - 0.023 * (flip - settle))

        context.translateBy(x: bounds.midX, y: bounds.midY)
        let squeeze = sin(.pi * glass)
        let lift = sin(.pi * flip)
        let scale = bounds.width / DictationIndicator.size * (1 - 0.07 * squeeze - 0.055 * lift)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: 0, y: 0.45 * lift)
        context.rotate(by: angle)

        let radius = (9 + pulse) * mic
        if mic > 0 {
            let halo = radius + 0.7 + 1.1 * pulse
            context.setFillColor(red: 1, green: 0.14, blue: 0.2, alpha: mic * mic * (0.08 + pulse * 0.14))
            context.fillEllipse(in: CGRect(x: -halo, y: -halo, width: 2 * halo, height: 2 * halo))
        }

        // Pinch the recording dot into a single silhouette with rounded end caps.
        let body = CGMutablePath()
        let neck = radius * mic + 1.48 * glass
        let rim = 5.95 * (1 - mic * mic)
        let lip = rim + 1.4 * glass
        let edge = radius + 8.9 * glass
        let height = 6.95
        let shoulder = radius + height * glass
        let arc = radius * 0.552285
        body.move(to: CGPoint(x: neck, y: 0))
        for sign: CGFloat in [1, -1] {
            let side = CGAffineTransform(scaleX: sign, y: sign)
            body.addCurve(to: CGPoint(x: rim, y: shoulder),
                          control1: CGPoint(x: neck, y: arc + 1.65 * glass),
                          control2: CGPoint(x: arc + 5.6 * glass, y: radius + 2.65 * glass), transform: side)
            body.addCurve(to: CGPoint(x: rim, y: edge), control1: CGPoint(x: lip, y: shoulder),
                          control2: CGPoint(x: lip, y: edge), transform: side)
            body.addLine(to: CGPoint(x: -rim, y: edge), transform: side)
            body.addCurve(to: CGPoint(x: -rim, y: shoulder), control1: CGPoint(x: -lip, y: edge),
                          control2: CGPoint(x: -lip, y: shoulder), transform: side)
            body.addCurve(to: CGPoint(x: -neck, y: 0),
                          control1: CGPoint(x: -arc - 5.6 * glass, y: radius + 2.65 * glass),
                          control2: CGPoint(x: -neck, y: arc + 1.65 * glass), transform: side)
        }
        body.closeSubpath()

        let red = 1 - ease((glass - 0.36) / 0.48)
        let ink = NSColor(srgbRed: 0.07 + 0.89 * red, green: 0.07 + 0.075 * red,
                          blue: 0.07 + 0.135 * red, alpha: 1).cgColor
        context.setLineJoin(.round)
        context.setLineCap(.round)
        context.addPath(body)
        context.setStrokeColor(gray: 1, alpha: 0.18 + 0.8 * glass)
        context.setLineWidth(0.6 + glass * 1.2)
        context.strokePath()
        context.addPath(body)
        context.setFillColor(ink)
        context.fillPath()

        let cradle = 1 - ease(glass / 0.68)
        if cradle > 0 {
            context.saveGState()
            context.translateBy(x: 0, y: -3.35 * (1 - cradle))
            context.scaleBy(x: cradle, y: cradle)
            context.setStrokeColor(gray: 1, alpha: 1)
            context.setLineWidth(1.3)
            context.move(to: CGPoint(x: -4.1, y: 1.35))
            context.addLine(to: CGPoint(x: -4.1, y: 0.75))
            context.addCurve(to: CGPoint(x: 4.1, y: 0.75), control1: CGPoint(x: -4.1, y: -4.72),
                             control2: CGPoint(x: 4.1, y: -4.72))
            context.addLine(to: CGPoint(x: 4.1, y: 1.35))
            context.move(to: CGPoint(x: 0, y: -3.35))
            context.addLine(to: CGPoint(x: 0, y: -5.4))
            context.strokePath()
            context.restoreGState()
        }

        // The microphone capsule and foot open into the two chambers.
        let fill = 0.8
        let area = fill * fill
        for upper in [true, false] {
            context.saveGState()
            if !upper { context.scaleBy(x: 1, y: -1) }
            let base = (upper ? -1.55 : 4.75) * mic
            let width = (upper ? 2.18 : 2.75) * mic + 4.32 * glass - 0.85 * squeeze
            let rise = (upper ? 0.63 : 5.4) * mic + height * glass
            let end = (upper ? 4.05 : 5.4) * mic + height * glass
            let crown = (upper ? 2.91 : 0.87) * mic
            let bend = (upper ? 1.23 : 2.24) * mic + 0.6 * glass
            let slope = (upper ? -0.48 : 5.0) * mic + 3.0 * glass
            let throat = base + 1.6 * glass
            context.move(to: CGPoint(x: -width, y: end))
            context.addLine(to: CGPoint(x: -width, y: rise))
            context.addCurve(to: CGPoint(x: 0, y: base), control1: CGPoint(x: -width, y: slope),
                             control2: CGPoint(x: -bend, y: throat))
            context.addCurve(to: CGPoint(x: width, y: rise), control1: CGPoint(x: bend, y: throat),
                             control2: CGPoint(x: width, y: slope))
            context.addLine(to: CGPoint(x: width, y: end))
            context.addCurve(to: CGPoint(x: -width, y: end), control1: CGPoint(x: width, y: end + crown),
                             control2: CGPoint(x: -width, y: end + crown))
            context.clip()

            context.setFillColor(gray: 1, alpha: 1)
            if upper {
                let level = base + fill * height * sqrt(1 - drain) * ease((glass - 0.35) / 0.65)
                context.fill(CGRect(x: -5, y: level, width: 10, height: 9 - level))
            } else {
                // Turn around the midpoint of the two fill levels so the loop joins without a jump.
                let pivot = height * (fill + sqrt(1 - area)) / 2
                let surface = height * sqrt(1 - area * drain)
                let pile = 1.12 * sin(.pi * drain)
                context.translateBy(x: 0, y: pivot)
                context.rotate(by: angle)
                context.translateBy(x: 0, y: -pivot)
                context.move(to: CGPoint(x: -8, y: surface))
                context.addLine(to: CGPoint(x: -1, y: surface - pile))
                context.addQuadCurve(to: CGPoint(x: 1, y: surface - pile),
                                     control: CGPoint(x: 0, y: surface - 1.3 * pile))
                context.addLine(to: CGPoint(x: 8, y: surface))
                context.addLine(to: CGPoint(x: 8, y: -8))
                context.addLine(to: CGPoint(x: -8, y: -8))
                context.fillPath()

                if drain > 0 && drain < 1 {
                    let stream = ease(drain * 12) * ease((1 - drain) * 8)
                    let drop = (cycle * 4).truncatingRemainder(dividingBy: 1)
                    let distance = surface - pile
                    context.setLineWidth(0.62 * stream)
                    context.setStrokeColor(ink)
                    context.move(to: .zero)
                    context.addLine(to: CGPoint(x: 0, y: distance))
                    context.strokePath()
                    context.setFillColor(ink)
                    let r = 0.63 * stream
                    context.fillEllipse(in: CGRect(x: -r, y: drop * drop * distance - r, width: 2 * r, height: 2.6 * r))
                }
            }
            context.restoreGState()
        }
    }
}
