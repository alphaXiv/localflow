import AppKit

/// The thread under the words, with a bead for each spoken word, or for each phrase once there are too many.
/// Pointing at a bead lights its words, and a click plays from there.
final class BeadString: NSView {
    /// A spoken word, or the words that one choice is about.
    struct Beat {
        let id: Origin
        let letters: Int
        /// In seconds from the first recording.
        let at, end: Double
        /// Punctuation follows.
        let closes: Bool
        let choice: Choice?
    }

    private struct Bead {
        /// Which beats it stands for.
        var beats: Range<Int>
        var least: CGFloat = 9, span = 0.0, middle = 0.5
        /// The stretch of the thread that belongs to it. Stretches touch, so the pointer is always on exactly one.
        var from: CGFloat = 0, to: CGFloat = 0
    }

    /// Where a beat is drawn now, and where it is going.
    private struct Spot {
        var x: CGFloat, radius: CGFloat, glow: CGFloat = 0
        var goal: CGFloat, size: CGFloat
        var born: TimeInterval
    }

    private enum Tone { case plain, amber, teal }

    static let height: CGFloat = 32
    private static let most = 74, phrase = 20, pace: CGFloat = 46, stop = 0.16
    private var room: CGFloat { bounds.width - 2 * Look.inset }

    var beats: [Beat] = [] { didSet { restring() } }
    /// The choices nobody has made.
    var open: Set<Choice> = [] { didSet { if open != oldValue { needsDisplay = true } } }
    /// Someone is speaking, so the thread hums and nothing on it can be pointed at.
    var isLive = false {
        didSet {
            guard isLive, !oldValue else { return }
            letGo()
            run()
        }
    }
    var level: CGFloat = 0
    /// The beat that is being played.
    var playhead: () -> Int? = { nil }
    /// Other words are pointed at, or are due to be scrolled into sight.
    var onPoint: () -> Void = {}
    var onPlay: (Int) -> Void = { _ in }

    private var beads: [Bead] = []
    private var spots: [Origin: Spot] = [:]
    private var pointer: (x: CGFloat, from: CGFloat, came: TimeInterval, stopped: TimeInterval)?
    private var lit: Int?
    /// The phrase that has opened into its words, and where the pointer was in it.
    private var opened: (beats: Range<Int>, x: CGFloat, share: CGFloat)?
    private var tray: Range<Int>?
    private var played: Int?
    private var hum: CGFloat = 0
    private var link: CADisplayLink?
    private var now: TimeInterval = 0

