import AppKit
import Carbon.HIToolbox

/// A doubtful place that nobody has answered. Both readings stand side by side as one character of the text.
final class Choice: NSTextAttachmentCell {
    let doubt: Doubt
    /// Which recording it is about, and the words of `wrote` it replaces, in UTF-16.
    let take: Int
    let place: NSRange
    /// Which side LocalFlow wrote.
    let guess: Int
    /// Only words like “a” and “to”, which come after the ones that matter.
    let isSmall: Bool

    init(_ doubt: Doubt, at place: NSRange, guess: Int, in take: Int) {
        self.doubt = doubt
        self.place = place
        self.guess = guess
        self.take = take
        isSmall = doubt.asked.allSatisfy { side in
            side.lowercased().split { !$0.isLetter && !$0.isNumber }.allSatisfy { Self.small.contains(String($0)) }
        }
        super.init(textCell: "")
    }

    required init(coder: NSCoder) { fatalError("A choice is never archived.") }

    /// AppKit copies cells byte by byte, which Swift's own fields don't survive.
    override func copy(with zone: NSZone? = nil) -> Any { self }

    private static let small = Set("""
        a an the to of in on at for with and or if as so but than then this that these those it its is are was were am be been \
        i you he she we they me him her us them my your his our their do does did have has had will would just like up out there here \
        s re ve ll d m um uh oh ok okay yeah well also any some
        """.split(separator: " ").map(String.init))

    var question: String { "Did you say \(doubt.asked[0]), or \(doubt.asked[1].isEmpty ? "nothing" : doubt.asked[1])?" }

    override func accessibilityLabel() -> String? { question }

    // MARK: Shape

    fileprivate var edge: CGFloat { isSmall ? 5 : 11 }
    private var middle: CGFloat { isSmall ? 6 : 9 }
    private var margin: CGFloat { isSmall ? 3 : 5.5 }

    private func label(_ side: Int, _ color: NSColor) -> NSAttributedString {
        let words = doubt.asked[side]
        guard words.isEmpty else { return NSAttributedString(string: words, attributes: [.font: Look.font, .foregroundColor: color]) }
        return NSAttributedString(string: doubt.asked[1 - side], attributes: [
            .font: Look.font, .foregroundColor: color.withAlphaComponent(0.62), .strikethroughStyle: NSUnderlineStyle.single.rawValue
        ])
    }

    /// Both sides together stay narrower than a line, however long the words are.
    private lazy var widths = [0, 1].map { min(label($0, .black).size().width, 290) }

    /// Where the capsule goes when its character starts at `point`. At the start of a line it hangs left, so the words keep one edge.
    /// `tail` is the room for the punctuation after it.
    func frame(at point: NSPoint, hanging: Bool, tail: CGFloat = 0) -> NSRect {
        NSRect(x: point.x + (hanging ? -edge : margin), y: point.y + (Look.line - 25) / 2,
               width: widths[0] + widths[1] + 2 * (edge + middle) + tail, height: 25)
    }

    func side(at x: CGFloat, in frame: NSRect) -> Int { x < frame.minX + edge + widths[0] + middle ? 0 : 1 }

    override func cellFrame(for container: NSTextContainer, proposedLineFragment line: NSRect, glyphPosition position: NSPoint,
                            characterIndex index: Int) -> NSRect {
        MainActor.assumeIsolated {
            NSRect(x: 0, y: 0, width: frame(at: .zero, hanging: position.x < 1).maxX + margin, height: 1)
        }
    }

    /// The text system would cut off a choice that hangs into the margin, so the view draws them all itself.
    override func draw(withFrame cell: NSRect, in view: NSView?, characterIndex index: Int, layoutManager: NSLayoutManager) {}

