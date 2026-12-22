import CoreMedia
import Foundation

/// One line of `dictations.jsonl`. A later line with the same `id` replaces it.
///
/// Words left alone are not known to be right, so a row stays `unchecked` until someone has listened to it.
struct SavedDictation: Codable, Sendable {
    /// How well each text fits a recording, or nil if nobody could say.
    typealias Score = @MainActor @Sendable ([Float], [String]) async -> [Double]?

    struct Recording: Codable {
        let audio, microphone: String
        /// How long after the first recording this one starts.
        var startOffsetSeconds: Double?
        /// How long the Mac's clock says it lasted.
        let hostDurationSeconds: Double?
    }

    struct MissingRecording: Codable { let microphone: String, why: Microphone.Audio.Problem }

    static let folder = URL.homeDirectory.appending(path: "LocalFlowData/dictations")

    let id: UUID
    /// Shared by the recordings that were checked in one box.
    let box: UUID
    let at: Date
    let app: String?
    /// The app's `CFBundleVersion`. Rows from build 21 or earlier have none.
    private(set) var build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    /// The raw `AVCaptureDevice.MicrophoneMode` of the first recording.
    let microphoneMode: Int?
    private(set) var recordings: [Recording]
    /// A second microphone that was on but gave nothing to keep.
    private(set) var missingRecording: MissingRecording?
    var phrases: [Recognizer.Phrase]
    let wrote: String
    /// Everything that was said, with its “um”s, repeats and restarts. Nil until a model can write those too.
    var said: String?
    /// The same words as they were pasted.
    var after = ""
    var changes: [Change] = []
    /// The places that were pointed out. Nil when the box closed before any could be shown.
    var doubts: [Doubt]?
    /// Pasted with a mark to listen to it later.
    var later: Bool?
    /// How many seconds the finished words stayed open to be checked.
    var open = 0.0
    var review = "unchecked"

    init(box: UUID, at: Date, app: String?, audio: Microphone.Audio, phrases: [Recognizer.Phrase], wrote: String) {
        id = UUID()
        self.box = box
        self.at = at
        self.app = app
        microphoneMode = audio.mode
        recordings = [Recording(audio: "audio/\(id).wav", microphone: audio.name, hostDurationSeconds: audio.seconds)]
        self.phrases = phrases
        self.wrote = wrote
    }

    /// Where each phrase is in `wrote`, and which samples it was heard in.
    ///
    /// The settings and the list of words change capitals, spacing and punctuation, so phrases are found by their letters.
    var spans: [(words: Range<String.Index>, samples: Range<Int>)] {
        var spans: [(Range<String.Index>, Range<Int>)] = []
        var text = wrote.startIndex, sound = 0
        for phrase in phrases {
            defer { sound += phrase.samples }
            var letters = phrase.text.count(where: Self.counts)
            guard letters > 0, let start = wrote[text...].firstIndex(where: { !$0.isWhitespace }) else { continue }
            var end = start
            while end < wrote.endIndex, letters > 0 || !(Self.counts(wrote[end]) || wrote[end].isWhitespace) {
                if Self.counts(wrote[end]) { letters -= 1 }
                wrote.formIndex(after: &end)
            }
            spans.append((start..<end, sound..<(sound + phrase.samples)))
            text = end
        }
        return spans
    }

    private static func counts(_ character: Character) -> Bool { character.isLetter || character.isNumber }

    /// Each word of `wrote` in UTF-16, and roughly when it was said. The engine gives no word times, so the words of
    /// a phrase share its speech by their letters.
    func words(in samples: [Float]) -> [(place: NSRange, sound: Range<Int>)] {
        spans.flatMap { span in
            let speech = Self.speech(in: samples[span.samples.clamped(to: samples.indices)])
            let whole = Double(wrote[span.words].count(where: Self.counts))
            var letters = 0.0
            return wrote[span.words].split(whereSeparator: \.isWhitespace).compactMap { word -> (place: NSRange, sound: Range<Int>)? in
                let own = Double(word.count(where: Self.counts))
                guard own > 0 else { return nil }
                defer { letters += own }
                return (NSRange(word.startIndex..<word.endIndex, in: wrote), speech(letters / whole, (letters + own) / whole))
            }
        }
    }

