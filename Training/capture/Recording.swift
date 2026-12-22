import AVFoundation

// The tap runs on AVAudio's queue and must not inherit the UI's main-actor isolation.
func installMicrophoneTap(on node: AVAudioNode, receive: @escaping @MainActor @Sendable ([Float]) -> Void) throws {
    let format = node.outputFormat(forBus: 0)
    guard format.channelCount > 0, format.sampleRate > 0,
          let target = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1),
          let converter = AVAudioConverter(from: format, to: target)
    else { throw CocoaError(.featureUnsupported) }

    node.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, _ in
        let samples = resample(buffer, with: converter)
        DispatchQueue.main.async { receive(samples) }
    }
}

// Reuse the converter so its filter state spans consecutive buffers.
private func resample(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter) -> [Float] {
    let ratio = converter.outputFormat.sampleRate / buffer.format.sampleRate
    let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
    guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return [] }

    var supplied = false
    converter.convert(to: output, error: nil) { _, status in
        if supplied {
            status.pointee = .noDataNow
            return nil
        }
        supplied = true
        status.pointee = .haveData
        return buffer
    }

    guard let channel = output.floatChannelData?[0] else { return [] }
    return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
}

struct Session {
    let directory: URL
    private let session = UUID()

    func save(audio: Data, text: String) throws {
        let id = UUID().uuidString
        let path = "audio/\(id).wav"
        let row = ["id": id, "audio": path, "text": text, "session": session.uuidString]
        let file = directory.appending(path: path)
        let manifest = directory.appending(path: "manifest.jsonl")
        let files = FileManager.default
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)

        var data = files.fileExists(atPath: manifest.path) ? try Data(contentsOf: manifest) : Data()
        if !data.isEmpty && data.last != 10 { data.append(10) }
        data.append(try JSONEncoder().encode(row))
        data.append(10)

        try audio.write(to: file, options: .withoutOverwriting)
        do {
            try data.write(to: manifest, options: .atomic)
        } catch {
            try? files.removeItem(at: file)
            throw error
        }
    }
}