    fileprivate func draw(in text: EditTextView, at index: Int, _ frame: NSRect) {
        let isLive = text.asking === self, isHeld = isLive && text.selectedRange() == NSRange(location: index, length: 1)
        let split = frame.minX + edge + widths[0] + middle, color = isLive && !isSmall ? Look.liveInk : Look.ink

        if isSmall {
            if isLive {
                Look.fill(frame, radius: 12.5, Look.waiting)
                Look.stroke(frame, radius: 12.5, Look.smallLine, 1.25)
            } else {
                let letters = self.frame(at: .zero, hanging: false).width
                Look.line(from: NSPoint(x: frame.minX + 7, y: frame.maxY), to: frame.minX + letters - 7, Look.amber, 2.2, dotted: 5)
            }
            Look.fill(NSRect(x: split - 0.75, y: frame.minY + 6, width: 1.5, height: 13), radius: 1, Look.amber.withAlphaComponent(0.75))
        } else {
            Look.fill(frame, radius: 12.5, isLive ? Look.live : Look.waiting)
            if isLive { Look.stroke(frame, radius: 12.5, Look.liveLine, 1) }
            Look.fill(NSRect(x: split - 1, y: frame.minY, width: 1, height: frame.height), radius: 0, Look.divider)
        }
        if text.pointed?.choice === self, let side = text.pointed?.side {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: frame, xRadius: 12.5, yRadius: 12.5).addClip()
            Look.pointed.setFill()
            NSRect(x: side == 0 ? frame.minX : split, y: frame.minY, width: side == 0 ? split - frame.minX : frame.maxX - split, height: 25)
                .fill(using: .sourceOver)
            NSGraphicsContext.restoreGraphicsState()
        }

        // Drawing a string rounds the ascender, and the words share the line's baseline.
        let top = frame.minY - (Look.line - 25) / 2 + Look.baseline - Look.font.ascender.rounded()
        for (side, x) in [(0, frame.minX + edge), (1, split + middle)] {
            label(side, color).draw(with: NSRect(x: x, y: top, width: widths[side] + 1, height: Look.line),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
        // The fill has covered the punctuation that came with the text.
        if isLive, !isSmall, let marks = text.marks(ofChoiceAt: index) {
            NSAttributedString(string: marks, attributes: [.font: Look.font, .foregroundColor: color])
                .draw(with: NSRect(x: split + middle + widths[1] + 0.5, y: top, width: frame.width, height: Look.line), options: .usesLineFragmentOrigin)
        }

        if text.arrowsAnswer, isLive {
            let gap: CGFloat = isSmall ? 1.5 : 2, long: CGFloat = isSmall ? 4 : 4.5
            for (tip, back) in [(frame.minX - gap - long, frame.minX - gap), (frame.maxX + gap + long, frame.maxX + gap)] {
                let arrow = NSBezierPath()
                arrow.move(to: NSPoint(x: tip, y: frame.midY))
                arrow.line(to: NSPoint(x: back, y: frame.midY - 4.5))
                arrow.line(to: NSPoint(x: back, y: frame.midY + 4.5))
                arrow.close()
                Look.amber.setFill()
                arrow.fill()
            }
        }
        if isHeld { Look.stroke(frame.insetBy(dx: -0.5, dy: -0.5), radius: 13, Look.amber, 2.5) }
    }
}

extension NSAttributedString.Key {
    /// Which word of which recording a character came from. What is typed belongs with the word before it.
    static let origin = Self("org.alphaxiv.localflow.origin")
    /// The choice that words were put in place of.
    static let choice = Self("org.alphaxiv.localflow.choice")
}

/// `word` is -1 for what stands before the first one.
struct Origin: Hashable { let take, word: Int }

extension NSAttributedString {
    private var whole: NSRange { NSRange(location: 0, length: length) }

    /// The choices still in the text, in reading order.
    var choices: [(choice: Choice, index: Int)] {
        var found: [(Choice, Int)] = []
        enumerateAttribute(.attachment, in: whole) { value, range, _ in
            guard let choice = (value as? NSTextAttachment)?.attachmentCell as? Choice else { return }
            found.append((choice, range.location))
        }
        return found
    }

    /// The words that stand where a choice stood.
    var answered: [(choice: Choice, range: NSRange)] {
        var found: [(Choice, NSRange)] = []
        enumerateAttribute(.choice, in: whole) { value, range, _ in
            guard let choice = value as? Choice else { return }
            found.append((choice, range))
        }
        return found
    }