    /// The samples between two shares of the speech. Words only pass while someone is talking.
    private static func speech(in samples: ArraySlice<Float>) -> (Double, Double) -> Range<Int> {
        let frame = sampleRate / 50
        let power = stride(from: samples.startIndex, to: samples.endIndex, by: frame).map { start in
            samples[start..<min(start + frame, samples.endIndex)].reduce(Float(0)) { $0 + $1 * $1 }
        }
        let floor = (power.max() ?? 0) / 300
        let spoken = power.indices.filter { power[$0] > floor }
        return { start, end in
            guard let last = spoken.indices.last else { return samples.startIndex..<samples.startIndex }
            let first = min(Int(start * Double(spoken.count)), last), final = min(max(first, Int((end * Double(spoken.count)).rounded(.up)) - 1), last)
            return samples.startIndex + spoken[first] * frame..<min(samples.startIndex + (spoken[final] + 1) * frame, samples.endIndex)
        }
    }

    /// What to ask about the places where a listener or a close candidate heard other words, and where in `wrote`, in UTF-16.
    func questions(in opinion: Recognizer.SecondOpinion, on index: Int) -> [(doubt: Doubt, place: NSRange, guess: Int)] {
        let text = phrases[index].text, began = phrases[..<index].reduce(0) { $0 + $1.samples }
        guard let words = spans.first(where: { $0.samples.lowerBound == began })?.words else { return [] }

        func place(_ offset: Int) -> String.Index {
            let before = text[..<text.unicodeScalars.index(text.startIndex, offsetBy: offset)]
            let marks = String(before.reversed().prefix { !Self.counts($0) }.reversed())
            var letters = before.count(where: Self.counts), place = words.lowerBound
            while letters > 0, place < wrote.endIndex {
                if Self.counts(wrote[place]) { letters -= 1 }
                wrote.formIndex(after: &place)
            }
            return wrote[place...].hasPrefix(marks) ? wrote.index(place, offsetBy: marks.count) : place
        }
        return opinion.doubts.compactMap { raised in
            let start = place(raised.start), end = max(start, place(raised.end))
            // The app's words stand beside what Whisper heard, or beside the closest candidate if Whisper agrees with the app.
            guard let other = raised.readings.first(where: { $0.who.contains("whisper") })
                ?? raised.readings.min(by: { $0.gap ?? 0 < $1.gap ?? 0 }) else { return nil }

            func sound(_ word: Substring) -> String { word.lowercased().filter { Self.counts($0) || "'’".contains($0) } }
            var ours = wrote[start..<end].split(whereSeparator: \.isWhitespace), theirs = other.text.split(whereSeparator: \.isWhitespace)
            var gap = start
            while let one = ours.first, let two = theirs.first, sound(one) == sound(two) {
                gap = one.endIndex
                ours.removeFirst()
                theirs.removeFirst()
            }
            while let one = ours.last, let two = theirs.last, sound(one) == sound(two) {
                ours.removeLast()
                theirs.removeLast()
            }
            guard !ours.isEmpty || !theirs.isEmpty else { return nil }

            let place = ours.isEmpty ? gap..<gap : ours[0].startIndex..<ours[ours.count - 1].endIndex, own = String(wrote[place])
            // In the order of the alphabet, so nothing gives away what the app wrote.
            let asked = [own, theirs.joined(separator: " ")].sorted { one, two in
                two.isEmpty || !one.isEmpty && one.localizedCaseInsensitiveCompare(two) == .orderedAscending
            }
            let doubt = Doubt(at: wrote.unicodeScalars.distance(from: wrote.startIndex, to: start), shown: String(wrote[start..<end]),
                              readings: raised.readings, asked: asked)
            return (doubt, NSRange(place, in: wrote), asked[0] == own ? 0 : 1)
        }
    }

