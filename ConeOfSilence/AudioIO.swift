import AVFoundation

enum AudioError: LocalizedError {
    case noInput
    case converter

    var errorDescription: String? {
        switch self {
        case .noInput: return "No microphone input is available."
        case .converter: return "Couldn't create the audio converter."
        }
    }
}

/// Microphone → 10 ms 16 kHz Int16 frames (`onFrame`), and mixed peer audio → speaker.
///
/// Capture uses an AVAudioSinkNode, not installTap: a tap delivers 100–400 ms
/// buffers, while a sink node gets each hardware I/O cycle (about 5 ms here).
/// The real-time callback only copies samples into a ring; a separate
/// high-priority thread converts them and hands them on.
final class AudioIO {
    let mixer = PeerMixer()

    /// Called on the capture thread with one 10 ms frame and its level in dBFS.
    var onFrame: (([Int16], Float) -> Void)?

    static let wireFloat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Wire.sampleRate,
                                         channels: 1, interleaved: false)!
    static let wireInt16 = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Wire.sampleRate,
                                         channels: 1, interleaved: true)!

    private let engine = AVAudioEngine()
    private var sink: AVAudioSinkNode?
    private var source: AVAudioSourceNode?
    private let ring = FloatRing(capacity: 96_000)
    private let wake = DispatchSemaphore(value: 0)
    private let pipeLock = UnfairLock()
    private var pipeline: CapturePipeline?
    private var running = false
    private var configObserver: NSObjectProtocol?
    private(set) var voiceProcessing = false

    private final class CapturePipeline {
        let converter: AVAudioConverter
        let inBuf: AVAudioPCMBuffer
        let outBuf: AVAudioPCMBuffer

        init(converter: AVAudioConverter, inBuf: AVAudioPCMBuffer, outBuf: AVAudioPCMBuffer) {
            self.converter = converter
            self.inBuf = inBuf
            self.outBuf = outBuf
        }
    }

    // MARK: Session

    static func configureSession() throws {
        let s = AVAudioSession.sharedInstance()
        // .allowBluetooth = Bluetooth's two-way headset mode (HFP), which is the only
        // way to get the AirPods' microphones. .defaultToSpeaker only applies when no
        // headset is connected. .mixWithOthers lets music keep playing underneath.
        try s.setCategory(.playAndRecord, mode: .voiceChat,
                          options: [.allowBluetooth, .defaultToSpeaker, .mixWithOthers])
        try? s.setPreferredIOBufferDuration(0.005)
        try s.setActive(true)
    }

    static func routeDescription() -> (text: String, bluetoothMic: Bool) {
        let route = AVAudioSession.sharedInstance().currentRoute
        let input = route.inputs.first
        let output = route.outputs.first
        let bt = input?.portType == .bluetoothHFP
        let text = "\(input?.portName ?? "No mic") → \(output?.portName ?? "No output")"
        return (text, bt)
    }

    /// The latency iOS reports for this phone's own audio path, in ms. Bluetooth
    /// headsets add more on top that iOS doesn't always report.
    static func reportedLatencyMs() -> Double {
        let s = AVAudioSession.sharedInstance()
        return (s.inputLatency + s.outputLatency + 2 * s.ioBufferDuration) * 1000
    }

    // MARK: Lifecycle

    func start(voiceProcessing: Bool) throws {
        self.voiceProcessing = voiceProcessing
        try Self.configureSession()
        try buildAndStart()
        startCaptureThread()
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            // The route changed (e.g. AirPods connected or disconnected), so the hardware format may have changed.
            self?.restartEngine()
        }
    }

    func stop() {
        pipeLock.lock()
        running = false
        pipeline = nil
        pipeLock.unlock()
        wake.signal()
        if let o = configObserver {
            NotificationCenter.default.removeObserver(o)
            configObserver = nil
        }
        engine.stop()
        teardownNodes()
        mixer.removeAll()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func setVoiceProcessing(_ on: Bool) {
        voiceProcessing = on
        restartEngine()
    }

    func restartEngine() {
        engine.stop()
        teardownNodes()
        do {
            try? AVAudioSession.sharedInstance().setActive(true)
            try buildAndStart()
        } catch {
            NSLog("ConeOfSilence: engine restart failed: \(error)")
        }
    }

    // MARK: Graph

    private func buildAndStart() throws {
        let input = engine.inputNode
        if input.isVoiceProcessingEnabled != voiceProcessing {
            try input.setVoiceProcessingEnabled(voiceProcessing)
        }
        if voiceProcessing {
            // The app's own leveller sets the level; Apple's gain control would fight it.
            input.isVoiceProcessingAGCEnabled = false
            // Don't turn down music playing underneath more than necessary.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: true,
                                                                    duckingLevel: .min)
        }

        let hw = input.outputFormat(forBus: 0)
        guard hw.sampleRate > 0, hw.channelCount > 0 else { throw AudioError.noInput }

        // Capture: real-time callback copies channel 0 into the ring.
        let ring = self.ring
        let wake = self.wake
        let sink = AVAudioSinkNode { _, frameCount, abl -> OSStatus in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
            if let p = list.first?.mData {
                ring.write(p.assumingMemoryBound(to: Float.self), count: Int(frameCount))
                wake.signal()
            }
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: hw)
        self.sink = sink

        // Playback: a 16 kHz mono source; the main mixer resamples to the hardware rate.
        let mixer = self.mixer
        let source = AVAudioSourceNode(format: Self.wireFloat) { _, _, frameCount, abl -> OSStatus in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            guard let p = list.first?.mData else { return noErr }
            mixer.render(into: p.assumingMemoryBound(to: Float.self), frames: Int(frameCount))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: Self.wireFloat)
        self.source = source

        guard let monoIn = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hw.sampleRate,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: monoIn, to: Self.wireInt16),
              let inBuf = AVAudioPCMBuffer(pcmFormat: monoIn, frameCapacity: 4096),
              let outBuf = AVAudioPCMBuffer(pcmFormat: Self.wireInt16, frameCapacity: 4096)
        else { throw AudioError.converter }

        ring.clear()
        pipeLock.lock()
        pipeline = CapturePipeline(converter: converter, inBuf: inBuf, outBuf: outBuf)
        pipeLock.unlock()

        engine.prepare()
        try engine.start()
    }

    private func teardownNodes() {
        if let s = sink { engine.detach(s) }
        if let s = source { engine.detach(s) }
        sink = nil
        source = nil
    }

    // MARK: Capture thread

    private func startCaptureThread() {
        pipeLock.lock()
        running = true
        pipeLock.unlock()
        let t = Thread { [weak self] in self?.captureLoop() }
        t.qualityOfService = .userInteractive
        t.name = "ConeOfSilence.capture"
        t.start()
    }

    private func captureLoop() {
        var pending: [Int16] = []
        pending.reserveCapacity(8192)

        while true {
            _ = wake.wait(timeout: .now() + .milliseconds(100))

            pipeLock.lock()
            let isRunning = running
            let pipe = pipeline
            pipeLock.unlock()
            if !isRunning { break }
            guard let pipe, let inData = pipe.inBuf.floatChannelData?[0] else { continue }

            let n = ring.read(into: inData, max: Int(pipe.inBuf.frameCapacity))
            if n == 0 { continue }
            pipe.inBuf.frameLength = AVAudioFrameCount(n)
            pipe.outBuf.frameLength = 0

            var fed = false
            var err: NSError?
            let status = pipe.converter.convert(to: pipe.outBuf, error: &err) { _, outStatus in
                if fed {
                    outStatus.pointee = .noDataNow   // keeps the resampler's state for the next chunk
                    return nil
                }
                fed = true
                outStatus.pointee = .haveData
                return pipe.inBuf
            }
            if status == .error { continue }

            let got = Int(pipe.outBuf.frameLength)
            if got > 0, let p = pipe.outBuf.int16ChannelData?[0] {
                pending.append(contentsOf: UnsafeBufferPointer(start: p, count: got))
            }

            while pending.count >= Wire.frameSamples {
                let frame = Array(pending[0..<Wire.frameSamples])
                pending.removeFirst(Wire.frameSamples)
                onFrame?(frame, Self.dbfs(frame))
            }
        }
    }

    static func dbfs(_ frame: [Int16]) -> Float {
        var sum: Float = 0
        for s in frame {
            let v = Float(s) / 32_768
            sum += v * v
        }
        let rms = (sum / Float(max(frame.count, 1))).squareRoot()
        return 20 * log10(max(rms, 1e-6))
    }
}