    /// Whether a word stands right there, and not a space, a mark or an end of the text.
    func hasWord(at index: Int) -> Bool {
        guard 0..<length ~= index else { return false }
        let text = string as NSString, letters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "\u{FFFC}"))
        return text.substring(with: text.rangeOfComposedCharacterSequence(at: index)).unicodeScalars.first.map(letters.contains) == true
    }

    /// Whether words can stand there without a space before them.
    func opens(at index: Int) -> Bool {
        guard index > 0 else { return true }
        let marks = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "([{“‘"))
        return (string as NSString).rangeOfCharacter(from: marks, range: NSRange(location: index - 1, length: 1)).length > 0
    }

    /// Where a word stands now, unless it was changed or is gone.
    fileprivate func range(of origin: Origin, reading word: String) -> NSRange? {
        var start: Int?
        enumerateAttribute(.origin, in: whole) { value, range, stop in
            guard value as? Origin == origin else { return }
            start = range.location
            stop.pointee = true
        }
        guard let start, case let place = NSRange(location: start, length: word.utf16.count), NSMaxRange(place) <= length,
              (string as NSString).substring(with: place) == word else { return nil }
        return place
    }
}

extension NSMutableAttributedString {
    /// Puts a choice where its words are, and keeps the same letters selected. Returns false if those words were changed already,
    /// or the caret or an end of the selection is inside them.
    func place(_ choice: Choice, among words: [NSRange], of wrote: String, keeping selection: inout NSRange) -> Bool {
        let wrote = wrote as NSString, end = NSMaxRange(choice.place)
        let touched = words.indices.filter { words[$0].location < end && choice.place.location < NSMaxRange(words[$0]) }
        func now(_ word: Int) -> NSRange? {
            self.range(of: Origin(take: choice.take, word: word), reading: wrote.substring(with: words[word]))
        }

        var range: NSRange, word: NSRange, ends = NSRange(), isFirst = false
        if let first = touched.first, let last = touched.last {
            guard let start = now(first), touched.allSatisfy({ now($0) != nil }), let stop = now(last),
                  NSMaxRange(start) <= stop.location || first == last else { return false }
            range = NSRange(location: start.location + choice.place.location - words[first].location, length: 0)
            range.length = stop.location + end - words[last].location - range.location
            (word, ends) = (start, NSUnionRange(start, stop))
        } else {
            // Words that may be missing go right after the word before them, or in front of everything.
            let last = words.lastIndex { NSMaxRange($0) <= choice.place.location }
            guard !words.isEmpty, let start = now(last ?? 0) else { return false }
            range = NSRange(location: start.location + (last.map { words[$0].length } ?? 0), length: 0)
            (word, isFirst) = (start, last == nil)
        }
        // A dash between words isn't one of them, so it can be gone while they are still there.
        guard range.location >= 0, NSMaxRange(range) <= length,
              (string as NSString).substring(with: range) == wrote.substring(with: choice.place) else { return false }
        // Something typed onto either end makes it another word. A question about part of a word looks at the ends of the whole one.
        let isWhole = if isFirst {
            opens(at: range.location)
        } else if range.length == 0 {
            !hasWord(at: range.location)
        } else {
            !hasWord(at: ends.location - 1) && !hasWord(at: NSMaxRange(ends))
        }
        guard isWhole else { return false }

        let attachment = NSTextAttachment()
        attachment.attachmentCell = choice
        // What comes after the word can be from another recording.
        var like = attributes(at: word.location, effectiveRange: nil).filter { $0.key != .choice }
        if isFirst { like[.origin] = Origin(take: choice.take, word: -1) }
        let added = NSMutableAttributedString(string: "\u{FFFC}", attributes: like)
        added.addAttribute(.attachment, value: attachment, range: NSRange(location: 0, length: 1))
        if range.length == 0 { added.insert(NSAttributedString(string: " ", attributes: like), at: isFirst ? 1 : 0) }

        let grown = added.length - range.length
        if NSMaxRange(range) <= selection.location {
            // A caret stays with the word before it, except at the end of the text.
            if selection != range || range.location == length { selection.location += grown }
        } else if NSMaxRange(selection) > range.location {
            guard NSUnionRange(selection, range) == selection else { return false }
            selection.length += grown
        }
        replaceCharacters(in: range, with: added)
        return true
    }

