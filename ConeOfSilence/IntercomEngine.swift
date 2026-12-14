import AVFoundation
import Combine
import Foundation

/// Connects audio, voice processing and the network, and publishes state for the UI.
/// @Published properties change only on the main thread.
final class IntercomEngine: ObservableObject {
    struct PeerRow: Identifiable, Equatable {
        let id: UInt64
        var name: String
        var rttMs: Double?
        var bufferMs: Double
        var targetMs: Double
        var underruns: Int
        var talking: Bool
        var level: Float
        /// Rough mouth-to-ear time for this peer's voice reaching you, in ms.
        var estimatedMs: Double?
    }

    @Published private(set) var isRunning = false
    @Published private(set) var peers: [PeerRow] = []
    @Published private(set) var micDB: Float = -90
    @Published private(set) var transmitting = false
    @Published private(set) var route = "—"
    @Published private(set) var usingBluetoothMic = false
    @Published private(set) var status = "Stopped"
    @Published private(set) var localLatencyMs: Double = 0
    /// How far the leveller is turning you down right now, in dB.
    @Published private(set) var levellerDB: Float = 0
    /// Measuring the background: nil when not measuring, else 0…1 progress.
    @Published private(set) var measureProgress: Double?
    @Published private(set) var measuredBackgroundDB: Double?
    /// Apple's microphone mode (Standard, Voice Isolation, Wide Spectrum).
    @Published private(set) var micMode = "Standard"

    @Published var channel: String { didSet { defaults.set(channel, forKey: Keys.channel) } }
    @Published var displayName: String { didSet { defaults.set(displayName, forKey: Keys.name) } }
    @Published var muted = false { didSet { voice.leveller.muted = muted } }
    @Published var openMic: Bool {
        didSet { voice.leveller.openMic = openMic; defaults.set(openMic, forKey: Keys.openMic) }
    }
    /// The leveller's threshold: below it you're faded down, not cut off.
    @Published var gateDB: Double {
        didSet { voice.leveller.threshold = Float(gateDB); defaults.set(gateDB, forKey: Keys.gate) }
    }
    @Published var noiseReduction: Bool {
        didSet { voice.noise.enabled = noiseReduction; defaults.set(noiseReduction, forKey: Keys.noise) }
    }
    @Published var noiseStrength: NoiseSuppressor.Strength {
        didSet { voice.noise.strength = noiseStrength; defaults.set(noiseStrength.rawValue, forKey: Keys.strength) }
    }
    @Published var echoCancellation: Bool {
        didSet {
            defaults.set(echoCancellation, forKey: Keys.echo)
            if isRunning { audio.setVoiceProcessing(echoCancellation) }
        }
    }
    @Published var volume: Double {
        didSet { audio.mixer.volume = Float(volume); defaults.set(volume, forKey: Keys.volume) }
    }

    private enum Keys {
        static let channel = "channel", name = "displayName", openMic = "openMic"
        static let gate = "gateDB", echo = "echoCancellation", volume = "volume"
        static let noise = "noiseReduction", strength = "noiseStrength"
    }

    private let defaults = UserDefaults.standard
    private let audio = AudioIO()
    private let voice = VoicePipeline()
    private let recorder = LevelRecorder()
    private var link: PeerLink?
    private var snapshots: [PeerSnapshot] = []
    private var refreshTimer: Timer?
    private var observers: [NSObjectProtocol] = []

    init() {
        let d = UserDefaults.standard
        channel = d.string(forKey: Keys.channel) ?? "default"
        displayName = d.string(forKey: Keys.name) ?? ""
        openMic = d.object(forKey: Keys.openMic) as? Bool ?? false
        gateDB = d.object(forKey: Keys.gate) as? Double ?? -45
        echoCancellation = d.object(forKey: Keys.echo) as? Bool ?? false
        volume = d.object(forKey: Keys.volume) as? Double ?? 1
        noiseReduction = d.object(forKey: Keys.noise) as? Bool ?? true
        noiseStrength = (d.object(forKey: Keys.strength) as? Int).flatMap(NoiseSuppressor.Strength.init) ?? .medium
        voice.leveller.openMic = openMic
        voice.leveller.threshold = Float(gateDB)
        voice.noise.enabled = noiseReduction
        voice.noise.strength = noiseStrength
        audio.mixer.volume = Float(volume)
    }

    // MARK: Start / stop

    func toggle() { isRunning ? stop() : start() }

