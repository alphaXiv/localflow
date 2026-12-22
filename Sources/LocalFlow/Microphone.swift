import AVFoundation

/// Session changes and sample delivery share one serial queue, including across rapid restarts.
final class Microphone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let mainQueue = DispatchQueue(label: "org.alphaxiv.localflow.microphone", qos: .userInitiated)
    /// A phone can take seconds to connect, and the main microphone must not wait for it.
    static let secondQueue = DispatchQueue(label: "org.alphaxiv.localflow.second-microphone", qos: .userInitiated)
    /// This Mac's own microphone, or nil if it has none.
    static var builtIn: String? { AVCaptureDevice(uniqueID: "BuiltInMicrophoneDevice")?.uniqueID }

    struct Audio: Sendable {
        var name = ""
        var samples: [Float] = []
        /// When the first sample was heard and the last one ended, on the Mac's own clock.
        var start = CMTime.invalid, end = CMTime.invalid
        /// When the key that asked for it went down, on the same clock.
        var pressed = CMTime.invalid
        /// The raw `AVCaptureDevice.MicrophoneMode` in use.
        var mode: Int?

        /// Longer than the samples if some were lost.
        var seconds: Double? {
            let seconds = (end - start).seconds
            return seconds.isFinite ? seconds : nil
        }

        /// How long after the key the first sound came. A microphone sends zeros until it is awake.
        var soundAfter: Double? {
            guard let first = samples.firstIndex(where: { $0 != 0 }) else { return nil }
            let seconds = (start - pressed).seconds + Double(first) / Double(sampleRate)
            return seconds.isFinite ? seconds : nil
        }

        /// Whether 40 ms are louder than −55 dBFS. A click is shorter, and a muted microphone is quieter.
        var hasSound: Bool {
            let block = sampleRate / 50
            let loud = stride(from: 0, through: samples.count - block, by: block).lazy.filter { start in
                samples[start..<start + block].reduce(0) { $0 + $1 * $1 } / Float(block) > 3.16e-6
            }
            return Array(loud.prefix(2)).count == 2
        }

        enum Problem: String, Codable { case nothingArrived = "nothing arrived", silent, noSharedClock = "no shared clock" }

        /// Why this can't be kept beside the main recording, or nil if it can.
        func problem(beside main: Audio) -> Problem? {
            samples.isEmpty ? .nothingArrived : !hasSound ? .silent : (start - main.start).isNumeric ? nil : .noSharedClock
        }
    }

    private let queue: DispatchQueue
    private var starting: DispatchWorkItem?
    var session: AVCaptureSession?
    private var audio = Audio()

    enum Event { case starting(String, isWireless: Bool), level(CGFloat, Int), unavailable, disconnected }
    private let report: @MainActor @Sendable (Microphone, Event) -> Void

    init(on queue: DispatchQueue = Microphone.mainQueue, report: @escaping @MainActor @Sendable (Microphone, Event) -> Void) {
        self.queue = queue
        self.report = report
    }

    func start(uid: String, pressed: CMTime = .invalid) {
        let starting = DispatchWorkItem { [self] in
            let device = uid.isEmpty ? AVCaptureDevice.default(for: .audio) : AVCaptureDevice(uniqueID: uid)
            guard let device, device.hasMediaType(.audio), device.isConnected,
                  let input = try? AVCaptureDeviceInput(device: device) else {
                Task { @MainActor in report(self, .unavailable) }
                return
            }

            audio.name = device.localizedName
            audio.pressed = pressed
            let capture = AVCaptureSession()
            let output = AVCaptureAudioDataOutput()
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            output.setSampleBufferDelegate(self, queue: queue)
            guard capture.canAddInput(input), capture.canAddOutput(output) else {
                Task { @MainActor in report(self, .unavailable) }
                return
            }
            capture.addInput(input)
            capture.addOutput(output)
            session = capture

            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(disconnected), name: AVCaptureDevice.wasDisconnectedNotification, object: device)
            center.addObserver(self, selector: #selector(disconnected), name: AVCaptureSession.runtimeErrorNotification, object: capture)
            let wireless = [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeContinuityCaptureWireless]
            let isWireless = wireless.contains(UInt32(bitPattern: device.transportType))
            // A wireless one takes a while to come on, and a second microphone needn't wait for that.
            Task { @MainActor [uid = device.uniqueID] in report(self, .starting(uid, isWireless: isWireless)) }
            capture.startRunning()
            audio.mode = AVCaptureDevice.activeMicrophoneMode.rawValue
        }
        self.starting = starting
        queue.async(execute: starting)
    }

    @objc private func disconnected() {
        Task { @MainActor in report(self, .disconnected) }
    }

    func preview(from offset: Int) async -> [Float] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: Array(audio.samples.dropFirst(offset)))
            }
        }
    }

    /// Keeps listening for `tail` seconds, because the last word can still be on its way.
    func stop(after tail: TimeInterval = 0, _ completion: (@MainActor @Sendable (Audio) -> Void)? = nil) {
        // Behind a microphone that is slow to connect, this one may not have had its turn. Now it needs none.
        starting?.cancel()
        starting = nil
        queue.asyncAfter(deadline: .now() + tail) { [self] in
            NotificationCenter.default.removeObserver(self)
            if let completion {
                Task { @MainActor [audio] in completion(audio) }
            }
            session?.stopRunning()
            session = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let session else { return }
        do {
            try sampleBuffer.withAudioBufferList { buffers, _ in
                let block = UnsafeBufferPointer<Float>(buffers[0])
                guard !block.isEmpty else { return }
                let start = sampleBuffer.presentationTimeStamp, clock = session.synchronizationClock
                if audio.samples.isEmpty { audio.start = clock?.convertTime(start, to: CMClock.hostTimeClock) ?? .invalid }
                audio.end = clock?.convertTime(start + sampleBuffer.duration, to: CMClock.hostTimeClock) ?? .invalid
                audio.samples.append(contentsOf: block)
                let rms = sqrt(block.reduce(Float.zero) { $0 + $1 * $1 } / Float(block.count))
                let level = CGFloat(min(1, max(0, (20 * log10(max(rms, 0.00001)) + 56) / 45)))
                Task { @MainActor [count = audio.samples.count] in report(self, .level(level, count)) }
            }
        } catch {
            disconnected()
        }
    }
}
