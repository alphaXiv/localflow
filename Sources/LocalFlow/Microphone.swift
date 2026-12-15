import AVFoundation

// Session changes and sample delivery share one serial queue, including across rapid restarts.
final class Microphone: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let queue = DispatchQueue(label: "org.alphaxiv.localflow.microphone", qos: .userInitiated)
    private var session: AVCaptureSession?
    private var samples: [Float] = []

    enum Event { case level(CGFloat, Int), unavailable, disconnected }
    private let report: @MainActor @Sendable (Microphone, Event) -> Void

    init(report: @escaping @MainActor @Sendable (Microphone, Event) -> Void) {
        self.report = report
    }

    func start(uid: String) {
        Self.queue.async { [self] in
            let device = uid.isEmpty ? AVCaptureDevice.default(for: .audio) : AVCaptureDevice(uniqueID: uid)
            guard let device, device.hasMediaType(.audio), device.isConnected,
                  let input = try? AVCaptureDeviceInput(device: device) else {
                Task { @MainActor in report(self, .unavailable) }
                return
            }

            let capture = AVCaptureSession()
            let output = AVCaptureAudioDataOutput()
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            output.setSampleBufferDelegate(self, queue: Self.queue)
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
            capture.startRunning()
        }
    }

    @objc private func disconnected() {
        Task { @MainActor in report(self, .disconnected) }
    }

    func preview(from offset: Int) async -> [Float] {
        await withCheckedContinuation { continuation in
            Self.queue.async { [self] in
                continuation.resume(returning: Array(samples.dropFirst(offset)))
            }
        }
    }

    func stop(_ completion: (@MainActor @Sendable ([Float]) -> Void)? = nil) {
        Self.queue.async { [self] in
            NotificationCenter.default.removeObserver(self)
            if let completion {
                Task { @MainActor [samples] in completion(samples) }
            }
            session?.stopRunning()
            session = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        dispatchPrecondition(condition: .onQueue(Self.queue))
        guard session != nil else { return }
        do {
            try sampleBuffer.withAudioBufferList { buffers, _ in
                let block = UnsafeBufferPointer<Float>(buffers[0])
                guard !block.isEmpty else { return }
                samples.append(contentsOf: block)
                let rms = sqrt(block.reduce(Float.zero) { $0 + $1 * $1 } / Float(block.count))
                let level = CGFloat(min(1, max(0, (20 * log10(max(rms, 0.00001)) + 56) / 45)))
                Task { @MainActor [count = samples.count] in report(self, .level(level, count)) }
            }
        } catch {
            disconnected()
        }
    }
}