    func start() {
        guard !isRunning else { return }
        status = "Requesting microphone access…"
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                if granted {
                    self.startGranted()
                } else {
                    self.status = "Microphone access is off. Turn it on in Settings › Cone of Silence."
                }
            }
        }
    }

    private func startGranted() {
        guard !isRunning else { return }
        do {
            try audio.start(voiceProcessing: echoCancellation)
        } catch {
            status = "Audio failed: \(error.localizedDescription)"
            return
        }

        let link = PeerLink(channel: channel, displayName: displayName)
        let mixer = audio.mixer
        link.onAudio = { id, seq, samples in
            mixer.push(peer: id, seq: seq, samples: samples)
        }
        link.onPeerRemoved = { id in mixer.remove(peer: id) }
        link.onPeersChanged = { [weak self] snaps in
            DispatchQueue.main.async { self?.snapshots = snaps }
        }
        link.onStatus = { [weak self] message in
            DispatchQueue.main.async { self?.status = message }
        }

        var frameCount = 0
        let voice = self.voice
        let recorder = self.recorder
        audio.onFrame = { [weak self] frame, _ in
            let out = voice.process(frame)
            for f in out.frames {
                link.sendAudio(f)
            }
            recorder.add(out.levelDB)
            frameCount += 1
            if frameCount % 5 == 0 {          // UI meter at 20 Hz
                DispatchQueue.main.async {
                    self?.micDB = out.levelDB
                    self?.levellerDB = out.gainDB
                    self?.transmitting = out.sending
                }
            }
        }

        link.start()
        self.link = link
        isRunning = true
        status = "Listening on channel “\(link.channel)”"
        refreshRoute()
        observeSession()

        var ticks = 0
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.refreshPeers()
            ticks += 1
            if ticks % 10 == 0 { self?.refreshMicMode() }
        }
    }

    func stop() {
        guard isRunning else { return }
        refreshTimer?.invalidate()
        refreshTimer = nil
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        audio.onFrame = nil
        link?.stop()
        link = nil
        audio.stop()
        snapshots = []
        peers = []
        isRunning = false
        transmitting = false
        micDB = -90
        measureProgress = nil
        recorder.stop()
        status = "Stopped"
    }

    // MARK: Measure the background

    /// Stay quiet for 3 seconds. The first half teaches noise reduction what the
    /// background sounds like; the second half measures what's left of it, and
    /// the threshold is set 10 dB above that.
    func measureBackground() {
        guard isRunning, measureProgress == nil else { return }
        let learnSeconds = 1.5, measureSeconds = 1.5
        measureProgress = 0
        voice.noise.beginLearning()
        let started = Date()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self, self.isRunning, self.measureProgress != nil else {
                timer.invalidate()
                return
            }
            let t = Date().timeIntervalSince(started)
            self.measureProgress = min(1, t / (learnSeconds + measureSeconds))
            if t >= learnSeconds, !self.recorder.isRecording, self.recorder.isEmpty {
                self.voice.noise.endLearning()
                self.recorder.start()
            }
            if t >= learnSeconds + measureSeconds {
                timer.invalidate()
                let levels = self.recorder.stop()
                self.measureProgress = nil
                guard !levels.isEmpty else { return }
                // 90th percentile: the background's louder moments, ignoring the odd click.
                let sorted = levels.sorted()
                let p90 = Double(sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))])
                self.measuredBackgroundDB = p90
                self.gateDB = max(-70, min(-15, (p90 + 10).rounded()))
            }
        }
    }

    // MARK: Apple's microphone modes

    /// Opens iOS's Mic Mode picker (Standard / Voice Isolation / Wide Spectrum).
    /// Mic modes only apply with Apple's voice processing, so this turns it on.
    func showMicModes() {
        if !echoCancellation { echoCancellation = true }
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }

    private func refreshMicMode() {
        let name: String
        switch AVCaptureDevice.activeMicrophoneMode {
        case .voiceIsolation: name = "Voice Isolation"
        case .wideSpectrum: name = "Wide Spectrum"
        default: name = "Standard"
        }
        if name != micMode { micMode = name }
    }

    // MARK: Session events

    private func observeSession() {
        let nc = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification,
                                        object: session, queue: .main) { [weak self] _ in
            self?.refreshRoute()
        })

        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification,
                                        object: session, queue: .main) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.status = "Interrupted (phone call or Siri)"
            case .ended:
                self.audio.restartEngine()
                self.status = "Listening on channel “\(self.link?.channel ?? self.channel)”"
                self.refreshRoute()
            @unknown default:
                break
            }
        })

        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                        object: session, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.stop()
            self.start()
        })
    }

    private func refreshRoute() {
        let r = AudioIO.routeDescription()
        route = r.text
        usingBluetoothMic = r.bluetoothMic
        localLatencyMs = AudioIO.reportedLatencyMs()
        refreshMicMode()
    }

    private func refreshPeers() {
        let rows: [PeerRow] = snapshots.map { snap in
            let s = audio.mixer.stats(peer: snap.id)
            let target = s?.targetMs ?? 0
            var estimate: Double?
            if let rtt = snap.rttMs {
                // Their capture (assumed the same as ours) + 10 ms framing + one-way network + our buffer.
                estimate = localLatencyMs + Wire.frameMs + rtt / 2 + target
            }
            return PeerRow(id: snap.id,
                           name: snap.name.isEmpty ? "Unnamed" : snap.name,
                           rttMs: snap.rttMs,
                           bufferMs: s?.bufferedMs ?? 0,
                           targetMs: target,
                           underruns: s?.underruns ?? 0,
                           talking: s?.talking ?? false,
                           level: s?.level ?? 0,
                           estimatedMs: estimate)
        }
        if rows != peers { peers = rows }
    }
}

/// Collects levels from the capture thread while measuring.
final class LevelRecorder {
    private let lock = UnfairLock()
    private var recording = false
    private var levels: [Float] = []

    var isRecording: Bool { lock.lock(); defer { lock.unlock() }; return recording }
    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return levels.isEmpty }

    func start() {
        lock.lock(); levels.removeAll(); recording = true; lock.unlock()
    }

    @discardableResult
    func stop() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        recording = false
        let out = levels
        levels.removeAll()
        return out
    }

    func add(_ db: Float) {
        lock.lock()
        if recording { levels.append(db) }
        lock.unlock()
    }
}