    /// The beats under the pointer, the phrase around them, and whether they should be scrolled into sight.
    var pointed: (beats: Range<Int>, phrase: Range<Int>?, isDue: Bool)? {
        guard let lit, let pointer else { return nil }
        let beats = beads[lit].beats
        let phrase = beats.count > 1 ? beats : opened.flatMap { $0.beats.count <= Self.phrase && $0.beats.contains(beats.lowerBound) ? $0.beats : nil }
        return (beats, phrase, now - pointer.came >= Self.stop)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Phrases

    private func asks(_ beat: Int) -> Bool { beats[beat].choice != nil }

    /// Sorts beats into phrases of about 4 to 20 words. If that makes more than `most`, some of them join up.
    private func phrases(in range: Range<Int>, most: Int = .max) -> [Range<Int>] {
        var groups: [Range<Int>] = []
        for beat in range {
            if let last = groups.last, !asks(beat - 1), !asks(beat), !beats[beat - 1].closes, beats[beat].at - beats[beat - 1].end < 0.25, last.count < 12 {
                groups[groups.count - 1] = last.lowerBound..<beat + 1
            } else {
                groups.append(beat..<beat + 1)
            }
        }

        // Short neighbours join first, across short pauses. Doubts come last.
        func cost(_ index: Int) -> Double {
            let one = groups[index - 1], two = groups[index], size = one.count + two.count
            let isTiny = min(one.count, two.count) < 4 && size <= Self.phrase
            let isAsked = one.contains(where: asks) || two.contains(where: asks)
            return Double(size) + 20 * (beats[two.lowerBound].at - beats[one.upperBound - 1].end) + (isTiny ? 0 : 100) + (isAsked ? 1_000 : 0)
        }
        var costs = groups.indices.dropFirst().map(cost)
        while let least = costs.min(), let index = costs.firstIndex(of: least), groups.count > most || least < 100 {
            groups[index] = groups[index].lowerBound..<groups[index + 1].upperBound
            groups.remove(at: index + 1)
            costs.remove(at: index)
            if index > 0 { costs[index - 1] = cost(index) }
            if index < costs.count { costs[index] = cost(index + 1) }
        }
        return groups
    }

    private func parts(of range: Range<Int>) -> [Range<Int>] {
        range.count > Self.phrase ? phrases(in: range) : range.map { $0..<$0 + 1 }
    }

    // MARK: Places

    private func size(of range: Range<Int>) -> CGFloat {
        range.count > 1 ? min(6.5, 3.5 + 0.35 * CGFloat(range.count)) : 2.2 + 0.28 * CGFloat(min(10, beats[range.lowerBound].letters))
    }

    /// Lays beads along `room`. Each gets its `least`, and beyond that as much as it took to say, times `most` or less.
    @discardableResult
    private func share(_ range: Range<Int>, from start: CGFloat, within room: CGFloat, most: CGFloat) -> CGFloat {
        func width(_ bead: Bead, _ scale: CGFloat) -> CGFloat { max(bead.least, bead.span * Self.pace * scale) }
        func total(_ scale: CGFloat) -> CGFloat { beads[range].reduce(0) { $0 + width($1, scale) } }
        var low: CGFloat = 0, high = most
        if total(most) <= room {
            low = most
        } else {
            for _ in 0..<24 {
                let middle = (low + high) / 2
                if total(middle) > room { high = middle } else { low = middle }
            }
        }
        var x = start
        for index in range {
            beads[index].from = x
            x += width(beads[index], low)
            beads[index].to = x
        }
        return low
    }

    /// Works out where every bead belongs. They travel there a frame at a time.
    private func restring() {
        var groups = beats.count <= Self.most ? beats.indices.map { $0..<$0 + 1 } : phrases(in: beats.indices, most: Self.most)
        if isLive, beats.count > Self.most {
            // The newest words stay single for as long as there is room.
            for index in groups.indices.reversed() where groups.count + groups[index].count - 1 <= Self.most {
                groups.replaceSubrange(index...index, with: groups[index].map { $0..<$0 + 1 })
            }
        }
        beads = groups.enumerated().map { index, group in
            let first = beats[group.lowerBound], last = beats[group.upperBound - 1]
            let from = index == 0 ? first.at : (beats[group.lowerBound - 1].end + first.at) / 2
            let to = index == groups.count - 1 ? last.end : (last.end + beats[group.upperBound].at) / 2
            return Bead(beats: group, span: to - from, middle: to > from ? ((first.at + last.end) / 2 - from) / (to - from) : 0.5)
        }
        let isFull = share(beads.indices, from: Look.inset, within: room, most: 1) < 1
        if let opened, let index = beads.firstIndex(where: { $0.beats.contains(opened.beats.lowerBound) }) {
            open(index, for: opened, most: isFull ? 20 : 1)
        }

        for bead in beads {
            let edge = min(4.5, (bead.to - bead.from) / 2)
            let x = min(max(bead.from + (bead.to - bead.from) * bead.middle, bead.from + edge), bead.to - edge)
            let size = max(bead.beats.contains(where: asks) ? 3.6 : 1.5, min(size(of: bead.beats), 0.94 * (x - bead.from), 0.94 * (bead.to - x)))
            for beat in bead.beats {
                let id = beats[beat].id
                spots[id, default: Spot(x: x, radius: size, goal: x, size: size, born: isLive ? now : -.infinity)].goal = x
                spots[id]?.size = size
            }
        }
        lit = pointer.flatMap { pointer in beads.firstIndex { $0.from <= pointer.x && pointer.x < $0.to } }
        run()
    }

    /// Opens one bead in place, and slides the others aside. What was under the pointer stays under it.
    private func open(_ index: Int, for opened: (beats: Range<Int>, x: CGFloat, share: CGFloat), most: CGFloat) {
        let air: CGFloat = 4
        func least(_ range: Range<Int>) -> CGFloat { beads[range].reduce(0) { $0 + $1.least } }
        for other in beads.indices where other != index { beads[other].least = beads[other].beats.contains(where: asks) ? 9 : 6 }
        let before = 0..<index, others = { (least: CGFloat) in least }(least(before) + least(index + 1..<beads.count))

        let inside = parts(of: beads[index].beats).flatMap { $0 == opened.beats ? parts(of: $0) : [$0] }
        let ideal = inside.map { min(max(2 * size(of: $0) + 4, 10), 14) }, fit = min(1, (room - 2 * air - others) / ideal.reduce(0, +))
        let cells = ideal.map { max(9, $0 * fit) }, wide = cells.reduce(0, +) + 2 * air, thin = min(1, (room - wide) / max(others, 1))
        for other in beads.indices where other != index { beads[other].least *= thin }

        let under = inside.indices.filter { opened.beats.contains(inside[$0].lowerBound) }
        let lead = cells[..<(under.first ?? 0)].reduce(0, +), span = under.reduce(0) { $0 + cells[$1] }
        let first = Look.inset + least(before), last = Look.inset + room - wide - least(index + 1..<beads.count)
        let start = min(max(opened.x - air - lead - opened.share * span, first), max(first, last))
        share(before, from: Look.inset, within: start - Look.inset, most: most)
        share(index + 1..<beads.count, from: start + wide, within: Look.inset + room - start - wide, most: most)

        var x = start + air
        var words = zip(inside, cells).map { beats, cell in
            defer { x += cell }
            return Bead(beats: beats, from: x, to: x + cell)
        }
        // The clear ends of the tray belong to its outer words.
        words[0].middle = (air + cells[0] / 2) / (air + cells[0])
        words[0].from = start
        words[words.count - 1].middle = cells[cells.count - 1] / 2 / (air + cells[cells.count - 1])
        words[words.count - 1].to = start + wide
        beads.replaceSubrange(index...index, with: words)
    }

    // MARK: Pointer

    override func mouseMoved(with event: NSEvent) { point(at: convert(event.locationInWindow, from: nil).x, at: event.timestamp) }

    /// Nothing on the string moves while the pointer does. A phrase opens once the pointer stops.
    func point(at x: CGFloat, at time: TimeInterval) {
        guard !isLive, !beads.isEmpty else { return }
        now = time
        if pointer == nil { pointer = (x, x, time, time) }
        pointer?.x = x
        if let from = pointer?.from, abs(x - from) >= 3 {
            pointer?.from = x
            pointer?.stopped = time
        }

        let index = beads.firstIndex { $0.from <= x && x < $0.to }
        if index != lit {
            lit = index
            pointer?.stopped = time
            onPoint()
        }
        (index == nil ? NSCursor.arrow : .pointingHand).set()
        run()
    }

    override func mouseExited(with event: NSEvent) { letGo() }

    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }

