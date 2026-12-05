import AVFoundation
import Combine
import Foundation

/// Connects audio, the voice gate and the network, and publishes state for the UI.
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

    @Published var channel: String { didSet { defaults.set(channel, forKey: Keys.channel) } }
    @Published var displayName: String { didSet { defaults.set(displayName, forKey: Keys.name) } }
    @Published var muted = false { didSet { gate.muted = muted } }
    @Published var openMic: Bool {
        didSet { gate.openMic = openMic; defaults.set(openMic, forKey: Keys.openMic) }
    }
    @Published var gateDB: Double {
        didSet { gate.threshold = Float(gateDB); defaults.set(gateDB, forKey: Keys.gate) }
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
    }

    private let defaults = UserDefaults.standard
    private let audio = AudioIO()
    private let gate = TransmitGate()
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
        gate.openMic = openMic
        gate.threshold = Float(gateDB)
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
        let gate = self.gate
        audio.onFrame = { [weak self] frame, db in
            for f in gate.process(frame, db: db) {
                link.sendAudio(f)
            }
            frameCount += 1
            if frameCount % 5 == 0 {          // UI meter at 20 Hz
                let open = gate.isOpen
                DispatchQueue.main.async {
                    self?.micDB = db
                    self?.transmitting = open
                }
            }
        }

        link.start()
        self.link = link
        isRunning = true
        status = "Listening on channel “\(link.channel)”"
        refreshRoute()
        observeSession()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.refreshPeers()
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
        status = "Stopped"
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