    /// Puts one side in place of a choice, and returns where its words are. Left-out words take a space with them.
    @discardableResult
    func answer(_ choice: Choice, at index: Int, with side: Int) -> NSRange {
        var like = attributes(at: index, effectiveRange: nil)
        like[.attachment] = nil
        like[.choice] = choice
        let words = NSAttributedString(string: choice.doubt.asked[side], attributes: like)
        let range = words.length == 0 ? gap(at: index) : NSRange(location: index, length: 1)
        replaceCharacters(in: range, with: words)
        return NSRange(location: range.location, length: words.length)
    }

    /// The choice at `index` and the space that goes with it, unless something was typed right beside them.
    func gap(at index: Int) -> NSRange {
        let text = string as NSString
        if index > 0, text.character(at: index - 1) == 32, !hasWord(at: index + 1) { return NSRange(location: index - 1, length: 2) }
        let hasSpace = index + 1 < length && text.character(at: index + 1) == 32 && opens(at: index)
        return NSRange(location: index, length: hasSpace ? 2 : 1)
    }
}

/// The words in the box. It draws the choices, the lines under answered words and the caret, and reports the keys that mean something here.
final class EditTextView: NSTextView, NSLayoutManagerDelegate {
    enum Key {
        case enter(later: Bool), escape, play, arrow(Int), tab(Int), keep, undo, redo, copy, option(Bool), click(Choice, Int)
    }

    static let closingKeys = [kVK_Return, kVK_ANSI_KeypadEnter, kVK_Escape]

    /// Returns whether the box took the key.
    var onKey: (Key) -> Bool = { _ in false }
    /// The one choice the arrows and ⌘R are about.
    var asking: Choice?
    /// Whether ← and → answer it now.
    var arrowsAnswer = false
    /// What to light behind the words, on a tile or with a flat wash.
    var lights: [(range: NSRange, isTile: Bool)] = [] { didSet { needsDisplay = true } }
    fileprivate var pointed: (choice: Choice, side: Int)? { didSet { needsDisplay = true } }
    /// Space above the first line.
    var top: CGFloat = 20 {
        didSet { if top != oldValue { invalidateTextContainerOrigin() } }
    }
    private let caret = Caret(frame: .zero)

    override var textContainerOrigin: NSPoint { NSPoint(x: Look.inset, y: top) }