    /// Lets the recording decide between the words LocalFlow wrote and the words that replaced them.
    mutating func weigh(_ samples: [Float], with score: Score) async {
        for (index, change) in changes.enumerated() where change.kind != .spelling {
            let start = wrote.unicodeScalars.index(wrote.startIndex, offsetBy: change.at)
            let end = wrote.unicodeScalars.index(start, offsetBy: change.from.unicodeScalars.count)
            guard let (words, sound) = spans.first(where: { $0.words.lowerBound <= start && end <= $0.words.upperBound }) else { continue }

            let changed = wrote[words.lowerBound..<start] + change.to + wrote[end..<words.upperBound]
            guard !String(changed).letters.isEmpty,
                  let scores = await score(Array(samples[sound]), [String(wrote[words]), String(changed)]) else { continue }
            changes[index] = Change(at: change.at, from: change.from, to: change.to, heard: .init(wrote: scores[0], changed: scores[1]))
        }
    }

    /// Adds what another microphone recorded of the same words, or why that can't be kept. The row still has to be saved again.
    mutating func add(_ second: Microphone.Audio, besides first: Microphone.Audio, to folder: URL) throws {
        if let why = second.problem(beside: first) {
            missingRecording = MissingRecording(microphone: second.name, why: why)
            return
        }

        let recording = Recording(audio: "audio/\(id)-second.wav", microphone: second.name,
                                  startOffsetSeconds: (second.start - first.start).seconds, hostDurationSeconds: second.seconds)
        let file = folder.appending(path: recording.audio)
        try wav(second.samples).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        recordings.append(recording)
    }

    func save(_ samples: [Float], to folder: URL) throws {
        let files = FileManager.default
        let audio = folder.appending(path: recordings[0].audio), file = folder.appending(path: "dictations.jsonl")
        func keepPrivate(_ url: URL, _ permissions: Int) throws {
            try files.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }

        try files.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
        try keepPrivate(folder, 0o700)
        try keepPrivate(audio.deletingLastPathComponent(), 0o700)
        if !files.fileExists(atPath: audio.path) { try wav(samples).write(to: audio, options: .atomic) }
        if !files.fileExists(atPath: file.path) { try Data().write(to: file) }
        try keepPrivate(audio, 0o600)
        try keepPrivate(file, 0o600)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Training keeps each day together, so it has to be the day here.
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            try value.encode(date.formatted(Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: .current)))
        }
        let rows = try FileHandle(forWritingTo: file)
        defer { try? rows.close() }
        try rows.seekToEnd()
        try rows.write(contentsOf: encoder.encode(self) + [10])
    }
}

/// How much has been saved. The file only grows, so each count starts where the last one ended.
actor SavedTally {
    struct Count { let words: Int, seconds: Double }

    private struct Line: Decodable {
        struct Phrase: Decodable { let samples: Int }
        let id: UUID, after: String, phrases: [Phrase]
    }

    private var end: UInt64 = 0
    private var rows: [UUID: (words: Int, samples: Int)] = [:]

    func count(in folder: URL) -> Count? {
        guard let file = try? FileHandle(forReadingFrom: folder.appending(path: "dictations.jsonl")), let size = try? file.seekToEnd() else {
            (end, rows) = (0, [:])
            return nil
        }
        defer { try? file.close() }
        if size < end { (end, rows) = (0, [:]) }
        try? file.seek(toOffset: end)
        let added = (try? file.readToEnd()) ?? Data()
        let whole = added.lastIndex(of: 10).map { added[...$0] } ?? Data()
        end += UInt64(whole.count)
        for line in whole.split(separator: 10) {
            guard let row = try? JSONDecoder().decode(Line.self, from: line) else { continue }
            rows[row.id] = (row.after.split(whereSeparator: \.isWhitespace).count, row.phrases.reduce(0) { $0 + $1.samples })
        }
        return Count(words: rows.values.reduce(0) { $0 + $1.words },
                     seconds: Double(rows.values.reduce(0) { $0 + $1.samples }) / Double(sampleRate))
    }
}

