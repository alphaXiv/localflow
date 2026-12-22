import Foundation
import simd

// The dictation mark is a bead: `MarkSim` turns dictation events into a pose and `MarkShader` paints a pose.
// Positions are points with y up. Shape lengths are bead units from the bead's centre; `unit` points make one.

typealias V2 = SIMD2<Double>

private func clamp01(_ x: Double) -> Double { min(1, max(0, x)) }
private func mix(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
private func smoothstep(_ a: Double, _ b: Double, _ x: Double) -> Double {
    let t = clamp01((x - a) / (b - a))
    return t * t * (3 - 2 * t)
}
private func easeOut(_ t: Double, _ power: Double) -> Double { 1 - pow(1 - clamp01(t), power) }
private func rotate(_ v: V2, _ angle: Double) -> V2 {
    let c = cos(angle), s = sin(angle)
    return V2(v.x * c - v.y * s, v.x * s + v.y * c)
}

/// Polynomial smooth minimum: blends two distances over a band of width `k`.
private func smin(_ a: Double, _ b: Double, _ k: Double) -> Double {
    let h = max(k - abs(a - b), 0) / k
    return min(a, b) - h * h * k * 0.25
}

private func sdRoundBox(_ p: V2, half: V2, radius: Double) -> Double {
    let q = V2(abs(p.x) - half.x + radius, abs(p.y) - half.y + radius)
    return simd_length(simd_max(q, V2(0, 0))) + min(max(q.x, q.y), 0) - radius
}

private func sdSegment(_ p: V2, _ a: V2, _ b: V2) -> Double {
    let pa = p - a, ba = b - a
    let h = clamp01(simd_dot(pa, ba) / simd_dot(ba, ba))
    return simd_length(pa - ba * h)
}

/// A damped spring described the way SwiftUI does: `response` is the undamped period in seconds.
private struct Spring {
    var value: Double
    var velocity = 0.0
    var target: Double
    var response: Double
    var damping: Double

    init(_ value: Double, response: Double, damping: Double) {
        self.value = value
        target = value
        self.response = response
        self.damping = damping
    }

    mutating func step(_ dt: Double) {
        let w = 2 * Double.pi / response
        velocity += (-w * w * (value - target) - 2 * damping * w * velocity) * dt
        value += velocity * dt
    }

    mutating func settle() {
        value = target
        velocity = 0
    }
}

/// A value that moves to its target at a constant rate, after an optional delay.
private struct Ramp {
    var value = 0.0
    var target = 0.0
    var delay = 0.0
    let up: Double
    let down: Double

    mutating func set(_ target: Double, after delay: Double = 0) {
        self.target = target
        self.delay = delay
    }

    mutating func step(_ dt: Double) {
        if delay > 0 {
            delay -= dt
            return
        }
        if value < target { value = min(target, value + dt / up) }
        if value > target { value = max(target, value - dt / down) }
    }
}

struct RGB {
    var r, g, b: Double

    init(_ r: Double, _ g: Double, _ b: Double) {
        self.r = r
        self.g = g
        self.b = b
    }

    init(hex: UInt32) {
        self.init(Double((hex >> 16) & 0xFF) / 255, Double((hex >> 8) & 0xFF) / 255, Double(hex & 0xFF) / 255)
    }

    static let white = RGB(1, 1, 1)
    static let black = RGB(0, 0, 0)

    func mixed(_ other: RGB, _ t: Double) -> RGB {
        RGB(mix(r, other.r, t), mix(g, other.g, t), mix(b, other.b, t))
    }

    private static func toLinear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    private static func toGamma(_ c: Double) -> Double {
        let v = clamp01(c)
        return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
    }

    private var oklab: SIMD3<Double> {
        let lr = RGB.toLinear(r), lg = RGB.toLinear(g), lb = RGB.toLinear(b)
        let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
        return SIMD3(0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
                     1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
                     0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    private init(oklab c: SIMD3<Double>) {
        let l = pow(c.x + 0.3963377774 * c.y + 0.2158037573 * c.z, 3)
        let m = pow(c.x - 0.1055613458 * c.y - 0.0638541728 * c.z, 3)
        let s = pow(c.x - 0.0894841775 * c.y - 1.2914855480 * c.z, 3)
        self.init(RGB.toGamma(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
                  RGB.toGamma(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
                  RGB.toGamma(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s))
    }

    /// Perceptual blend, so a hue change doesn't pass through mud.
    func blended(_ other: RGB, _ t: Double) -> RGB {
        if t <= 0 { return self }
        if t >= 1 { return other }
        let a = oklab, b = other.oklab
        return RGB(oklab: a + (b - a) * t)
    }
}

/// Premultiplied colour, composited front over back.
struct RGBA {
    var r = 0.0, g = 0.0, b = 0.0, a = 0.0

    fileprivate mutating func paint(_ color: RGB, _ alpha: Double) {
        guard alpha > 0 else { return }
        let k = 1 - alpha
        r = color.r * alpha + r * k
        g = color.g * alpha + g * k
        b = color.b * alpha + b * k
        a = alpha + a * k
    }
}

struct MarkTone {
    var top, base, bottom, rim: RGB

    fileprivate func blended(_ other: MarkTone, _ t: Double) -> MarkTone {
        MarkTone(top: top.blended(other.top, t), base: base.blended(other.base, t),
                 bottom: bottom.blended(other.bottom, t), rim: rim.blended(other.rim, t))
    }

    fileprivate func mixed(_ color: RGB, _ t: Double) -> MarkTone {
        MarkTone(top: top.mixed(color, t), base: base.mixed(color, t), bottom: bottom.mixed(color, t),
                 rim: rim.mixed(color, t * 0.7))
    }

    static let red = MarkTone(top: RGB(hex: 0xFF6A5E), base: RGB(hex: 0xF5303E), bottom: RGB(hex: 0xD8172F), rim: RGB(hex: 0xA30C24))
    static let amber = MarkTone(top: RGB(hex: 0xFFCB47), base: RGB(hex: 0xFBA91A), bottom: RGB(hex: 0xF08C00), rim: RGB(hex: 0xB56A00))
    static let teal = MarkTone(top: RGB(hex: 0x4FE0B5), base: RGB(hex: 0x17BE8E), bottom: RGB(hex: 0x0B9B77), rim: RGB(hex: 0x057356))
    static let grey = MarkTone(top: RGB(hex: 0xC2C2CA), base: RGB(hex: 0x9C9CA4), bottom: RGB(hex: 0x82828A), rim: RGB(hex: 0x5C5C63))
}

struct MarkPose {
    struct Ring {
        var radius, alpha, width: Double
        var teal: Bool
    }

    var visible = false
    var unit = 1.0
    var center = V2(0, 0)
    var scale = 0.0
    var opacity = 1.0
    var stretchDir = V2(1, 0)
    var stretch = 0.0
    var rotation = 0.0
    var open = 0.0
    var splat = 0.0
    var amber = 0.0
    var teal = 0.0
    var grey = 0.0
    var flash = 0.0
    var haloReach = 0.0
    var haloAlpha = 0.0
    var glyph = 0.0
    var glyphScale = 1.0
    var voice = 0.0
    var bars = SIMD8<Double>(repeating: 0)
    var sandLean = 0.0
    var sandA = 0.0
    var sandB = 0.0
    var flow = 0.0
    var check = 0.0
    var checkAngle = 0.0
    var tray = 0.0
    /// Where the tray ends, and whether it carries the hands-free controls or a note.
    var trayEnd = MarkSim.controlsEnd
    var controls = true
    var note = 0.0
    var hoverCancel = 0.0
    var hoverFinish = 0.0
    var press = 0.0
    var ring: Ring?
}

struct MarkSim {
    enum Phase { case hidden, listening, finalizing, done, notice, cancelled, dismissed }
    /// Where the pointer rests on a hands-free bead.
    enum Hover { case bead, cancel, finish }

    static let radius = 9.0
    static let cancelCenter = V2(25, 0)
    static let finishCenter = V2(45, 0)
    static let controlsEnd = 56.0
    /// Where a note's text starts, from the bead's centre.
    static let noteStart = 15.0

    private static let step = 1.0 / 600
    private static let sandTotal = 0.60
    private static let drain = 1.1
    private static let hold = 0.60
    private static let noteHold = 1.6
    private static let barWeights = [0.36, 0.72, 1.0, 0.60, 0.32]
    private static let barDelays = [0.06, 0.03, 0, 0.03, 0.06]

    /// Reduce Motion: every change of place or shape is immediate, and only colour and opacity ease.
    let reduced: Bool
    private(set) var phase = Phase.hidden
    var level = 0.0
    /// A pointer anywhere on the bead slides out its tray of cancel and finish.
    var hover: Hover?

    private var time = 0.0
    private var pending = 0.0
    private var phaseStart = 0.0
    private var unit = 1.0
    /// From the bead's resting centre to the caret it grows out of and returns to.
    private var stem = V2(-14, 0)

    private var x = Spring(0, response: 0.22, damping: 0.80)
    private var y = Spring(0, response: 0.22, damping: 0.80)
    private var pop = Spring(0, response: 0.32, damping: 0.58)
    private var glyph = Spring(0, response: 0.28, damping: 0.62)
    private var voice = Spring(0, response: 0.15, damping: 0.5)
    private var squash = Spring(0, response: 0.19, damping: 0.42)
    private var open = Spring(0, response: 0.30, damping: 0.60)
    private var turn = Spring(0, response: 0.40, damping: 0.62)
    private var lean = Spring(0, response: 0.19, damping: 0.46)
    private var tray = Spring(0, response: 0.36, damping: 0.72)
    private var swing = Spring(0, response: 0.26, damping: 0.42)
    private var press = Spring(0, response: 0.16, damping: 0.5)

    private var mic = Ramp(up: 0.10, down: 0.09)
    private var amber = Ramp(up: 0.17, down: 0.12)
    private var teal = Ramp(up: 0.06, down: 0.12)
    private var grey = Ramp(up: 0.06, down: 0.12)
    private var check = Ramp(up: 0.17, down: 0.10)
    private var halo = Ramp(up: 0.16, down: 0.11)
    private var exit = Ramp(up: 0.20, down: 0.20)
    private var flow = Ramp(up: 0.07, down: 0.09)
    private var speaking = Ramp(up: 0.12, down: 0.22)
    private var note = Ramp(up: 0.12, down: 0.08)
    private var hoverCancel = Ramp(up: 0.07, down: 0.12)
    private var hoverFinish = Ramp(up: 0.07, down: 0.12)

    private var history = [Double](repeating: 0, count: 64)
    private var cursor = 0
    private var bars = [Double](repeating: 0, count: 5)
    private var envFast = 0.0
    private var envSlow = 0.0
    private var lastVoice = -10.0
    private var sandA = 0.0
    private var sandB = 0.0
    private var emptySince: Double?
    private var glyphAt = Double.infinity
    private var openAt = Double.infinity
    private var trayAt = Double.infinity
    private var closeAt = Double.infinity
    private var noteEnd = 0.0
    private var sweep: (at: Double, to: Double)?
    private var impactAt: Double?
    private var ring: (start: Double, teal: Bool)?

    init(reduced: Bool) {
        self.reduced = reduced
    }

    /// Where the bead rests.
    var rest: V2 { V2(x.target, y.target) }

    /// Dictation starts: the bead grows out of the caret.
    mutating func begin(at point: V2, stem: V2, unit: Double) {
        self = MarkSim(reduced: reduced)
        place(at: point, stem: stem, unit: unit)
        phase = .listening
        mic.value = 1
        mic.target = 1
        halo.set(1, after: 0.10)
        if !reduced { ring = (0.03, false) }
    }

    /// The words are in another app: a check appears at the caret there.
    mutating func land(at point: V2, stem: V2, unit: Double) {
        self = MarkSim(reduced: reduced)
        place(at: point, stem: stem, unit: unit)
        phase = .done
        (amber.value, amber.target) = (1, 1)
    }

    /// Starts already visible and moving, so the first frame answers the key press.
    private mutating func place(at point: V2, stem: V2, unit: Double) {
        (x.value, x.target, y.value, y.target) = (point.x, point.x, point.y, point.y)
        self.stem = stem
        self.unit = unit
        pop.value = 0.34
        pop.velocity = 7.5
        pop.target = 1
        glyph.value = 0.2
        glyphAt = 0.045
    }

    /// The caret moved, so the bead's resting place did.
    mutating func follow(_ point: V2, stem: V2, unit: Double) {
        self.stem = stem
        self.unit = unit
        let jump = point - rest
        let trip = simd_length(jump)
        guard trip > 0, phase != .cancelled else { return }
        x.response = 0.22 + 0.10 * smoothstep(80, 300, trip)
        y.response = x.response
        // The text lies to the left, so a trip that way must not overshoot onto it.
        x.damping = jump.x < 0 ? 0.92 : 0.80
        y.damping = x.damping

        y.target = point.y
        if jump.y < -6, jump.x < 0 {
            // A wrap is a carriage return: drop to the new line, which is empty past the text, then sweep back along it.
            y.response = 0.14
            y.velocity += jump.y * 20
            sweep = (time + 0.03, point.x)
            return
        }

        // A head start, capped so a long trip still reads as one.
        let kick = 20 * min(1, 90 / trip)
        x.velocity += jump.x * kick
        y.velocity += jump.y * kick
        x.target = point.x
        sweep = nil
    }

    /// Dictation ends: the recording light goes out and the bead pulls apart into an hourglass.
    mutating func release(pressed: Bool) {
        guard phase == .listening else { return }
        phase = .finalizing
        phaseStart = time
        if pressed { press.velocity -= 9 }
        squash.velocity -= 3.0
        openAt = time + (tray.value > 0.3 ? 0.13 : 0.035)
        trayAt = .infinity
        tray.target = 0
        tray.response = 0.24
        tray.damping = 0.9
        mic.set(0, after: max(0, openAt - time - 0.05))
        halo.set(0)
        amber.set(1, after: openAt - time)
        sandA = Self.sandTotal
        sandB = 0
        emptySince = nil
    }

    /// The final text has landed: the hourglass snaps shut into a check.
    mutating func complete() { shut(.done) }

    /// Something needs saying: the bead turns grey and its tray carries a note `width` bead units long.
    /// The bead backs up as far as it must for the note to end before `right`.
    mutating func notice(width: Double, within right: Double) {
        let end = Self.noteStart + width + 10
        let point = V2(min(rest.x, right - (end + 6) * unit), rest.y)
        if phase == .notice {
            noteEnd = end
            x.target = point.x
            if closeAt < .infinity { closeAt = time + Self.noteHold }
            return
        }
        if phase == .listening || phase == .finalizing {
            noteEnd = end
            (x.target, sweep) = (point.x, nil)
            shut(.notice)
            return
        }

        // Nothing is left on screen, so the bead comes back to say it.
        let (stem, unit) = (stem, unit)
        self = MarkSim(reduced: reduced)
        place(at: point, stem: stem, unit: unit)
        noteEnd = end
        phase = .notice
        mic.value = 1
        mic.target = 1
        grey.value = 1
        grey.target = 1
        impactAt = 0
        openNote()
    }

    private mutating func openNote() {
        trayAt = time + 0.16
        note.set(1, after: 0.30)
        closeAt = time + 0.16 + Self.noteHold
    }

    private mutating func shut(_ outcome: Phase) {
        guard phase == .listening || phase == .finalizing else { return }
        phase = outcome
        phaseStart = time
        (openAt, trayAt) = (.infinity, .infinity)
        open.target = 0
        open.response = 0.21
        open.damping = 0.50
        tray.target = 0
        mic.set(0)
        halo.set(0)
        flow.set(0)
        amber.set(1)
        impactAt = nil
    }

    /// Esc: nothing was delivered, so the bead drops away instead of returning to the caret.
    mutating func cancel() {
        guard phase == .listening || phase == .finalizing else { return }
        phase = .cancelled
        phaseStart = time
        (x.target, y.target, x.velocity, y.velocity, sweep) = (x.value, y.value, 0, 0, nil)
        squash.velocity += 1.6
        tray.target = 0
        tray.response = 0.18
        tray.damping = 1
        halo.set(0)
    }

    /// Leaves without a verdict, back into the caret.
    mutating func dismiss() {
        guard phase != .hidden, phase != .cancelled else { return }
        phase = .dismissed
        (trayAt, closeAt, openAt) = (.infinity, .infinity, .infinity)
        tray.target = 0
        halo.set(0)
        note.set(0)
        exit.set(1)
    }

    mutating func advance(by elapsed: Double) {
        pending += min(elapsed, 0.1)
        while pending >= Self.step {
            pending -= Self.step
            tick()
        }
    }

    private mutating func tick() {
        let dt = Self.step
        time += dt
        guard phase != .hidden else { return }

        envFast += (level - envFast) * (1 - exp(-dt / (level > envFast ? 0.020 : 0.110)))
        envSlow += (level - envSlow) * (1 - exp(-dt / (level > envSlow ? 0.050 : 0.300)))
        voice.target = phase == .listening ? envFast : 0

        cursor = (cursor + 1) % history.count
        history[cursor] = phase == .listening ? level : 0
        for index in bars.indices {
            let back = Int(Self.barDelays[index] / dt)
            let heard = history[(cursor - back + history.count) % history.count]
            let wobble = 0.84 + 0.16 * sin(time * (31 + 7 * Double(index)) + Double(index) * 1.7)
            let goal = min(1, heard * 1.25 * wobble) * Self.barWeights[index]
            bars[index] += (goal - bars[index]) * (1 - exp(-dt / (goal > bars[index] ? 0.018 : 0.095)))
        }
        // The waveform outlasts a pause between words, so the glyph doesn't flicker back to the mic.
        if phase == .listening, envSlow > 0.09 { lastVoice = time }
        speaking.set(phase == .listening && time - lastVoice < 0.45 ? 1 : 0)

        if time >= glyphAt {
            glyph.target = 1
            glyphAt = .infinity
        }
        if time >= trayAt {
            tray.target = 1
            trayAt = .infinity
        }
        if time >= openAt {
            open.target = 1
            openAt = .infinity
        }
        if let sweep, time >= sweep.at {
            x.target = sweep.to
            self.sweep = nil
        }

        if phase == .done || phase == .notice, impactAt == nil, open.value < 0.16 {
            // The two halves meet, and everything that follows keys off the contact.
            impactAt = time
            if phase == .done {
                squash.velocity += 3.4
                teal.set(1)
                check.set(1, after: 0.025)
                swing.value = -0.5
                exit.set(1, after: Self.hold)
                if !reduced { ring = (time, true) }
            } else {
                squash.velocity += 1.4
                grey.set(1)
                mic.set(1)
                glyph.value = 0.5
                (tray.response, tray.damping) = (0.36, 0.72)
                openNote()
            }
        }
        if time >= closeAt {
            closeAt = .infinity
            (tray.target, tray.response, tray.damping) = (0, 0.24, 0.9)
            note.set(0)
            exit.set(1, after: 0.22)
        }

        if phase == .listening {
            (tray.target, tray.response, tray.damping) = hover == nil ? (0, 0.24, 0.9) : (1, 0.30, 0.72)
        }
        let pointed = phase == .listening && tray.value > 0.9 ? hover : nil
        hoverCancel.set(pointed == .cancel ? 1 : 0)
        hoverFinish.set(pointed == .finish ? 1 : 0)

        x.step(dt); y.step(dt); pop.step(dt); glyph.step(dt); voice.step(dt); squash.step(dt)
        open.step(dt); turn.step(dt); tray.step(dt); swing.step(dt); press.step(dt)
        lean.target = turn.value
        lean.step(dt)
        if reduced {
            x.settle(); y.settle(); pop.settle(); glyph.settle(); squash.settle(); open.settle(); tray.settle()
            swing.settle(); press.settle()
        }
        mic.step(dt); amber.step(dt); teal.step(dt); grey.step(dt); check.step(dt); halo.step(dt); exit.step(dt)
        speaking.step(dt); note.step(dt); hoverCancel.step(dt); hoverFinish.step(dt)

        var flowing = false
        if phase == .finalizing, open.value > 0.9, !reduced {
            let upright = cos(turn.value)
            let settled = abs(turn.value - turn.target) < 0.06 && abs(turn.velocity) < 0.6
            if abs(upright) > 0.8 {
                let amount = Self.sandTotal / Self.drain * dt
                if upright > 0, sandA > 0 {
                    let moved = min(sandA, amount)
                    sandA -= moved
                    sandB += moved
                    flowing = true
                } else if upright < 0, sandB > 0 {
                    let moved = min(sandB, amount)
                    sandB -= moved
                    sandA += moved
                    flowing = true
                }
            }
            if !flowing, settled {
                if let since = emptySince {
                    if time - since >= 0.07 {
                        // Wind up against the turn before whipping through it.
                        turn.target -= .pi
                        turn.velocity += 5.5
                        squash.velocity -= 1.6
                        emptySince = nil
                    }
                } else {
                    emptySince = time
                }
            }
        }
        flow.set(flowing ? 1 : 0)
        flow.step(dt)

        if phase == .done || phase == .notice || phase == .dismissed, exit.value >= 1 { phase = .hidden }
        if phase == .cancelled, time - phaseStart > 0.40 { phase = .hidden }
    }

    var pose: MarkPose {
        var pose = MarkPose()
        guard phase != .hidden else { return pose }
        pose.visible = true
        pose.unit = unit

        let speed = hypot(x.velocity, y.velocity)
        pose.stretch = min(0.34, speed / 2600)
        if speed > 1 { pose.stretchDir = V2(x.velocity, y.velocity) / speed }
        let transit = 1 - 0.22 * smoothstep(1400, 3400, speed)

        // A small swell before it collapses back into the caret.
        let leave = exit.value
        let out = reduced ? 1 : 1 - (2.1 * leave * leave * leave - 1.1 * leave * leave)
        let grow = min(1, pop.value) * min(1, max(0, out))
        pose.scale = max(0, pop.value * (1 + 0.05 * voice.value + squash.value) * transit * out)
        pose.center = V2(x.value, y.value) + stem * (1 - grow)
        pose.rotation = turn.value
        if reduced { pose.opacity = 1 - leave }

        if phase == .notice, let impactAt, !reduced {
            // Shakes its head.
            let since = time - impactAt
            pose.center.x += 4 * unit * sin(2 * .pi * since / 0.13) * exp(-since / 0.14)
        }
        if phase == .cancelled {
            let fall = max(0, time - phaseStart - 0.09)
            if !reduced {
                pose.center.y -= 0.5 * 1700 * fall * fall
                pose.rotation -= 3.2 * fall
            }
            pose.opacity = 1 - smoothstep(0.10, 0.29, fall)
        }

        pose.open = max(0, open.value)
        pose.splat = phase == .done ? 0.55 * max(0, -open.value) : 0
        pose.amber = smoothstep(0, 1, amber.value)
        pose.teal = smoothstep(0, 1, teal.value)
        pose.grey = smoothstep(0, 1, grey.value)
        if phase == .done, let impactAt, !reduced {
            let since = time - impactAt
            pose.flash = 0.8 * clamp01((since + 0.02) / 0.032) * exp(-max(0, since) / 0.085)
        }

        let breath = reduced ? 0.5 : 0.5 + 0.5 * sin(2 * .pi * time / 2.6)
        pose.haloReach = 2.4 + 5.6 * envSlow + 0.7 * breath
        pose.haloAlpha = (0.17 + 0.24 * envSlow) * halo.value

        pose.glyph = mic.value
        pose.glyphScale = 0.9 * max(0.01, glyph.value) * (0.45 + 0.55 * mic.value)
        pose.voice = smoothstep(0, 1, speaking.value)
        for index in bars.indices { pose.bars[index] = 0.9 + Self.barWeights[index] + 3.6 * bars[index] }
        pose.sandLean = lean.value
        let poured = smoothstep(0.72, 1.0, open.value)
        pose.sandA = sandA * poured
        pose.sandB = sandB * poured
        pose.flow = flow.value
        pose.check = easeOut(check.value, 2.6)
        pose.checkAngle = swing.value
        pose.tray = max(0, tray.value)
        if phase == .notice {
            pose.trayEnd = noteEnd
            pose.controls = false
        }
        pose.note = note.value
        pose.hoverCancel = hoverCancel.value
        pose.hoverFinish = hoverFinish.value
        pose.press = press.value

        if let ring, case let age = (time - ring.start) / 0.52, age >= 0, age < 1 {
            pose.ring = MarkPose.Ring(radius: Self.radius * 0.92 + 11 * easeOut(age, 3.5),
                                      alpha: 0.5 * pow(1 - age, 1.6), width: mix(1.5, 0.5, age), teal: ring.teal)
        }
        return pose
    }
}

/// The bead pulled apart by `open`: two halves that flatten into end caps, with the glass drawn out between them.
private struct MarkShape {
    static let capCenter = 8.5
    static let capHalf = V2(6.7, 1.2)
    static let wall = 1.05

    let open: Double
    let center: Double
    let half: V2
    let corner: Double
    let capBlend: Double
    let glassBlend: Double
    let shoulderHeight: Double
    let shoulder: Double
    let neck: Double

    init(open: Double) {
        self.open = open
        center = Self.capCenter * open
        half = V2(mix(MarkSim.radius, Self.capHalf.x, open), mix(MarkSim.radius, Self.capHalf.y, open))
        corner = max(0.2, min(half.x, half.y) - 0.2 * clamp01(open))
        capBlend = 1.6 * smoothstep(0, 0.3, open) * (1 - smoothstep(0.42, 0.56, open))
        glassBlend = 1.0 * smoothstep(0.5, 0.75, open)
        shoulderHeight = center - half.y + 0.2
        shoulder = half.x - corner + sqrt(max(0, 0.4 * corner - 0.04)) - 0.55
        neck = min(shoulder, mix(3.3, 1.5, smoothstep(0.55, 1.0, open)))
    }

    func glass(_ q: V2) -> Double {
        let t = clamp01(abs(q.y) / max(0.01, shoulderHeight))
        let s = mix(t, t * t * (3 - 2 * t), 0.65)
        let slope = t < 1 ? min(3, (shoulder - neck) * mix(1, 6 * t * (1 - t), 0.65) / max(0.01, shoulderHeight)) : 0
        return (abs(q.x) - (neck + (shoulder - neck) * s)) / sqrt(1 + slope * slope)
    }

    func body(_ q: V2) -> Double {
        if open == 0 { return simd_length(q) - MarkSim.radius }
        let upper = sdRoundBox(V2(q.x, q.y - center), half: half, radius: corner)
        let lower = sdRoundBox(V2(q.x, q.y + center), half: half, radius: corner)
        let caps = capBlend > 0.001 ? smin(upper, lower, capBlend) : min(upper, lower)
        guard shoulderHeight > 0.05 else { return caps }
        let between = max(glass(q), abs(q.y) - shoulderHeight)
        return glassBlend > 0.001 ? smin(caps, between, glassBlend) : min(caps, between)
    }

    /// The hollow of the glass, closed by a collar at the waist.
    func pane(_ q: V2) -> Double {
        let ay = abs(q.y)
        return max(glass(q) + Self.wall, max(ay - (shoulderHeight - 0.4), 0.7 - ay))
    }

    static func mic(_ g: V2, voice: Double, bars: SIMD8<Double>) -> Double {
        // The capsule is the middle bar of the waveform; the cradle thins away as the other bars rise.
        let halfWidth = mix(2.3, 0.85, voice)
        let middle = sdRoundBox(g - V2(0, mix(2.3, 0, voice)),
                                half: V2(halfWidth, mix(3.7, bars[2], voice)), radius: halfWidth)
        var d = middle
        let stroke = 0.62 - 1.5 * voice
        if stroke > 0 {
            let c = g - V2(0, 1.5)
            let arc = c.y <= 0 ? abs(simd_length(c) - 4.25)
                               : simd_length(V2(abs(c.x) - 4.25, c.y - min(c.y, 0.9)))
            let stem = sdSegment(g, V2(0, -2.75), V2(0, -5.3))
            let foot = sdSegment(g, V2(-2.2, -5.3), V2(2.2, -5.3))
            d = min(d, min(arc, min(stem, foot)) - stroke)
        }
        let rise = smoothstep(0.25, 1, voice)
        if rise > 0.001 {
            for index in [0, 1, 3, 4] {
                let x = Double(index - 2) * 2.75
                let bar = sdRoundBox(g - V2(x, 0), half: V2(0.85, bars[index]) * rise, radius: 0.85 * rise)
                d = min(d, bar)
            }
        }
        return d
    }

    static func check(_ g: V2, trim: Double, weight: Double = 0.95) -> Double {
        let a = V2(-3.9, 0.2), b = V2(-1.3, -2.6), c = V2(4.1, 3.2)
        let first = simd_length(b - a), second = simd_length(c - b)
        let drawn = (first + second) * trim
        if drawn <= 0 { return 99 }
        if drawn <= first { return sdSegment(g, a, a + (b - a) * (drawn / first)) - weight }
        return min(sdSegment(g, a, b), sdSegment(g, b, b + (c - b) * ((drawn - first) / second))) - weight
    }

    /// Points spread evenly through the upper chamber, for levelling sand by area.
    static let chamberSamples: [V2] = {
        let whole = MarkShape(open: 1)
        var points = [V2]()
        var y = 0.7
        while y < 7.4 {
            var x = -5.0
            while x < 5.0 {
                if whole.pane(V2(x, y)) < 0 { points.append(V2(x, y)) }
                x += 0.15
            }
            y += 0.15
        }
        return points
    }()

    /// Height along `up` below which `fraction` of the chamber lies.
    static func level(fraction: Double, up: V2, upper: Bool) -> Double {
        let sign = upper ? 1.0 : -1.0
        var heights = chamberSamples.map { $0.x * up.x + sign * $0.y * up.y }
        heights.sort()
        let position = clamp01(fraction) * Double(heights.count - 1)
        let index = Int(position)
        let next = min(heights.count - 1, index + 1)
        return mix(heights[index], heights[next], position - Double(index))
    }
}

struct MarkShader {
    let pose: MarkPose
    let dark: Bool

    private let shape: MarkShape
    private let tone: MarkTone
    private let turnCos: Double
    private let turnSin: Double
    private let checkCos: Double
    private let checkSin: Double
    private let sandUp: V2
    private let sandAcross: V2
    private let gravity: V2
    private let levelA: Double
    private let levelB: Double
    private let streamEnd: Double
    private let upperIsA: Bool
    private let trayHalf: V2
    private let trayMid: Double
    private let glassColor = RGB(hex: 0xFFF8EA)
    private let sandColor = RGB(hex: 0xE87E00)
    private let trayTop = RGB(hex: 0x303034)
    private let trayBottom = RGB(hex: 0x1A1A1C)

    init(pose: MarkPose, dark: Bool) {
        self.pose = pose
        self.dark = dark
        shape = MarkShape(open: pose.open)
        tone = MarkTone.red.blended(.amber, pose.amber).blended(.teal, pose.teal).blended(.grey, pose.grey)
            .mixed(.white, pose.flash)
        turnCos = cos(-pose.rotation)
        turnSin = sin(-pose.rotation)
        checkCos = cos(-pose.checkAngle)
        checkSin = sin(-pose.checkAngle)

        // Sand keeps the orientation it had until its own spring catches up with the glass.
        sandUp = rotate(V2(0, 1), -pose.sandLean)
        sandAcross = V2(sandUp.y, -sandUp.x)
        gravity = rotate(V2(0, -1), -pose.rotation)
        upperIsA = cos(pose.rotation) > 0
        levelA = pose.sandA > 0.002 ? MarkShape.level(fraction: pose.sandA, up: sandUp, upper: true) : -99
        levelB = pose.sandB > 0.002 ? MarkShape.level(fraction: pose.sandB, up: sandUp, upper: false) : -99
        let lower = upperIsA ? levelB : levelA
        let fall = simd_dot(gravity, sandUp)
        // Distance the stream falls from the waist to the pile, or to the chamber floor when it is empty.
        streamEnd = lower > -90 && fall < -0.2 ? max(0, lower / fall) : 7.6

        // The tray first rims the bead, then slides out to the right.
        let rim = smoothstep(0, 0.22, pose.tray)
        let height = mix(MarkSim.radius, MarkSim.radius + 2, rim)
        let right = mix(height, pose.trayEnd, pose.tray)
        trayHalf = V2((right + height) / 2, height)
        trayMid = (right - height) / 2
    }

    /// How far right of the centre the tray has opened, in bead units.
    var trayReach: Double { mix(11, pose.trayEnd, pose.tray) * pose.scale }

    /// Everything painted lies inside these points.
    var bounds: (min: V2, max: V2) {
        let grown = max(1, pose.scale) * (1 + pose.stretch)
        let reach = (MarkSim.radius + 1.6) * grown + max(pose.haloReach, 12) + 4
        let tray = pose.tray > 0.01 ? (pose.trayEnd + 6) * grown : 0
        return (pose.center - V2(reach, reach) * pose.unit, pose.center + V2(max(reach, tray), reach) * pose.unit)
    }

    /// Maps a bead-unit offset from the centre into the lit frame (unstretched, unturned) and the shape frame.
    private func frames(_ w0: V2) -> (lit: V2, shape: V2) {
        let w = w0 / max(0.001, pose.scale)
        let dir = pose.stretchDir, across = V2(-dir.y, dir.x)
        let along = simd_dot(w, dir) / (1 + pose.stretch)
        let side = simd_dot(w, across) / (1 - 0.5 * pose.stretch)
        var lit = dir * along + across * side
        lit.x /= 1 + pose.splat
        lit.y /= 1 - pose.splat
        return (lit, V2(lit.x * turnCos - lit.y * turnSin, lit.x * turnSin + lit.y * turnCos))
    }

    private func tray(_ lit: V2) -> Double {
        pose.tray > 0.01 ? sdRoundBox(lit - V2(trayMid, 0), half: trayHalf, radius: trayHalf.y) : 99
    }

    private func trayColor(_ lit: V2, d: Double, pxl: Double) -> RGB {
        var color = trayBottom.mixed(trayTop, clamp01(0.5 + lit.y / 22))
        // A lit upper edge, and on dark pages a pale rim so the tray doesn't sink into the background.
        color = color.mixed(.white, 0.14 * smoothstep(-1.3, -0.5, d) * (1 - smoothstep(-0.5, -0.05, d)) * smoothstep(-2, 8, lit.y))
        color = color.mixed(dark ? RGB(hex: 0x6E6E76) : .black, (dark ? 0.75 : 0.5) * smoothstep(-0.7, -0.05, d))
        guard pose.controls else { return color }

        let cancel = smoothstep(0.42, 0.64, pose.tray)
        if cancel > 0 {
            let g = (lit - MarkSim.cancelCenter) / mix(0.6, 1, cancel)
            color = color.mixed(.white, 0.14 * pose.hoverCancel * clamp01(0.5 - (simd_length(g) - 8.2) / pxl))
            let cross = min(sdSegment(g, V2(-3, -3), V2(3, 3)), sdSegment(g, V2(-3, 3), V2(3, -3))) - 0.8
            color = color.mixed(.white, cancel * mix(0.78, 1, pose.hoverCancel) * clamp01(0.5 - cross / pxl))
        }

        let finish = smoothstep(0.70, 0.92, pose.tray)
        if finish > 0 {
            let size = mix(0.6, 1, finish) * (1 + 0.06 * pose.hoverFinish + pose.press)
            let g = (lit - MarkSim.finishCenter) / size
            let disc = clamp01(0.5 - (simd_length(g) - 7.4) * size / pxl)
            color = color.mixed(RGB(hex: 0xF4F4F6).mixed(.white, pose.hoverFinish), finish * disc)
            let tick = MarkShape.check(g * 1.28, trim: 1, weight: 1.15) / 1.28
            color = color.mixed(trayBottom, finish * disc * clamp01(0.5 - tick * size / pxl))
        }
        return color
    }

    /// The colour at `point`, where one pixel is `pixel` points wide.
    func color(at point: V2, pixel: Double) -> RGBA {
        var out = RGBA()
        guard pose.visible, pose.scale > 0.001, pose.opacity > 0.001 else { return out }
        let px = pixel / pose.unit
        let w0 = (point - pose.center) / pose.unit
        let distance = simd_length(w0)
        let edge = MarkSim.radius * pose.scale

        if let ring = pose.ring {
            let d = abs(distance - ring.radius) - ring.width / 2
            out.paint((ring.teal ? MarkTone.teal : .red).base, clamp01(0.5 - d / px) * ring.alpha)
        }

        if pose.haloAlpha > 0.002 {
            let t = clamp01((distance - edge + 1) / (pose.haloReach + 1))
            if t < 1 { out.paint(MarkTone.red.base, pose.haloAlpha * pow(1 - t, 1.7)) }
        }

        let pxl = px / pose.scale
        let (lit, q) = frames(w0)
        let d = shape.body(q)
        let dt = tray(lit)

        if min(d, dt) > -1.5, min(d, dt) < 5 {
            let below = frames(w0 + V2(0, 0.9 * pose.scale))
            let ds = min(shape.body(below.shape), tray(below.lit))
            out.paint((d < dt ? tone.rim : RGB.black).mixed(.black, 0.55), (dark ? 0.42 : 0.26) * smoothstep(2.6, -0.9, ds))
        }

        let trayCover = clamp01(0.5 - dt / pxl)
        if trayCover > 0 { out.paint(trayColor(lit, d: dt, pxl: pxl), trayCover) }

        let cover = clamp01(0.5 - d / pxl)
        if cover > 0 {
            let height = clamp01(0.5 + lit.y / 19)
            var color = height < 0.5 ? tone.bottom.mixed(tone.base, height * 2) : tone.base.mixed(tone.top, height * 2 - 1)
            color = color.mixed(tone.rim, 0.5 * smoothstep(-1.25, -0.1, d))
            color = color.mixed(.white, 0.26 * smoothstep(-1.0, -3.0, d) * smoothstep(-1.5, 7.5, lit.y))

            if shape.shoulderHeight > 1.1 {
                let dc = shape.pane(q)
                let inside = clamp01(0.5 - dc / pxl)
                if inside > 0 {
                    var pane = glassColor.mixed(tone.rim, 0.30 * smoothstep(-0.95, 0.1, dc))
                    let isA = q.y > 0
                    let surface = isA ? levelA : levelB
                    let across = simd_dot(q, sandAcross)
                    if surface > -90 {
                        // The draining chamber dips over the waist; the filling one heaps under the stream.
                        let moving = pose.flow * (isA == upperIsA ? -0.55 : 0.8)
                        let shaped = surface + moving * (exp(-across * across / 5.5) - 0.42)
                        let sand = clamp01(0.5 - (simd_dot(q, sandUp) - shaped) / pxl)
                        pane = pane.mixed(sandColor, sand)
                    }
                    if pose.flow > 0.01, isA != upperIsA {
                        let stream = sdSegment(q, V2(0, 0), gravity * streamEnd) - 0.34 * pose.flow
                        pane = pane.mixed(sandColor, clamp01(0.5 - stream / pxl))
                    }
                    color = color.mixed(pane, inside)
                }
            }

            if pose.glyph > 0.01 {
                let size = pose.glyphScale
                let shadow = MarkShape.mic((q + V2(0, 0.55)) / size, voice: pose.voice, bars: pose.bars) * size
                color = color.mixed(tone.rim, 0.24 * pose.glyph * smoothstep(0.9, -0.3, shadow))
                let glyph = MarkShape.mic(q / size, voice: pose.voice, bars: pose.bars) * size
                color = color.mixed(.white, clamp01(0.5 - glyph / pxl) * pose.glyph)
            }

            if pose.check > 0.001 {
                let g = V2(lit.x * checkCos - lit.y * checkSin, lit.x * checkSin + lit.y * checkCos)
                let shadow = MarkShape.check(g + V2(0, 0.55), trim: pose.check)
                color = color.mixed(tone.rim, 0.24 * smoothstep(0.9, -0.3, shadow))
                color = color.mixed(.white, clamp01(0.5 - MarkShape.check(g, trim: pose.check) / pxl))
            }
            out.paint(color, cover)
        }

        if pose.opacity < 1 {
            out.r *= pose.opacity
            out.g *= pose.opacity
            out.b *= pose.opacity
            out.a *= pose.opacity
        }
        return out
    }
}
