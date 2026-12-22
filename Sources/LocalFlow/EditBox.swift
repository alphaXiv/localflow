import AppKit
import AVFoundation
import Carbon.HIToolbox

/// Holds a dictation to be checked before it is pasted. It takes the keyboard without activating LocalFlow,
/// so the app underneath stays in front and keeps its own focus.
@MainActor
final class EditBox: NSPanel, NSTextViewDelegate, AVAudioPlayerDelegate {
    /// What the box asks of the Mac around it.
    @MainActor
    struct Surroundings {
        var frontApp: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }
        var isSecure: () -> Bool = { IsSecureEventInputEnabled() }
        var canPaste: () -> Bool = { CGPreflightPostEventAccess() }
        var clipboard = NSPasteboard.general
        var pressPaste: (pid_t) -> Bool = EditBox.pressPaste
        var show: (EditBox, _ keyboard: Bool) -> Void = { box, keyboard in
            if keyboard { box.makeKeyAndOrderFront(nil) } else { box.orderFrontRegardless() }
        }
    }

    /// What the bead does once the words are in.
    enum BeadCue { case scatter([(center: NSPoint, isSmall: Bool)]), check, leave }

    /// Usually one. A paste can fail after the next dictation has begun, and its words come back beside the new ones.
    private(set) static var onScreen: [EditBox] = []
    /// The box a new dictation goes into.
    static var inUse: EditBox? { onScreen.last(where: \.isKeyWindow) ?? onScreen.last }
    var isOpen: Bool { Self.onScreen.contains(self) }

    /// How often everything saved has been deleted. Recordings from before the last time are never saved again.
    static var deletions = 0 { didSet { (counter, tally) = (SavedTally(), nil) } }
    private static var counter = SavedTally()
    /// How much is saved, as last counted.
    private(set) static var tally: SavedTally.Count?

    let text = EditTextView(usingTextLayoutManager: false)
    private(set) lazy var view = EditBoxView(text, width: min(Look.width, area.width - 40))
    private let mac: Surroundings
    private let area: NSRect
    private let id = UUID()
    /// The app the words go to.
    private var app: NSRunningApplication?

    /// Where dictations are saved, or nil to save nothing. Asked at every write, since the setting can change while the box is open.
    private let folder: () -> URL?
    /// The name on the key that ends a recording.
    var finishKey = ""
    /// Nobody has pasted from a box before.
    var isFirst = false
    var score: SavedDictation.Score = { _, _ in nil }
    var onFinishRecording: () -> Void = {}
    var onCancelRecording: () -> Void = {}
    var onBead: (BeadCue) -> Void = { _ in }
    var onLanded: () -> Void = {}
    /// Changes Your words, and returns the list from before.
    var editWords: (_ change: (String) -> String) -> String = { _ in "" }
    var onSettings: () -> Void = {}

    private struct Take {
        var row: SavedDictation
        let audio: Microphone.Audio
        let second: Task<Microphone.Audio, Never>?
        let deletions: Int
        let words: [(place: NSRange, sound: Range<Int>)]
        /// Nil until the listeners have been heard while the words were in sight.
        var choices: [Choice]?
    }

    private var takes: [Take] = []
    /// The words of the recording under way, what they replaced, and the deletions before it.
    private var recording: (range: NSRange, replaced: NSAttributedString, deletions: Int, began: TimeInterval)?
    /// How many recordings the listeners still have to hear.
    private var checks = 0
    /// Return was pressed before the final words arrived.
    private var isCommitting = false
    private var pasted: (app: String, at: Date)?
    var isPasted: Bool { pasted != nil }
    /// Saving failed, and the words can go without it.
    private var skipsSaving = false
    /// Someone asked not to save these words.
    private var staysUnsaved = false
    private var opened = ContinuousClock.now
    private var saves = 0
    /// Each recording's row as last saved. Answers that come later are added to it.
    private var saved: [Int: SavedDictation] = [:]
    /// The latest paste. Each one waits for the one before it.
    private(set) static var pastes: Task<Void, Never>?
    /// Once no paste is under way, these are the only words that quitting would lose.
    static var unsent: [String] { onScreen.map(\.finished.string).filter { $0.contains { !$0.isWhitespace } } }
    private var player: AVAudioPlayer?
    /// Where in the recordings the player began, in seconds.
    private var playsFrom = 0.0
    /// The Return or Esc that is down, and what waits for it to come up.
    private var heldKey: UInt16?
    private var onRelease: (() -> Void)?

    private var answers: [Choice: (side: Int, by: Doubt.Outcome)] = [:]
    private var asking: Choice?
    /// The choice whose answer is being typed.
    private var typing: Choice?
    /// The caret is where the box put it, so ← and → answer.
    private var isResting = false
    private var note: EditBoxView.Note?
    private var isOptionDown = false
    /// A spelling that was fixed by hand and could be kept.
    private var offered: String?
    /// The words put into the list from here, each with the spellings it replaced.
    private var kept: [(word: String, old: [String])] = []
    private var showsKept = false
    private var lookingForSpelling: Task<Void, Never>?

    override var canBecomeKey: Bool { true }

    init(folder: @escaping () -> URL?, in mac: Surroundings = Surroundings()) {
        self.folder = folder
        self.mac = mac
        area = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame ?? .zero
        super.init(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        setContentSize(view.frame.size)
        contentView = view
        title = "Dictation"
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        animationBehavior = .none

        app = mac.frontApp()
        text.delegate = self
        text.onKey = { [weak self] in self?.receive($0) ?? false }
        view.play.onPress = { [weak self] in self?.play() }
        view.copy.onPress = { [weak self] in self?.copyAll() }
        view.string.playhead = { [weak self] in self?.playhead }
        view.string.onPoint = { [weak self] in self?.light() }
        view.string.onPlay = { [weak self] beat in
            guard let self else { return }
            play(from: view.string.beats[beat].at - Self.slack)
        }
        view.cancel.onPress = { [weak self] in self?.escape() }
        view.main.onPress = { [weak self] in
            guard let self else { return }
            if recording == nil { commit(later: isOptionDown) } else { onFinishRecording() }
        }
    }

    required init?(coder: NSCoder) { nil }

    // MARK: Words

    /// Makes room at the cursor for a new recording.
    func listen() {
        player?.stop()
        let selection = text.selectedRange()
        recording = (selection, text.textStorage!.attributedSubstring(from: selection), Self.deletions, CACurrentMediaTime())
        // The box can't close on a Return from before the new words.
        onRelease = nil
        text.isEditable = false
        app = mac.frontApp()
        open(keyboard: isKeyWindow)
    }

    /// Shows the latest words of the recording. The last few may still change, so they are quieter.
    func write(_ words: String) {
        guard let range = recording?.range else { return }
        let draft = NSMutableAttributedString(attributedString: spaced(words, in: range)), string = draft.string as NSString
        var firm = string.length
        for _ in 0..<3 where firm > 0 {
            let blank = string.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards, range: NSRange(location: 0, length: firm))
            firm = blank.location == NSNotFound ? 0 : blank.location
        }
        draft.addAttribute(.foregroundColor, value: Look.quiet, range: NSRange(location: firm, length: string.length - firm))
        let written = replace(range, with: draft)
        recording?.range = written
        thread(words)
        refresh()
        fit()
    }

    /// Puts the final words in, and lets them be edited. A problem has to be read before Return pastes them.
    /// Returns which of the box's recordings this is. `finishChecking` has to follow once the listeners are done with it.
    @discardableResult
    func settle(_ words: String, phrases: [Recognizer.Phrase], audio: Microphone.Audio, began: Date,
                second: Task<Microphone.Audio, Never>? = nil, problem: String? = nil) -> Int? {
        guard let recording else { return nil }
        let row = SavedDictation(box: id, at: began, app: app?.bundleIdentifier, audio: audio, phrases: phrases, wrote: words)
        let take = Take(row: row, audio: audio, second: second, deletions: recording.deletions, words: row.words(in: audio.samples))
        let added = NSMutableAttributedString(attributedString: spaced(words, in: recording.range))
        let start = (added.string as NSString).range(of: words, options: .literal).location
        added.addAttribute(.origin, value: Origin(take: takes.count, word: -1), range: NSRange(location: 0, length: added.length))
        for (index, word) in take.words.enumerated() {
            let from = start + word.place.location
            added.addAttribute(.origin, value: Origin(take: takes.count, word: index), range: NSRange(location: from, length: added.length - from))
        }

        takes.append(take)
        _ = replace(recording.range, with: added)
        pasted = nil
        checks += 1
        let commits = isCommitting && problem == nil
        settled()
        if let problem { open(keyboard: true, noting: .plain(problem)) }
        if commits { commit() }
        return takes.count - 1
    }

    /// Drops the recording under way and keeps the rest.
    func abandon() {
        guard let recording else { return }
        _ = replace(recording.range, with: recording.replaced)
        settled()
        if takes.isEmpty { leave() }
    }

    private func settled() {
        recording = nil
        isCommitting = false
        opened = .now
        text.isEditable = true
        (past, future) = ([], [])
        (offered, kept, showsKept) = (nil, [], false)
        isResting = true
        refresh()
        thread()
        fit()
        countSaved()
    }

    /// Words, with a space on either side that needs one.
    private func spaced(_ words: String, in range: NSRange) -> NSAttributedString {
        let lead = words.isEmpty || text.textStorage!.opens(at: range.location) ? "" : " "
        let trail = words.isEmpty || !text.textStorage!.hasWord(at: NSMaxRange(range)) ? "" : " "
        return NSAttributedString(string: lead + words + trail, attributes: text.plain)
    }

    private func replace(_ range: NSRange, with words: NSAttributedString) -> NSRange {
        text.textStorage!.replaceCharacters(in: range, with: words)
        text.setSelectedRange(NSRange(location: range.location + words.length, length: 0))
        return NSRange(location: range.location, length: words.length)
    }

    /// The text as Return pastes it. LocalFlow's own words stand in for every choice that nobody made.
    private var finished: NSAttributedString {
        let copy = NSMutableAttributedString(attributedString: text.textStorage!)
        for (choice, index) in copy.choices.reversed() { copy.answer(choice, at: index, with: choice.guess) }
        return copy
    }

    // MARK: Doubts

    /// Whether a second opinion would still be shown or saved.
    var wantsOpinions: Bool { isOpen || folder() != nil }

    /// Takes in what the listeners wrote for one phrase, whenever that comes. Only words in sight can be asked about,
    /// and nothing may move while a recording or an input method is writing.
    func consider(_ opinion: Recognizer.SecondOpinion, on phrase: Int, of take: Int) async {
        while recording != nil || text.hasMarkedText() { try? await Task.sleep(for: .milliseconds(50)) }
        takes[take].row.phrases[phrase].heard = opinion.heard
        if isOpen, onRelease == nil { ask(takes[take].row.questions(in: opinion, on: phrase), in: take) }
        let phrases = takes[take].row.phrases
        addToSaved(take) { $0.phrases = phrases }
    }

    private func ask(_ questions: [(doubt: Doubt, place: NSRange, guess: Int)], in take: Int) {
        let storage = text.textStorage!, wrote = takes[take].row.wrote, words = takes[take].words.map(\.place)
        let rested = isResting
        var selection = text.selectedRange(), placed: [Choice] = []
        for question in questions {
            let choice = Choice(question.doubt, at: question.place, guess: question.guess, in: take)
            if storage.place(choice, among: words, of: wrote, keeping: &selection) { placed.append(choice) }
        }
        takes[take].choices = (takes[take].choices ?? []) + placed
        guard !placed.isEmpty else { return }
        thread()

        // What was typed meanwhile can still be undone without losing them.
        for moments in [\EditBox.past, \.future] {
            for index in self[keyPath: moments].indices {
                let older = NSMutableAttributedString(attributedString: self[keyPath: moments][index].text)
                for choice in placed where !older.place(choice, among: words, of: wrote, keeping: &self[keyPath: moments][index].selection) {
                    // The caret was inside its words then.
                    var end = NSRange(location: older.length, length: 0)
                    if older.place(choice, among: words, of: wrote, keeping: &end) { self[keyPath: moments][index].selection = end }
                }
                self[keyPath: moments][index].text = older
            }
        }
        text.setSelectedRange(selection)
        isResting = rested
        refresh()
        fit()
        if rested, let asking { reveal(place(of: asking)) }
        onBead(.scatter(placed.compactMap { choice in
            index(of: choice).flatMap(text.frame(ofChoiceAt:)).map { (screen(NSPoint(x: $0.midX, y: $0.maxY - 2)), choice.isSmall) }
        }))
        if let asking { say("\(unanswered.count) to check. \(asking.question)") }
    }

    /// The listeners are done with one of the recordings. `heard` is false if they couldn't hear all of it.
    func finishChecking(heard: Bool) {
        checks -= 1
        guard isOpen, checks == 0, recording == nil else { return }
        refresh()
        onBead(heard && asking == nil ? .check : .leave)
    }

    /// The choices nobody has made, with the words that matter first.
    private var unanswered: [Choice] {
        let choices = text.textStorage!.choices.map(\.choice)
        return choices.filter { !$0.isSmall } + choices.filter(\.isSmall)
    }

    private func index(of choice: Choice) -> Int? { text.textStorage!.choices.first { $0.choice === choice }?.index }

    private func place(of choice: Choice) -> NSRange? { index(of: choice).map { NSRange(location: $0, length: 1) } }

    private func choice(filling range: NSRange) -> Choice? {
        text.textStorage!.choices.first { range == NSRange(location: $0.index, length: 1) }?.choice
    }

    private var held: Choice? { choice(filling: text.selectedRange()) }

    private func answer(_ choice: Choice, with side: Int, by hand: Doubt.Outcome) {
        guard let index = index(of: choice), let frame = text.frame(ofChoiceAt: index) else { return }
        remember()
        let storage = text.textStorage!, turn = unanswered, place = turn.firstIndex { $0 === choice } ?? 0
        let wasHeld = held === choice, rested = isResting || wasHeld, before = storage.length, selection = text.selectedRange()
        let words = storage.answer(choice, at: index, with: side)
        /// Where one end of the selection is now.
        func moved(_ end: Int) -> Int { end <= words.location ? end : max(NSMaxRange(words), end + storage.length - before) }
        let start = moved(selection.location)
        answers[choice] = (side, hand)
        asking = turn.dropFirst(place + 1).first ?? turn.first { $0 !== choice }

        text.setSelectedRange(wasHeld ? NSRange(location: storage.length, length: 0)
            : NSRange(location: start, length: moved(NSMaxRange(selection)) - start))
        isResting = rested
        showsKept = false
        lookForSpelling()
        refresh()
        fit()
        text.close(frame, into: words)
        if let asking { reveal(self.place(of: asking)) }
        say((choice.doubt.asked[side].isEmpty ? "Left out" : choice.doubt.asked[side]) + ". " + (asking?.question ?? "Nothing left to check."))
    }

    /// Puts the keyboard on the next or previous choice. Past the last one, the caret goes back to the end.
    private func hold(_ step: Int) {
        let turn = unanswered
        guard !turn.isEmpty else { return }
        let now = held.flatMap { held in turn.firstIndex { $0 === held } }
        let next = now.map { $0 + step } ?? (step > 0 ? turn.firstIndex { $0 === asking } ?? 0 : turn.count - 1)
        guard turn.indices.contains(next), let index = index(of: turn[next]) else {
            asking = turn[0]
            return rest(at: text.string.utf16.count)
        }
        asking = turn[next]
        text.setSelectedRange(NSRange(location: index, length: 1))
        reveal()
        say(turn[next].question)
    }

    private func rest(at location: Int) {
        text.setSelectedRange(NSRange(location: location, length: 0))
        isResting = true
        refresh()
        reveal()
    }

    private func say(_ words: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [.announcement: words])
    }

    // MARK: Typing

    private struct Moment {
        var text: NSAttributedString, selection: NSRange
        let answers: [Choice: (side: Int, by: Doubt.Outcome)], asking: Choice?, isResting: Bool, kept: [(word: String, old: [String])]
    }

    private var past: [Moment] = [], future: [Moment] = []
    private var lastTyped = ContinuousClock.now - .seconds(1)

    private var moment: Moment {
        Moment(text: NSAttributedString(attributedString: text.textStorage!), selection: text.selectedRange(), answers: answers,
               asking: asking, isResting: isResting, kept: kept)
    }

    /// Letters typed in one go are undone together.
    private func remember(typing: Bool = false) {
        defer { lastTyped = typing ? .now : .now - .seconds(1) }
        if typing, ContinuousClock.now - lastTyped < .milliseconds(900) { return }
        past.append(moment)
        future = []
    }

    private func travel(_ back: ReferenceWritableKeyPath<EditBox, [Moment]>, _ forth: ReferenceWritableKeyPath<EditBox, [Moment]>) {
        guard let then = self[keyPath: back].popLast() else { return }
        self[keyPath: forth].append(moment)
        if kept.count > then.kept.count, let last = kept.last {
            // A word removed in Settings meanwhile stays away.
            _ = editWords { DictationWords.entries(in: $0).contains(last.word) ? DictationWords.replacing([last.word], with: last.old, in: $0) : $0 }
        }
        showsKept = then.kept.count > kept.count
        if showsKept, let word = then.kept.last?.word { _ = editWords { DictationWords.adding(word, to: $0) } }
        text.textStorage!.setAttributedString(then.text)
        (answers, asking, kept) = (then.answers, then.asking, then.kept)
        text.setSelectedRange(NSIntersectionRange(then.selection, NSRange(location: 0, length: then.text.length)))
        if then.selection.location >= then.text.length { text.setSelectedRange(NSRange(location: then.text.length, length: 0)) }
        text.typingAttributes[.choice] = nil
        isResting = then.isResting
        lastTyped = .now - .seconds(1)
        lookForSpelling()
        refresh()
        fit()
        reveal()
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString words: String?) -> Bool {
        guard recording == nil else { return false }
        let held = held
        // Space is too easy to press on the way to somewhere else.
        if held != nil, words == " " { return false }
        // ⌃Y and ⌃T know a choice only as a bare character. A swap would lose its words.
        if let words, words.contains("\u{FFFC}") {
            let isSwap = (text.string as NSString).substring(with: range).utf16.sorted() == words.utf16.sorted()
            if !isSwap { text.insertText(words.replacing("\u{FFFC}", with: ""), replacementRange: range) }
            return false
        }
        // Deleting a question about a missing word leaves it out.
        if words == "", let choice = choice(filling: range), choice.doubt.asked[choice.guess].isEmpty,
           case let gap = text.textStorage!.gap(at: range.location), gap.length > range.length {
            text.insertText("", replacementRange: gap)
            return false
        }
        if !text.hasMarkedText() { remember(typing: true) }

        // Words typed over a choice belong to it until punctuation ends them or the caret moves away.
        // So do letters typed onto the end of any answer.
        if let held { typing = held } else if isResting { typing = nil }
        if let first = words?.first, held == nil, !first.isLetter, !first.isNumber, !"'’".contains(first), typing == nil || !" -".contains(first) {
            typing = nil
            text.typingAttributes[.choice] = nil
        } else if let typing {
            text.typingAttributes[.choice] = typing
        }
        text.typingAttributes[.attachment] = nil
        return true
    }

    func textDidChange(_ notification: Notification) {
        // The caret has moved on, and the bead would be in the way.
        onBead(.leave)
        isResting = false
        showsKept = false
        lookForSpelling()
        refresh()
        fit()
        reveal()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        // While the text is being replaced, nothing can be laid out yet.
        guard recording == nil, text.textStorage!.editedMask.isEmpty else { return }
        isResting = false
        typing = nil
        refresh()
    }

    /// Offers to keep a spelling that was fixed by hand, if the list of words could write it and it isn't an ordinary word.
    private func lookForSpelling() {
        lookingForSpelling?.cancel()
        offered = nil
        lookingForSpelling = Task {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, isOpen, recording == nil else { return }
            func isKnown(_ word: String) -> Bool {
                NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false, inSpellDocumentWithTag: 0,
                                                    wordCount: nil).location == NSNotFound
            }
            let marks = CharacterSet(charactersIn: ".,;:!?…\"“”()")
            offered = rows.flatMap(\.changes).filter { $0.kind == .spelling }.map { change in
                (change.from.trimmingCharacters(in: marks), change.to.trimmingCharacters(in: marks))
            }.last { from, to in
                from != to && !kept.contains { $0.word == to } && DictationWords([to]).format(from) == to && to.split(separator: " ").contains { word in
                    // The dictionary has names such as Monday only with their capital.
                    let small = word.lowercased()
                    return !isKnown(small) && (word.dropFirst().contains(where: \.isUppercase) || !isKnown(small.capitalized))
                }
            }?.1
            if offered != nil { refresh() }
        }
    }

    private func keep() {
        guard let word = offered else { return }
        remember()
        offered = nil
        kept.append((word, DictationWords.spellings(of: word, in: editWords { DictationWords.adding(word, to: $0) })))
        showsKept = true
        refresh()
        say("\(word) is in Your words")
    }

    /// Returns whether the key meant something to the box.
    private func receive(_ key: EditTextView.Key) -> Bool {
        switch key {
        case .enter(let later): commit(later: later)
        case .escape: escape()
        case .option(let isDown):
            isOptionDown = isDown
            refresh()
        case _ where recording != nil: return false
        case .play: play()
        case .copy:
            guard isFailed else { return false }
            copyAll()
        case .arrow(let side):
            guard text.arrowsAnswer, let asking else { return false }
            answer(asking, with: side, by: .arrow)
        case .click(let choice, let side): answer(choice, with: side, by: .click)
        case .tab(let step): hold(step)
        case .keep: keep()
        case .undo: travel(\.past, \.future)
        case .redo: travel(\.future, \.past)
        }
        return true
    }

    // MARK: Look

    /// Brings everything but the words themselves up to date.
    private func refresh() {
        let unanswered = unanswered, isListening = recording != nil, selection = text.selectedRange()
        if !unanswered.contains(where: { $0 === asking }) { asking = unanswered.first }
        let held = held
        if let held { asking = held }
        text.asking = isListening ? nil : asking
        text.arrowsAnswer = !isListening && asking != nil && (isResting || held != nil)
        text.selectedTextAttributes = [.backgroundColor: held == nil ? Look.selection : .clear]
        view.string.isLive = isListening
        view.string.open = Set(unanswered)
        light()
        text.needsDisplay = true

        var state = EditBoxView.State()
        state.note = note
        state.cancel = note == nil ? "Cancel" : "Close"
        let name = app?.localizedName ?? "this app"
        if isListening {
            state.main = [.text("Finish"), .cap(finishKey)]
            state.left = idle
            if isFirst, text.string.isEmpty { state.hello = "Say something. You’ll see it here before it goes into \(name)." }
        } else {
            let isClear = !unanswered.contains { !$0.isSmall }, copies = !mac.canPaste(), isAway = isFailed && !isKeyWindow
            state.play = player?.isPlaying == true ? "Stop" : takes.isEmpty ? nil : "Play"
            state.isLit = copies || checks == 0 && isClear && !isAway
            let label = copies ? "Copy" : isOptionDown && saves(now: folder()) ? "Paste, check later" : !isClear ? "Paste best guess"
                : isAway || isPasted && note != nil ? "Paste again" : "Paste into \(name)"
            state.main = [.text(label), .cap("return")]
            state.left = left(unanswered.count, held: held != nil)
        }
        view.show(state)
        text.showCaret(at: isListening ? recording.map { NSMaxRange($0.range) } : selection.length == 0 ? selection.location : nil)
    }

    private func left(_ count: Int, held isHeld: Bool) -> [(parts: [BoxButton.Part], action: () -> Void)] {
        if showsKept, let word = kept.last?.word { return [([.chip(word), .text("is in Your words")], { [weak self] in self?.onSettings() })] }
        if let offered { return [([.cap("⌘D"), .text("Always write"), .strong(offered)], { [weak self] in self?.keep() })] }
        guard let asking else { return idle }
        let question = " Which did you say?" + (count > 1 ? " \(count) to go" : "")
        guard text.arrowsAnswer else { return [([.cap("tab"), .text(String(question.dropFirst()))], { [weak self] in self?.hold(1) })] }
        return [([.cap("←")], { [weak self] in self?.answer(asking, with: 0, by: .click) }),
                ([.cap("→"), .text(isHeld ? " Or type what you said" : question)], { [weak self] in self?.answer(asking, with: 1, by: .click) })]
    }

    private func saves(now folder: URL?) -> Bool { folder != nil && !staysUnsaved }

    private var idle: [(parts: [BoxButton.Part], action: () -> Void)] {
        var words = "Nothing you say leaves this Mac"
        if saves(now: folder()), !isFirst, let tally = Self.tally, tally.words > 0 {
            words = "\(tally.words.formatted()) words saved on this Mac"
        }
        return [([.lock, .text(words)], { [weak self] in self?.showSaved() })]
    }

    /// What is saved, and the ways out of it.
    private func showSaved() {
        let menu = NSMenu()
        if saves(now: folder()), let tally = Self.tally {
            let time = Duration.seconds(tally.seconds).formatted(.units(allowed: [.hours, .minutes], width: .narrow))
            menu.addItem(withTitle: "\(tally.words.formatted()) words and \(time) of your voice, only on this Mac", action: nil, keyEquivalent: "")
            menu.addItem(withTitle: "Show in Finder", action: #selector(showInFinder), keyEquivalent: "").target = self
            if saved.isEmpty { menu.addItem(withTitle: "Don’t Save This One", action: #selector(stayUnsaved), keyEquivalent: "").target = self }
        } else {
            menu.addItem(withTitle: "LocalFlow listens and writes here. It needs no account and no internet.", action: nil, keyEquivalent: "")
            menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: "").target = self
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 18, y: view.main.frame.minY - 4), in: view)
    }

    @objc private func showInFinder() { folder().map { _ = NSWorkspace.shared.open($0) } }
    @objc private func showSettings() { onSettings() }
    @objc private func stayUnsaved() {
        staysUnsaved = true
        refresh()
    }

    private func countSaved() {
        guard let folder = folder() else { return }
        Task {
            Self.tally = await Self.counter.count(in: folder)
            if isOpen { refresh() }
        }
    }

    // MARK: Window

    /// How tall the words are on screen. It follows how tall they want to be.
    private var shownHeight: CGFloat = 0
    /// Where the words are being scrolled to.
    private var goal: CGFloat?
    /// When the box began to appear, and how far below its place it still is.
    private var appeared: TimeInterval?
    private var sunk: CGFloat = 0
    /// The box came back at the top of the screen, because what has to be clicked is usually under its normal place.
    private var hangs = false
    private var link: CADisplayLink?
    private var lastStep: TimeInterval = 0

    private func open(keyboard: Bool, noting note: EditBoxView.Note? = nil) {
        self.note = note
        let appears = !isOpen
        if appears {
            hangs = isFailed
            let other = Self.onScreen.last { $0.hangs == hangs }?.frame
            let y = hangs ? (other.map { $0.minY - 8 } ?? area.maxY - 14) - frame.height : other.map { $0.maxY + 8 } ?? area.minY + 14
            setFrameOrigin(NSPoint(x: (area.midX - frame.width / 2).rounded(), y: y.rounded()))
            Self.onScreen.append(self)
            alphaValue = 0.01
        }
        refresh()
        fit()
        mac.show(self, keyboard)
        view.string.run()
        if appears, isVisible {
            appeared = CACurrentMediaTime()
            run()
        } else {
            alphaValue = 1
        }
        if keyboard { makeFirstResponder(text) }
        switch note {
        case .failed(let what, let then)?: say("\(what) \(then)")
        case .plain(let words)?: say(words)
        case nil: break
        }
    }

    private var wantedHeight: CGFloat { view.wordsHeight(within: (area.height * 0.6).rounded(.down)) }

    /// The box stands on its bottom edge and grows upward, or hangs and grows downward, a frame at a time while it can be seen.
    private func fit() {
        if isVisible { run() } else { step(to: lastStep) }
    }

    private func run() {
        guard link == nil else { return }
        let link = displayLink(target: self, selector: #selector(tick(_:)))
        lastStep = CACurrentMediaTime()
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) { step(to: link.targetTimestamp) }

    /// Moves everything to where it is at `now`. A box that can't be seen is there at once.
    func step(to now: TimeInterval) {
        let isStill = !isVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let ease = isStill ? 1 : 1 - exp(-max(0, now - lastStep) / 0.065)
        lastStep = now
        let wanted = wantedHeight
        shownHeight = abs(wanted - shownHeight) < 0.4 ? wanted : shownHeight + (wanted - shownHeight) * ease
        var isMoving = shownHeight != wanted

        var rises: CGFloat = 0
        if let appeared {
            let share = min(1, max(0, (now - appeared) / (isStill ? 0.09 : 0.2))), left = pow(1 - share, 3)
            alphaValue = max(0.01, 1 - left)
            rises = isStill ? 0 : (24 * left).rounded() / 2
            if share == 1 { self.appeared = nil } else { isMoving = true }
        }

        let height = view.arrange(words: shownHeight).rounded(.up)
        setFrame(NSRect(x: frame.minX, y: (hangs ? frame.maxY - height : frame.minY) + sunk - rises, width: view.frame.width, height: height), display: true)
        sunk = rises

        let clip = view.scroll.contentView, room = max(0, text.frame.height - shownHeight)
        var at = min(clip.bounds.minY, room)
        if followsWords {
            (at, goal) = (room, nil)
        } else if let goal {
            let end = min(goal, room)
            at = abs(end - at) < 0.5 ? end : at + (end - at) * ease
            if at == end, !isMoving { self.goal = nil } else { isMoving = true }
        }
        if at != clip.bounds.minY {
            clip.scroll(to: NSPoint(x: 0, y: at))
            view.scroll.reflectScrolledClipView(clip)
        }

        guard !isMoving else { return }
        link?.invalidate()
        link = nil
        invalidateShadow()
    }

    /// While someone speaks at the end of the text, its last line stays in sight.
    private var followsWords: Bool { recording.map { NSMaxRange($0.range) == text.string.utf16.count } ?? false }

    /// Scrolls just enough to show some words or the caret, with a line or two around them.
    private func reveal(_ words: NSRange? = nil) {
        let words = words ?? NSRange(location: text.selectedRange().location, length: 0), boxes = text.boxes(for: words)
        guard let first = boxes.first?.midY, let last = boxes.last?.midY else { return }
        let tall = wantedHeight, top = goal ?? view.scroll.contentView.bounds.minY
        let to = first - 56 < top ? first - 84 : last + 56 > top + tall ? last + 84 - tall : top
        goal = max(0, min(to, text.top + text.textHeight + 12 - tall))
        fit()
    }

    /// Where a point of the text is on screen once the box has stopped growing and scrolling.
    private func screen(_ point: NSPoint) -> NSPoint {
        let tall = wantedHeight, room = max(0, text.top + text.textHeight + 12 - tall)
        let scrolled = followsWords ? room : min(goal ?? view.scroll.contentView.bounds.minY, room)
        return NSPoint(x: frame.minX + point.x, y: frame.minY + sunk + Look.keys + Look.string + tall - (point.y - scrolled))
    }

    /// The bead rests after the latest words, or above them when more words follow.
    var beadPlace: DictationIndicator.Place {
        let end = recording.map { NSMaxRange($0.range) } ?? text.selectedRange().location, string = text.string as NSString
        let caret = screen(text.caretPoint(at: end))
        return end == string.length || string.character(at: end) == 10
            ? .init(center: NSPoint(x: caret.x + 16, y: caret.y), stem: CGVector(dx: -16, dy: 0), unit: 1)
            : .init(center: NSPoint(x: caret.x, y: caret.y + 25), stem: CGVector(dx: 0, dy: -25), unit: 1)
    }

    func takeKeyboard() { open(keyboard: true, noting: note) }

    /// Shows a closed box again, to copy its words, paste them elsewhere or correct what was saved.
    func reopen() {
        skipsSaving = false
        app = mac.frontApp()
        opened = .now
        onRelease = nil
        text.isEditable = recording == nil
        open(keyboard: true, noting: pasted.map { .plain("Pasted into \($0.app) at \($0.at.formatted(date: .omitted, time: .shortened))") })
        rest(at: text.string.utf16.count)
    }

    override func close() {
        player?.stop()
        lookingForSpelling?.cancel()
        onRelease = nil
        appeared = nil
        isOptionDown = false
        text.isEditable = true
        Self.onScreen.removeAll { $0 === self }
        orderOut(nil)
        onBead(.leave)
    }

    /// Closes the box once the key that asked for it is up. Held, it would repeat in the app underneath, where Return can send a message.
    private func leave(then next: @escaping () -> Void = {}) {
        guard heldKey != nil else {
            close()
            return next()
        }
        appeared = nil
        alphaValue = 0
        text.isEditable = false
        onRelease = { [weak self] in
            self?.close()
            next()
        }
        Task {
            try? await Task.sleep(for: .seconds(1))
            if onRelease != nil { open(keyboard: true, noting: .plain("Let go of the key to close this box.")) }
        }
    }

    override func sendEvent(_ event: NSEvent) {
        // Any other key stops the repeat.
        if event.type == .keyDown { view.string.letGo() }
        if event.type == .keyDown { heldKey = EditTextView.closingKeys.contains(Int(event.keyCode)) ? event.keyCode : nil }
        if event.type == .keyUp, event.keyCode == heldKey { heldKey = nil }
        super.sendEvent(event)
        if heldKey == nil, let onRelease {
            self.onRelease = nil
            onRelease()
        }
    }

    /// After a failed paste, the words go to whichever app was clicked before coming back.
    override func becomeKey() {
        super.becomeKey()
        guard isFailed else { return }
        app = mac.frontApp()
        refresh()
    }

    /// The key comes up in whichever window has the keyboard now, so a box waiting for it would close much later.
    override func resignKey() {
        super.resignKey()
        heldKey = nil
        isCommitting = false
        if isFailed { refresh() }
        guard onRelease != nil else { return }
        onRelease = nil
        text.isEditable = true
        open(keyboard: false, noting: note)
    }

    /// Esc belongs to the recording under way, even if it goes into another box.
    private func escape() {
        if let recording = Self.onScreen.first(where: { $0.recording != nil }) { recording.onCancelRecording() } else { leave() }
    }

    // MARK: Return

    /// The latest paste went nowhere, and the box says why.
    private var isFailed: Bool { if case .failed? = note { true } else { false } }

    private func copyAll() {
        mac.clipboard.clearContents()
        guard mac.clipboard.setString(finished.string, forType: .string) else {
            return open(keyboard: true, noting: .plain("Couldn’t copy. Select the text and press ⌘C."))
        }
        leave()
    }

    /// Pastes the words, once they are all here.
    func commit(later: Bool = false) {
        guard recording == nil else {
            isCommitting = true
            return onFinishRecording()
        }
        let words = finished.string, copies = !mac.canPaste()
        guard words.contains(where: { !$0.isWhitespace }) else { return leave() }

        let folder = folder()
        if !skipsSaving, saves(now: folder), let folder {
            if later { for take in takes.indices { takes[take].row.later = true } }
            do {
                try save(to: folder)
            } catch {
                skipsSaving = true
                return open(keyboard: true, noting: .plain("Couldn’t save this dictation. Press Return to \(copies ? "copy" : "paste") it without saving."))
            }
        }
        if copies { return copyAll() }
        leave { [self, app, opened] in
            Self.pastes = Task { [last = Self.pastes] in
                await last?.value
                await paste(words, into: app, askedSince: opened)
            }
        }
    }

    /// Why the words can't be pasted now. After a change of app, the next Return is for the one in front.
    private func obstacle(to app: NSRunningApplication?) -> EditBoxView.Note? {
        let front = mac.frontApp()
        guard let app, front?.processIdentifier == app.processIdentifier else {
            self.app = front
            return .failed("\(app?.localizedName ?? "The app") is no longer in front.", "Press Return to paste into \(front?.localizedName ?? "this app").")
        }
        return mac.isSecure() ? .failed("A password field is blocking paste.", "Leave it and press Return, or copy your text.") : nil
    }

    private func paste(_ words: String, into app: NSRunningApplication?, askedSince asked: ContinuousClock.Instant) async {
        // The app gets the keyboard back a moment after the box lets go of it.
        try? await Task.sleep(for: .milliseconds(60))
        // Reopening the box takes its Return back.
        guard opened == asked else { return }
        if let obstacle = obstacle(to: app) { return open(keyboard: true, noting: obstacle) }

        let offer = PasteOffer(words, on: mac.clipboard)
        // Putting aside what was on the clipboard can take long enough to switch apps.
        if let obstacle = obstacle(to: app) {
            offer.withdraw()
            return open(keyboard: true, noting: obstacle)
        }
        guard let app, mac.pressPaste(app.processIdentifier) else {
            offer.withdraw()
            return open(keyboard: true, noting: .failed("Couldn’t paste.", "Copy your text or enable automatic paste in LocalFlow settings."))
        }
        if await offer.isTaken(within: .seconds(3)) {
            if opened == asked {
                pasted = (app.localizedName ?? "the app", .now)
                onLanded()
            }
            // An app can ask more than once, and a clipboard manager may have asked before it.
            try? await Task.sleep(for: .seconds(2))
        }

        // The box comes back only once its words can't land any more.
        offer.withdraw()
        guard !offer.isTaken, opened == asked else { return }
        open(keyboard: false, noting: .failed("Nothing took your text.", "Click where it belongs, come back and press Return."))
    }

    private nonisolated static func pressPaste(in app: pid_t) -> Bool {
        guard CGPreflightPostEventAccess(), let source = CGEventSource(stateID: .privateState) else { return false }
        let keys: [(CGKeyCode, Bool)] = [(55, true), (9, true), (9, false), (55, false)]
        let events = keys.compactMap { CGEvent(keyboardEventSource: source, virtualKey: $0, keyDown: $1) }
        guard events.count == keys.count else { return false }
        for (index, event) in events.enumerated() {
            event.flags = index == events.count - 1 ? [] : .maskCommand
            event.postToPid(app)
        }
        return true
    }

    // MARK: Saving

    /// The saved rows, each with the words that now stand for its recording and what became of its doubts.
    private var rows: [SavedDictation] {
        let finished = finished, unanswered = unanswered, isBlank = CharacterSet.whitespacesAndNewlines.contains
        var words = Array(repeating: "", count: takes.count), counts = Array(repeating: 0, count: takes.count)
        var put: [Choice: (words: String, start: Int, end: Int)] = [:], take = 0
        finished.enumerateAttributes(in: NSRange(location: 0, length: finished.length)) { values, range, _ in
            let choice = values[.choice] as? Choice
            take = choice?.take ?? (values[.origin] as? Origin)?.take ?? take
            // A box can be typed in after its only recording was cancelled.
            guard takes.indices.contains(take) else { return }

            var part = (finished.string as NSString).substring(with: range)
            // Spaces between two recordings belong to neither.
            if takes.count > 1, counts[take] == 0 { part = String(part.unicodeScalars.drop(while: isBlank)) }
            let start = counts[take]
            counts[take] += part.unicodeScalars.count
            words[take] += part
            if let choice { put[choice] = ((put[choice]?.words ?? "") + part, put[choice]?.start ?? start, counts[take]) }
        }

        let open = (ContinuousClock.now - opened) / .seconds(1)
        return zip(takes, words).map { take, words in
            var row = take.row
            row.after = takes.count > 1 ? words.trimmingCharacters(in: .whitespacesAndNewlines) : words
            row.changes = Change.between(row.wrote, row.after)
            row.open = (open * 10).rounded() / 10
            row.doubts = take.choices?.map { choice in
                var doubt = choice.doubt
                if let (words, start, end) = put[choice] {
                    doubt.pasted = words.trimmingCharacters(in: .whitespacesAndNewlines)
                    // With nothing between them, the pieces are as long as the stretch they cover.
                    if !doubt.pasted.isEmpty, start + words.unicodeScalars.count == end {
                        doubt.pastedAt = start + words.unicodeScalars.prefix(while: isBlank).count
                    }
                }
                if unanswered.contains(where: { $0 === choice }) {
                    doubt.outcome = .unchecked
                } else if let answer = answers[choice], doubt.asked[answer.side] == doubt.pasted {
                    doubt.outcome = answer.by
                } else {
                    doubt.outcome = .typed
                }
                return doubt
            }
            return row
        }
    }

    private func save(to folder: URL) throws {
        saves += 1
        let save = saves
        for (index, row) in rows.enumerated() where takes[index].deletions == Self.deletions {
            let take = takes[index]
            try row.save(take.audio.samples, to: folder)
            saved[index] = row
            Task {
                if row.recordings.count == 1, row.missingRecording == nil, let second = await take.second?.value, save == saves {
                    addToSaved(index) {
                        try? $0.add(second, besides: take.audio, to: folder)
                        takes[index].row = $0
                    }
                }
                // Meanwhile the words may have been corrected again.
                if row.changes.contains(where: { $0.kind != .spelling }) {
                    var weighed = row
                    await weighed.weigh(take.audio.samples, with: score)
                    if save == saves, weighed.changes != row.changes { addToSaved(index) { $0.changes = weighed.changes } }
                }
            }
        }
    }

    /// Writes a saved row again, unless saving was turned off or the recording deleted since.
    private func addToSaved(_ take: Int, _ answer: (inout SavedDictation) -> Void) {
        guard var row = saved[take], takes[take].deletions == Self.deletions, let folder = folder(),
              FileManager.default.fileExists(atPath: folder.appending(path: row.recordings[0].audio).path) else { return }
        answer(&row)
        saved[take] = row
        try? row.save(takes[take].audio.samples, to: folder)
    }

    // MARK: Beads

    /// Puts a bead on the string for each word of the recordings, and of the draft while someone speaks.
    private func thread(_ draft: String = "") {
        var beats: [BeadString.Beat] = [], start = 0.0
        for (index, take) in takes.enumerated() {
            let choices = take.choices ?? [], words = take.words
            // The words of one choice share a bead.
            var groups: [(words: Range<Int>, choice: Choice?)] = []
            for (word, spot) in words.enumerated() {
                let choice = choices.first { NSIntersectionRange($0.place, spot.place).length > 0 }
                if let choice, let last = groups.last, last.choice === choice {
                    groups[groups.count - 1].words = last.words.lowerBound..<word + 1
                } else {
                    groups.append((word..<word + 1, choice))
                }
            }
            for choice in choices where choice.place.length == 0 {
                let next = words.firstIndex { $0.place.location >= choice.place.location } ?? words.count
                groups.insert((next..<next, choice), at: groups.firstIndex { $0.words.lowerBound >= next } ?? groups.count)
            }

            func time(_ sample: Int) -> Double { start + Double(sample) / Double(sampleRate) }
            for (words: group, choice: choice) in groups {
                let before = group.lowerBound > 0 ? words[group.lowerBound - 1].sound.upperBound : 0
                let said = group.isEmpty ? "" : (take.row.wrote as NSString).substring(with: NSUnionRange(words[group.lowerBound].place, words[group.upperBound - 1].place))
                beats.append(.init(id: Origin(take: index, word: group.isEmpty ? -1 - group.lowerBound : group.lowerBound),
                                   letters: said.count { $0.isLetter || $0.isNumber },
                                   at: time(group.isEmpty ? before : words[group.lowerBound].sound.lowerBound),
                                   end: time(group.isEmpty ? before : words[group.upperBound - 1].sound.upperBound),
                                   closes: said.last.map(".,:;?!".contains) == true, choice: choice))
            }
            start = time(take.audio.samples.count)
        }

        // Words of a draft were said about when they arrive.
        let known = view.string.beats.filter { $0.id.take == takes.count }
        for (index, word) in draft.split(whereSeparator: \.isWhitespace).enumerated() {
            let now = start + CACurrentMediaTime() - (recording?.began ?? 0), length = 0.1 + 0.06 * Double(word.count)
            let at = known.indices.contains(index) ? known[index].at : max(beats.last?.end ?? 0, now - length)
            beats.append(.init(id: Origin(take: takes.count, word: index), letters: word.count { $0.isLetter || $0.isNumber }, at: at, end: at + length,
                               closes: word.last.map(".,:;?!".contains) == true, choice: nil))
        }
        view.string.beats = beats
    }

    /// Where the words of these beads stand now. Words that are gone leave an empty place.
    private func place(of beads: Range<Int>) -> NSRange {
        let storage = text.textStorage!, string = storage.string as NSString, beats = view.string.beats
        var places: [Origin: NSRange] = [:]
        storage.enumerateAttribute(.origin, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let origin = value as? Origin else { return }
            places[origin] = places[origin].map { NSUnionRange($0, range) } ?? range
        }

        var place: NSRange?, gap = 0
        for beat in 0..<beads.upperBound {
            var words: NSRange?
            if let choice = beats[beat].choice {
                words = self.place(of: choice) ?? storage.answered.filter { $0.choice === choice }.map(\.range).reduce(nil) { $0.map { [range = $1] in NSUnionRange($0, range) } ?? $1 }
            } else if let whole = places[beats[beat].id] {
                // What was typed after a word belongs with it, but was never said.
                let end = string.rangeOfCharacter(from: .whitespacesAndNewlines, range: whole)
                words = end.location == NSNotFound ? whole : NSRange(location: whole.location, length: end.location - whole.location)
            }
            if let words { gap = NSMaxRange(words) }
            guard beads.contains(beat), let words, words.length > 0 else { continue }
            place = place.map { NSUnionRange($0, words) } ?? words
        }
        return place ?? NSRange(location: gap, length: 0)
    }

    /// Lights the words under the pointer and the one being played.
    private func light() {
        var lights: [(range: NSRange, isTile: Bool)] = []
        if let (beads, phrase, isDue) = view.string.pointed {
            let words = place(of: beads)
            if let phrase { lights.append((place(of: phrase), false)) }
            if beads.count == 1 { lights.append((words, true)) }
            if isDue { reveal(words) }
        }
        if let playhead { lights.append((place(of: playhead..<playhead + 1), true)) }
        if !lights.isEmpty || !text.lights.isEmpty { text.lights = lights }
    }

    // MARK: Listening back

    /// Word times are estimates, so playing starts early and ends late.
    private static let slack = 0.5

    private func play() {
        if player?.isPlaying == true {
            player?.stop()
            refresh()
        } else if let clip {
            play(from: clip.lowerBound, to: clip.upperBound)
        }
    }

    private func play(from start: Double, to end: Double = .infinity) {
        let samples = takes.flatMap(\.audio.samples), first = max(0, Int(start * Double(sampleRate)))
        let last = Int(min(end * Double(sampleRate), Double(samples.count)))
        guard first < last else { return }
        player = try? AVAudioPlayer(data: wav(Array(samples[first..<last])))
        player?.delegate = self
        player?.play()
        playsFrom = Double(first) / Double(sampleRate)
        refresh()
        view.string.run()
    }

    private var playhead: Int? {
        guard let player, player.isPlaying else { return nil }
        let now = playsFrom + player.currentTime, beats = view.string.beats
        return beats.isEmpty ? nil : beats.lastIndex { $0.at <= now } ?? 0
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { MainActor.assumeIsolated { self.refresh() } }
    }

    /// When the live choice was said, with a word on either side, or everything from the caret on, or all of it when the caret is at the end.
    var clip: ClosedRange<Double>? {
        let beats = view.string.beats
        guard recording == nil, let end = beats.last?.end else { return nil }
        if let asking, text.arrowsAnswer, let bead = beats.firstIndex(where: { $0.choice === asking }) {
            return beats[max(0, bead - 1)].at - Self.slack...beats[min(bead + 1, beats.count - 1)].end + Self.slack
        }

        let storage = text.textStorage!, cursor = text.selectedRange().location
        guard cursor < storage.length, let origin = storage.attribute(.origin, at: cursor, effectiveRange: nil) as? Origin,
              let bead = beats.lastIndex(where: { $0.id.take == origin.take && 0...max(0, origin.word) ~= $0.id.word }) else { return 0...end + Self.slack }
        return beats[bead].at - Self.slack...end + Self.slack
    }
}