/// A place where a listener or a close candidate heard other words, and what became of it.
struct Doubt: Codable, Sendable {
    enum Outcome: String, Codable {
        case arrow, click, typed
        /// Pasted without an answer, which says nothing about whether it is right.
        case unchecked = "not checked"
    }

    /// Where `shown` starts in the dictation, in Unicode code points. Where words are missing, `shown` is empty.
    let at: Int
    let shown: String
    let readings: [Recognizer.Reading]
    /// The two readings in the order they were offered, without the words they share. An empty one leaves the words out.
    let asked: [String]
    var pasted = ""
    /// Where `pasted` starts in `after`, in Unicode code points. Nil if nothing was pasted, or not in one piece.
    var pastedAt: Int?
    var outcome = Outcome.unchecked
}

/// One stretch of a dictation that reads differently now, and what that says about the recognizer.
struct Change: Codable, Equatable, Sendable {
    enum Kind: String, Codable { case spelling, fix, reworded, unsure }

    /// How well each version fits the recording. Higher is better.
    struct Heard: Codable, Equatable { let wrote, changed: Double }

    /// Where `from` starts in the dictation, in Unicode code points.
    let at: Int
    let from: String
    let to: String
    let kind: Kind
    let why: String
    let heard: Heard?

    init(at: Int, from: String, to: String, heard: Heard? = nil) {
        self.at = at
        self.from = from
        self.to = to
        self.heard = heard

        let old = from.letters, new = to.letters
        let alike = new.difference(from: old).count * 2 <= old.count + new.count
        let verdict = heard == nil ? "the recording was not checked" : "the recording fits the old words better"
        if old == new {
            (kind, why) = (.spelling, "only capitals, punctuation or spacing")
        } else if let heard, heard.changed > heard.wrote {
            (kind, why) = (.fix, "the recording fits the new words better")
        } else if alike {
            (kind, why) = (.unsure, "spelled alike, but \(verdict)")
        } else {
            (kind, why) = (.reworded, "spelled differently, and \(verdict)")
        }
    }

    static func between(_ wrote: String, _ after: String) -> [Change] {
        let old = Array(wrote.unicodeScalars), new = Array(after.unicodeScalars)
        let oldWords = old.split(whereSeparator: \.properties.isWhitespace)
        let newWords = new.split(whereSeparator: \.properties.isWhitespace)

        func key(_ word: ArraySlice<Unicode.Scalar>) -> String {
            let text = String(word)
            return text.letters.isEmpty ? text : String(text.letters)
        }

        var removed = Set<Int>(), inserted = Set<Int>()
        for step in newWords.map(key).difference(from: oldWords.map(key)) {
            switch step {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }

        var changes: [Change] = []
        func compare(_ from: ArraySlice<Unicode.Scalar>, _ to: ArraySlice<Unicode.Scalar>) {
            var from = from, to = to
            while let blank = from.first, blank == to.first, blank.properties.isWhitespace { from.removeFirst(); to.removeFirst() }
            while let blank = from.last, blank == to.last, blank.properties.isWhitespace { from.removeLast(); to.removeLast() }
            if from != to { changes.append(Change(at: from.startIndex, from: String(from), to: String(to))) }
        }

        var oldEnd = 0, newEnd = 0
        for (a, b) in zip(oldWords.indices.filter { !removed.contains($0) }, newWords.indices.filter { !inserted.contains($0) }) {
            compare(old[oldEnd..<oldWords[a].startIndex], new[newEnd..<newWords[b].startIndex])
            compare(oldWords[a], newWords[b])
            oldEnd = oldWords[a].endIndex
            newEnd = newWords[b].endIndex
        }
        compare(old[oldEnd...], new[newEnd...])
        return changes
    }
}

private extension String {
    init(_ scalars: ArraySlice<Unicode.Scalar>) {
        var view = UnicodeScalarView()
        view.append(contentsOf: scalars)
        self = String(view)
    }

    var letters: [Character] {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }.map(\.self)
    }
}