    let plain: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        (paragraph.minimumLineHeight, paragraph.maximumLineHeight) = (Look.line, Look.line)
        return [.font: Look.font, .foregroundColor: Look.ink, .paragraphStyle: paragraph]
    }()

    /// Fills in what a new box needs. The text system builds the view through several initializers.
    func prepare(width: CGFloat) {
        isRichText = false
        // Answers have to be undone together with typing, so the box keeps its own history.
        allowsUndo = false
        // The box holds exactly what was said and typed.
        enabledTextCheckingTypes = 0
        isContinuousSpellCheckingEnabled = false
        inlinePredictionType = .no
        drawsBackground = false
        insertionPointColor = .clear
        isVerticallyResizable = false
        isHorizontallyResizable = false
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = false
        textContainer?.size = NSSize(width: width - 2 * Look.inset, height: .greatestFiniteMagnitude)
        layoutManager?.delegate = self
        frame.size.width = width

        defaultParagraphStyle = plain[.paragraphStyle] as? NSParagraphStyle
        typingAttributes = plain
        selectedTextAttributes = [.backgroundColor: Look.selection]
        setAccessibilityLabel("Dictation")
        addSubview(caret)
    }

    // MARK: Lines

    /// Every line is as tall as any other, whatever font or choice is on it.
    nonisolated func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<NSRect>,
                                   lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                                   in container: NSTextContainer, forGlyphRange glyphs: NSRange) -> Bool {
        rect.pointee.size.height = Look.line
        used.pointee.size.height = Look.line
        baselineOffset.pointee = Look.baseline
        return true
    }

    /// Moves the punctuation after each choice into its capsule. Everything after it stays where it is.
    nonisolated func layoutManager(_: NSLayoutManager, didCompleteLayoutFor container: NSTextContainer?, atEnd: Bool) {
        MainActor.assumeIsolated {
            guard let layoutManager, let textStorage else { return }
            for (choice, index) in textStorage.choices {
                guard let tail = tail(ofChoiceAt: index) else { continue }
                let start = layoutManager.location(forGlyphAt: layoutManager.glyphIndexForCharacter(at: index))
                let inside = choice.frame(at: start, hanging: start.x < 1).maxX - choice.edge + 0.5
                let places = (tail.location..<NSMaxRange(tail)).map(layoutManager.location(forGlyphAt:)), shift = places[0].x - inside

                let run = layoutManager.range(ofNominallySpacedGlyphsContaining: NSMaxRange(tail) - 1)
                let rest = NSRange(location: NSMaxRange(tail), length: NSMaxRange(run) - NSMaxRange(tail))
                if rest.length > 0 { layoutManager.setLocation(layoutManager.location(forGlyphAt: rest.location), forStartOfGlyphRange: rest) }
                for (glyph, place) in zip(tail.location..., places) {
                    layoutManager.setLocation(NSPoint(x: place.x - shift, y: place.y), forStartOfGlyphRange: NSRange(location: glyph, length: 1))
                }
            }
        }
    }

    /// The glyphs of the punctuation right after a choice, up to the next space. A dash can wrap to the next line and stays there.
    private func tail(ofChoiceAt index: Int) -> NSRange? {
        guard let layoutManager, let text = textStorage?.mutableString else { return nil }
        let marks = text.range(of: #"^[^\s\p{L}\p{N}\x{FFFC}]+(?=\s|$)"#, options: .regularExpression,
                               range: NSRange(location: index + 1, length: text.length - index - 1))
        guard marks.length > 0 else { return nil }

        let glyphs = layoutManager.glyphRange(forCharacterRange: marks, actualCharacterRange: nil)
        var line = NSRange()
        layoutManager.lineFragmentRect(forGlyphAt: layoutManager.glyphIndexForCharacter(at: index), effectiveRange: &line)
        return NSMaxRange(glyphs) <= NSMaxRange(line) ? glyphs : nil
    }

    fileprivate func marks(ofChoiceAt index: Int) -> String? {
        guard let layoutManager, let tail = tail(ofChoiceAt: index) else { return nil }
        return (string as NSString).substring(with: layoutManager.characterRange(forGlyphRange: tail, actualGlyphRange: nil))
    }

    var textHeight: CGFloat {
        guard let layoutManager, let textContainer else { return Look.line }
        layoutManager.ensureLayout(for: textContainer)
        return max(Look.line, layoutManager.usedRect(for: textContainer).height.rounded())
    }

    /// Where a caret at `index` stands: its left edge and the middle of its line.
    func caretPoint(at index: Int) -> NSPoint {
        guard let layoutManager, let textContainer else { return .zero }
        layoutManager.ensureLayout(for: textContainer)
        var line = NSRect(x: 0, y: 0, width: 0, height: Look.line), x: CGFloat = 0
        if index < string.utf16.count {
            let glyph = layoutManager.glyphIndexForCharacter(at: index)
            line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            x = layoutManager.location(forGlyphAt: glyph).x
        } else if layoutManager.extraLineFragmentTextContainer != nil {
            line = layoutManager.extraLineFragmentRect
        } else if layoutManager.numberOfGlyphs > 0 {
            let last = NSRange(location: layoutManager.numberOfGlyphs - 1, length: 1)
            line = layoutManager.lineFragmentRect(forGlyphAt: last.location, effectiveRange: nil)
            x = layoutManager.boundingRect(forGlyphRange: last, in: textContainer).maxX
        }
        return NSPoint(x: textContainerOrigin.x + x, y: textContainerOrigin.y + line.minY + Look.line / 2)
    }

    private func choice(at index: Int) -> Choice? {
        guard let textStorage, index < textStorage.length else { return nil }
        return (textStorage.attribute(.attachment, at: index, effectiveRange: nil) as? NSTextAttachment)?.attachmentCell as? Choice
    }

    func frame(ofChoiceAt index: Int) -> NSRect? {
        guard let layoutManager, let choice = choice(at: index) else { return nil }
        let point = caretPoint(at: index), glyph = layoutManager.glyphIndexForCharacter(at: index)
        let room = marks(ofChoiceAt: index).map { $0.size(withAttributes: [.font: Look.font]).width + 0.5 } ?? 0
        return choice.frame(at: NSPoint(x: point.x, y: point.y - Look.line / 2), hanging: layoutManager.location(forGlyphAt: glyph).x < 1, tail: room)
    }

    /// Shows the caret at `index`, or none while words are selected or a choice is held.
    func showCaret(at index: Int?) {
        caret.isHidden = index == nil
        guard let index else { return }
        let point = caretPoint(at: index)
        caret.frame = NSRect(x: point.x, y: point.y - 10.5, width: 2, height: 21)
        caret.blink()
    }

    /// The part of each line that `range` covers, without the space at its end.
    private func lines(of range: NSRange) -> [NSRect] {
        guard let layoutManager, let textContainer else { return [] }
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil), text = string as NSString
        var lines: [NSRect] = []
        layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, line, _ in
            var words = layoutManager.characterRange(forGlyphRange: NSIntersectionRange(line, glyphs), actualGlyphRange: nil)
            let last = text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: .backwards, range: words)
            guard last.location != NSNotFound else { return }
            words.length = NSMaxRange(last) - words.location
            let shown = layoutManager.glyphRange(forCharacterRange: words, actualCharacterRange: nil)
            lines.append(layoutManager.boundingRect(forGlyphRange: shown, in: textContainer)
                .offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y))
        }
        return lines
    }

    /// The boxes to light for `range`, one for each line. Words that are gone leave a narrow one in the gap.
    func boxes(for range: NSRange) -> [NSRect] {
        if range.length == 1, let frame = frame(ofChoiceAt: range.location) {
            return [frame.insetBy(dx: choice(at: range.location)?.isSmall == true ? -6 : -8.5, dy: -3)]
        }
        guard range.length > 0 else {
            let point = caretPoint(at: range.location)
            return [NSRect(x: point.x - 5.5, y: point.y - 12.5, width: 6.5, height: 25)]
        }
        return lines(of: range).map { NSRect(x: $0.minX - 3, y: $0.midY - 12.5, width: $0.width + 6, height: 25) }
    }

    override func draw(_ dirtyRect: NSRect) {
        for (range, isTile) in lights {
            for box in boxes(for: range) {
                let radius: CGFloat = box.height > 25 ? 15.5 : min(7, box.width / 2)
                if isTile { Look.raisedTile(box, radius: radius) } else { Look.fill(box, radius: radius, Look.wash) }
            }
        }
        // It leaves its own clip behind, and a choice can hang into the margin.
        NSGraphicsContext.saveGraphicsState()
        super.draw(dirtyRect)
        NSGraphicsContext.restoreGraphicsState()
        for (choice, index) in textStorage?.choices ?? [] {
            if let frame = frame(ofChoiceAt: index), frame.insetBy(dx: -8, dy: -4).intersects(dirtyRect) { choice.draw(in: self, at: index, frame) }
        }
        for (_, range) in textStorage?.answered ?? [] {
            for line in lines(of: range) {
                Look.line(from: NSPoint(x: line.minX + 1, y: line.minY + Look.baseline + 5.5), to: line.maxX - 1, Look.teal, 1.75)
            }
        }
    }

    /// Closes the capsule that stood at `frame` down into the line under the words that answer it.
    func close(_ frame: NSRect, into words: NSRange) {
        guard window?.isVisible == true, words.length > 0, let layoutManager, let textContainer else { return }
        let glyphs = layoutManager.glyphRange(forCharacterRange: words, actualCharacterRange: nil)
        let word = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer).offsetBy(dx: Look.inset, dy: top)
        let ghost = Ghost(frame: NSRect(x: word.minX, y: word.minY + Look.baseline + 4.5, width: word.width, height: 2))
        addSubview(ghost)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.timingFunction = Look.ease
            let end = ghost.frame
            ghost.frame = NSRect(x: word.minX - 9, y: frame.minY, width: word.width + 18, height: frame.height)
            ghost.animator().frame = end
        } completionHandler: {
            MainActor.assumeIsolated { ghost.removeFromSuperview() }
        }
    }

    // MARK: Pointer

    /// The box can be in sight without having the keyboard, and one click has to do.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func choice(at event: NSEvent) -> (Choice, Int)? {
        let point = convert(event.locationInWindow, from: nil)
        for (choice, index) in textStorage?.choices ?? [] {
            if let frame = frame(ofChoiceAt: index), frame.contains(point) { return (choice, choice.side(at: point.x, in: frame)) }
        }
        return nil
    }

    override func mouseDown(with event: NSEvent) {
        if isEditable, let (choice, side) = choice(at: event), onKey(.click(choice, side)) { return }
        super.mouseDown(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        let now = isEditable ? choice(at: event) : nil
        if now?.0 !== pointed?.choice || now?.1 != pointed?.side { pointed = now }
        if now == nil { super.mouseMoved(with: event) } else { NSCursor.pointingHand.set() }
    }

    override func mouseExited(with event: NSEvent) {
        if pointed != nil { pointed = nil }
        super.mouseExited(with: event)
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        let key = Int(event.keyCode), flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if hasMarkedText() { return super.keyDown(with: event) }
        switch key {
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Escape:
            // AppKit doesn't report when a key pressed with ⌘ comes up, so the box couldn't wait for it.
            if flags.contains(.command) { return }
            if key == kVK_Escape {
                _ = onKey(.escape)
            } else if !flags.contains(.shift) {
                if !event.isARepeat { _ = onKey(.enter(later: flags.contains(.option))) }
            } else if isEditable {
                insertNewlineIgnoringFieldEditor(nil)
            }
        case _ where !isEditable:
            break
        case kVK_LeftArrow, kVK_RightArrow:
            if !flags.isEmpty || !onKey(.arrow(key == kVK_LeftArrow ? 0 : 1)) { super.keyDown(with: event) }
        case kVK_Tab:
            _ = onKey(.tab(flags.contains(.shift) ? -1 : 1))
        default:
            super.keyDown(with: event)
        }
    }

    override func flagsChanged(with event: NSEvent) {
        _ = onKey(.option(event.modifierFlags.contains(.option)))
        super.flagsChanged(with: event)
    }

    /// LocalFlow has no menu bar to supply these.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command), event.modifierFlags.isDisjoint(with: [.control, .option]) else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers {
        case "r": return onKey(.play)
        case "d": return onKey(.keep)
        case "z": return onKey(.undo)
        case "Z": return onKey(.redo)
        case "a": selectAll(nil)
        case "c": if selectedRange().length > 0 { copy(nil) } else { return onKey(.copy) }
        case "x": cut(nil)
        case "v": pasteAsPlainText(nil)
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    /// AppKit asks before typed words, but not before an accent or an input method starts to write.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        if !hasMarkedText(), !shouldChangeText(in: self.selectedRange(), replacementString: nil) { return }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    /// Copied words are the ones Return would paste.
    override func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let textStorage else { return false }
        let words = NSMutableAttributedString(attributedString: textStorage.attributedSubstring(from: selectedRange()))
        for (choice, index) in words.choices.reversed() { words.answer(choice, at: index, with: choice.guess) }
        board.clearContents()
        return board.setString(words.string, forType: .string)
    }

    private final class Caret: NSView {
        override func draw(_ dirtyRect: NSRect) { Look.fill(bounds, radius: 1, Look.teal) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        /// Starts over at each move, so it is always lit while something happens.
        func blink() {
            wantsLayer = true
            let blink = CAKeyframeAnimation(keyPath: "opacity")
            blink.values = [1, 1, 0, 0, 1]
            blink.keyTimes = [0, 0.52, 0.6, 0.92, 1]
            blink.duration = 1.06
            blink.repeatCount = .infinity
            layer?.add(blink, forKey: "blink")
        }
    }

    private final class Ghost: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let shape = bounds.insetBy(dx: 0.75, dy: min(0.75, bounds.height / 4))
            Look.fill(shape, radius: min(12.5, shape.height / 2), Look.selection)
            Look.stroke(shape, radius: min(12.5, shape.height / 2), Look.teal, 1.5)
        }
    }
}
