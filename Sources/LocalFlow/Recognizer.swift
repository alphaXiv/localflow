import Foundation

actor Recognizer {
    typealias Partial = @MainActor @Sendable (String) async -> Void

    /// A stretch of the recording and the scored choices for its words. Whisper hears them only when they differ.
    struct Phrase: Codable {
        struct Candidate: Codable { let text: String, qwen: Double, whisper: Double? }
        let samples: Int
        let text: String
        let candidates: [Candidate]
        /// What each listener wrote by itself, once there was time to ask.
        var heard: [String: String]?
    }

    /// What the listeners wrote for one phrase, and where that or a close candidate differs from the phrase.
    struct SecondOpinion {
        struct Doubt: Decodable {
            /// In Unicode code points of the phrase. Where words are missing, both are the same.
            let start, end: Int
            var readings: [Reading]
        }
        let heard: [String: String]
        var doubts: [Doubt]
    }

    /// Other words for one place, and who heard them. The gap says how much less likely Qwen finds them than the phrase.
    struct Reading: Codable {
        var text: String
        let who: [String]
        let gap: Double?
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    /// How long the engine may take beyond the length of a recording.
    private let patience: Duration

    init(contents: URL, models: URL, patience: Duration = .seconds(30)) {
        self.patience = patience
        process.qualityOfService = .userInitiated
        process.executableURL = contents.appending(path: "Resources/Python/bin/python3")
        process.arguments = ["-I", "-B", contents.appending(path: "Resources/recognize.py").path, models.path]
        process.environment = [
            "HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin",
            "HF_HUB_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1", "TOKENIZERS_PARALLELISM": "false",
            "TMPDIR": NSTemporaryDirectory()
        ]
        process.currentDirectoryURL = contents
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    /// Loading the models can take minutes on a busy Mac.
    func start(within limit: Duration = .seconds(180)) async throws {
        try process.run()
        let deadline = deadline(after: limit)
        defer { deadline.cancel() }
        guard try await reply().ready == true else { throw CocoaError(.executableLoad) }
    }

    func interruptDraft(discard: Bool = false) {
        try? input.fileHandleForWriting.write(contentsOf: [UInt8(ascii: discard ? "X" : "S")])
    }

    enum Pass: String {
        case first = "D", continuation = "C", final = "F"
    }

    private func send(_ block: Data, as mode: String = "") throws {
        var length = UInt32(block.count).littleEndian
        let writer = input.fileHandleForWriting
        var header = Data(mode.utf8)
        withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }
        try writer.write(contentsOf: header)
        try writer.write(contentsOf: block)
    }

    /// Stops an engine that doesn't answer in time. Its pipes then close, which ends the request, even one still being written.
    private func deadline(after limit: Duration) -> Task<Void, any Error> {
        Task.detached { [process] in
            // This clock stops while the Mac sleeps.
            try await Task.sleep(for: limit, clock: .suspending)
            kill(process.processIdentifier, SIGKILL)
        }
    }

    func transcribe(_ samples: [Float], pass: Pass = .final, partial: Partial? = nil) async throws
        -> (text: String, joint: String?, consumed: Int, phrases: [Phrase]) {
        let deadline = deadline(after: patience + .seconds(Double(samples.count) / Double(sampleRate)))
        defer { deadline.cancel() }
        try send(samples.withUnsafeBytes { Data($0) }, as: pass.rawValue)

        let result = try await reply(partial: partial)
        let consumed = result.consumed ?? 0
        guard let text = result.text, (0...samples.count).contains(consumed) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (text, result.joint, consumed, result.phrases ?? [])
    }

    /// How well each text fits up to 30 seconds of speech. Higher is better.
    func score(_ samples: [Float], against texts: [String]) async throws -> [Double] {
        let deadline = deadline(after: patience + .seconds(Double(samples.count) / Double(sampleRate)))
        defer { deadline.cancel() }
        try send(samples.withUnsafeBytes { Data($0) }, as: "W")
        try send(JSONEncoder().encode(texts))
        guard let scores = try await reply().scores, scores.count == texts.count else { throw CocoaError(.fileReadCorruptFile) }
        return scores
    }

    /// Lets every listener write the phrase by itself. Nil when `interruptDraft` came first.
    func secondOpinion(on phrase: Phrase, in samples: [Float]) async throws -> SecondOpinion? {
        let deadline = deadline(after: patience + .seconds(Double(samples.count) / Double(sampleRate)))
        defer { deadline.cancel() }
        try send(samples.withUnsafeBytes { Data($0) }, as: "T")
        try send(JSONEncoder().encode(phrase))
        let result = try await reply()
        return result.interrupted == true ? nil : SecondOpinion(heard: result.heard ?? [:], doubts: result.doubts ?? [])
    }

    private struct Reply: Decodable {
        let ready: Bool?
        let partial: String?
        let text: String?
        /// The mark that belongs between the last phrase and this one. Nil leaves what is there.
        let joint: String?
        let consumed: Int?
        let phrases: [Phrase]?
        let scores: [Double]?
        let heard: [String: String]?
        let doubts: [SecondOpinion.Doubt]?
        let interrupted: Bool?
    }

    private func reply(partial: Partial? = nil) async throws -> Reply {
        for try await line in output.fileHandleForReading.bytes.lines {
            let response = try JSONDecoder().decode(Reply.self, from: Data(line.utf8))
            guard let words = response.partial else { return response }
            await partial?(words)
        }
        throw CocoaError(.fileReadUnknown)
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }
}

struct RollingPreview {
    private var prefix = ""
    private(set) var visible = ""
    private(set) var offset = 0

    private func joining(_ words: String, by joint: String? = nil) -> String {
        guard !prefix.isEmpty, !words.isEmpty else { return prefix + words }
        guard let joint else { return prefix + " " + words }
        let marks = prefix.reversed().prefix { ".,?!;:…".contains($0) }
        return prefix.dropLast(marks.count) + joint + " " + words
    }

    func finish(_ samples: [Float], using engine: Recognizer, partial: Recognizer.Partial? = nil) async throws
        -> (text: String, phrases: [Recognizer.Phrase]) {
        guard samples.count > offset else { return (prefix, []) }
        let tail = try await engine.transcribe(Array(samples.dropFirst(offset)), partial: partial)
        return (joining(tail.text, by: tail.joint), tail.phrases)
    }

    mutating func append(_ words: String, joint: String? = nil, consumed: Int = 0, partial: Bool = false) -> String? {
        let next = joining(words, by: joint)
        if consumed > 0 {
            offset += consumed
            prefix = next
        }

        // A new decode starts at the phrase boundary. Don't erase words while it catches up.
        if (partial || consumed > 0) && next.utf16.count <= visible.utf16.count { return nil }
        guard !words.isEmpty, next != visible else { return nil }
        visible = next
        return next
    }
}