    override func mouseDown(with event: NSEvent) {
        mouseMoved(with: event)
        if let lit { onPlay(beads[lit].beats.lowerBound) }
    }

    /// The pointer left or a key was pressed: the light goes out and the phrase folds up.
    func letGo() {
        guard pointer != nil else { return }
        (pointer, lit, opened) = (nil, nil, nil)
        restring()
        onPoint()
    }

    // MARK: Motion

    func run() {
        needsDisplay = true
        guard window?.isVisible == true else { return step(to: now) }
        guard link == nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        now = CACurrentMediaTime()
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) { step(to: link.targetTimestamp) }

    /// Moves everything to where it is at `time`. A string that can't be seen is there at once.
    func step(to time: TimeInterval) {
        let isStill = window?.isVisible != true || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let elapsed = max(0, time - now), wasDue = pointed?.isDue == true
        now = time
        func ease(_ constant: Double) -> CGFloat { isStill ? 1 : 1 - exp(-elapsed / constant) }
        var isMoving = isLive

        if let pointer, let lit {
            if pointed?.isDue == true, !wasDue { onPoint() }
            if time - pointer.stopped >= Self.stop, beads[lit].beats.count > 1 {
                let bead = beads[lit]
                opened = (bead.beats, pointer.x, (pointer.x - bead.from) / (bead.to - bead.from))
                tray = bead.beats
                self.pointer?.stopped = .infinity
                restring()
                onPoint()
            }
            isMoving = isMoving || time - pointer.came < Self.stop || time - pointer.stopped < Self.stop
        }

        let playing = playhead()
        if playing != played {
            played = playing
            onPoint()
        }
        isMoving = isMoving || playing != nil

        let level = isLive && !isStill ? level : 0
        hum += (level - hum) * ease(level > hum ? 0.04 : 0.16)
        isMoving = isMoving || hum > 0.01

        let chase = ease(0.065), fade = ease(0.09)
        for bead in beads {
            let isOn = bead.beats == lit.map { beads[$0].beats } || playing.map(bead.beats.contains) == true
            for beat in bead.beats {
                guard var spot = spots[beats[beat].id] else { continue }
                spot.x = abs(spot.goal - spot.x) < 0.05 ? spot.goal : spot.x + (spot.goal - spot.x) * chase
                spot.radius = abs(spot.size - spot.radius) < 0.05 ? spot.size : spot.radius + (spot.size - spot.radius) * chase
                spot.glow = isOn ? 1 : spot.glow < 0.02 ? 0 : spot.glow * (1 - fade)
                isMoving = isMoving || spot.x != spot.goal || spot.radius != spot.size || !isOn && spot.glow > 0 || time - spot.born < 0.2
                spots[beats[beat].id] = spot
            }
        }

        needsDisplay = true
        guard !isMoving else { return }
        link?.invalidate()
        link = nil
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        func height(_ x: CGFloat) -> CGFloat {
            guard hum > 0.01 else { return bounds.midY }
            let swell = pow(sin(CGFloat.pi * min(max((x - Look.inset) / room, 0), 1)), 0.6)
            return bounds.midY + hum * swell * (3.4 * sin(x * 0.043 + now * 11) + 1.5 * sin(x * 0.117 - now * 17))
        }
        let thread = NSBezierPath()
        thread.move(to: NSPoint(x: Look.inset, y: height(Look.inset)))
        for x in stride(from: Look.inset, through: Look.inset + room, by: hum > 0.01 ? 4 : room) { thread.line(to: NSPoint(x: x, y: height(x))) }
        thread.lineWidth = 1.25
        thread.lineCapStyle = .round
        Look.thread.setStroke()
        thread.stroke()

        if let tray, tray.upperBound <= beats.count, let first = spots[beats[tray.lowerBound].id], let last = spots[beats[tray.upperBound - 1].id] {
            Look.fill(NSRect(x: first.x - 7.5, y: bounds.midY - 9, width: last.x - first.x + 15, height: 18), radius: 9, Look.wash)
            if opened == nil, last.x - first.x < 0.5 { self.tray = nil }
        }

        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        for tone in [Tone.plain, .amber, .teal] {
            for bead in beads where self.tone(of: bead) == tone {
                var last: CGFloat = -9
                for beat in bead.beats {
                    guard let spot = spots[beats[beat].id], abs(spot.x - last) >= 0.5 else { continue }
                    last = spot.x
                    // A new bead pops onto the string.
                    let age = min(1, max(0, (now - spot.born) / 0.2)), pop = 1 - pow(1 - age, 3) + 0.35 * sin(.pi * age)
                    let pearl = Self.pearl(tone, (spot.radius + 2 * spot.glow) * pop, isDark: isDark)
                    pearl.draw(in: NSRect(origin: NSPoint(x: spot.x - pearl.size.width / 2, y: height(spot.x) - pearl.size.height / 2), size: pearl.size),
                               from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                }
            }
        }
    }

    private func tone(of bead: Bead) -> Tone {
        if let played, bead.beats.contains(played) { return .teal }
        guard bead.beats.contains(where: asks) else { return .plain }
        return bead.beats.contains { beats[$0].choice.map(open.contains) == true } ? .amber : .teal
    }

    private struct Pearl: Hashable { let tone: Tone, size: Int, isDark: Bool }
    private static var pearls: [Pearl: NSImage] = [:]

    /// Pearls are drawn once for each size and kept, so a full string costs little more than a thread.
    private static func pearl(_ tone: Tone, _ radius: CGFloat, isDark: Bool) -> NSImage {
        let key = Pearl(tone: tone, size: Int((radius * 10).rounded()), isDark: isDark)
        if let made = pearls[key] { return made }

        let radius = max(0.1, CGFloat(key.size) / 10), side = ceil(radius * 2 + 4)
        let colors = Look.pearl(tone == .plain ? 0 : tone == .amber ? 1 : 2, isDark: isDark)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            let middle = side / 2, circle = NSBezierPath(ovalIn: NSRect(x: middle - radius, y: middle - radius, width: 2 * radius, height: 2 * radius))
            // AppKit's own shadow would fall upwards here, because the string is drawn in a flipped view.
            let below = NSPoint(x: middle, y: middle - 0.7)
            NSGradient(starting: .black.withAlphaComponent(0.3), ending: .clear)?
                .draw(fromCenter: below, radius: max(0, radius - 0.75), toCenter: below, radius: radius + 1, options: .drawsBeforeStartingLocation)
            circle.addClip()
            NSGradient(colors: colors, atLocations: [0, 0.4, 0.85, 1], colorSpace: .sRGB)?
                .draw(fromCenter: NSPoint(x: middle - radius * 0.35, y: middle + radius * 0.45), radius: radius * 0.05,
                      toCenter: NSPoint(x: middle, y: middle), radius: radius, options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
            return true
        }
        pearls[key] = image
        return image
    }
}
