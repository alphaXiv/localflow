import Foundation

actor Recognizer {
    typealias Partial = @MainActor @Sendable (String) async -> Void

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(contents: URL, models: URL) {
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

    func start() async throws {
        try process.run()
        guard try await reply().ready == true else { throw CocoaError(.executableLoad) }
    }

    func interruptDraft(discard: Bool = false) {
        try? input.fileHandleForWriting.write(contentsOf: [UInt8(ascii: discard ? "X" : "S")])
    }

    enum Pass: String {
        case first = "D", continuation = "C", final = "F"
    }

    func transcribe(_ samples: [Float], pass: Pass = .final, partial: Partial? = nil) async throws
        -> (text: String, consumed: Int) {
        let data = samples.withUnsafeBytes { Data($0) }
        var length = UInt32(data.count).littleEndian
        let writer = input.fileHandleForWriting
        var header = Data(pass.rawValue.utf8)
        withUnsafeBytes(of: &length) { header.append(contentsOf: $0) }
        try writer.write(contentsOf: header)
        try writer.write(contentsOf: data)

        let result = try await reply(partial: partial)
        let consumed = result.consumed ?? 0
        guard let text = result.text, (0...samples.count).contains(consumed) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (text, consumed)
    }

    private struct Reply: Decodable {
        let ready: Bool?
        let partial: String?
        let text: String?
        let consumed: Int?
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
    private var visible = ""
    private(set) var offset = 0

    private func joining(_ words: String) -> String {
        [prefix, words].filter { !$0.isEmpty }.joined(separator: " ")
    }

    func finish(_ samples: [Float], using engine: Recognizer, partial: Recognizer.Partial? = nil) async throws -> String {
        guard samples.count > offset else { return prefix }
        let tail = try await engine.transcribe(Array(samples.dropFirst(offset)), partial: partial)
        return joining(tail.text)
    }

    mutating func append(_ words: String, consumed: Int = 0, partial: Bool = false) -> String? {
        let next = joining(words)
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
