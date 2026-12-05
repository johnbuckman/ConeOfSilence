import Foundation
import Network

struct PeerSnapshot: Equatable {
    let id: UInt64
    var name: String
    var rttMs: Double?
}

/// Finds nearby phones on the same channel and exchanges UDP packets with them.
///
/// `includePeerToPeer` lets Network.framework use Apple Wireless Direct Link
/// (AWDL, the peer-to-peer Wi-Fi behind AirDrop), so no router or internet is
/// needed. Wi-Fi only has to be switched on, not joined to a network.
/// Every phone advertises and browses over Bonjour, and the phone with the
/// lower random ID opens the connection, so each pair gets exactly one flow.
/// Each session supports up to a handful of people talking at once.
final class PeerLink {
    static let serviceType = "_coneofsilence._udp"

    let myID: UInt64
    let channel: String
    private let displayName: String
    private let queue = DispatchQueue(label: "ConeOfSilence.link", qos: .userInteractive)

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var latestResults: Set<NWBrowser.Result> = []
    private var peers: [UInt64: Peer] = [:]
    private var unidentified: [ObjectIdentifier: NWConnection] = [:]
    private var timer: DispatchSourceTimer?
    private var audioSeq: UInt32 = 0
    private var ticks = 0
    private var stopped = false

    /// All callbacks run on the link's private queue.
    var onAudio: ((UInt64, UInt32, [Int16]) -> Void)?
    var onPeerRemoved: ((UInt64) -> Void)?
    var onPeersChanged: (([PeerSnapshot]) -> Void)?
    var onStatus: ((String) -> Void)?

    private final class Peer {
        let id: UInt64
        var name = ""
        var connection: NWConnection
        var lastHeard: UInt64
        var rttMs: Double?

        init(id: UInt64, connection: NWConnection, lastHeard: UInt64) {
            self.id = id
            self.connection = connection
            self.lastHeard = lastHeard
        }
    }

    init(channel: String, displayName: String) {
        myID = UInt64.random(in: 1...UInt64.max)
        self.channel = PeerLink.sanitize(channel)
        self.displayName = displayName.isEmpty ? "Someone" : String(displayName.prefix(40))
    }

    static func sanitize(_ s: String) -> String {
        let cleaned = s.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        let c = String(cleaned.prefix(24))
        return c.isEmpty ? "default" : c
    }

    private var serviceName: String { "\(channel)-\(String(myID, radix: 16))" }

    private static func parse(_ serviceName: String) -> (channel: String, id: UInt64)? {
        let parts = serviceName.split(separator: "-")
        guard parts.count == 2, let id = UInt64(parts[1], radix: 16) else { return nil }
        return (String(parts[0]), id)
    }

    private static func parameters() -> NWParameters {
        let p = NWParameters.udp
        p.includePeerToPeer = true
        p.serviceClass = .interactiveVoice   // voice-priority Wi-Fi traffic class
        return p
    }

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    // MARK: Lifecycle

    func start() {
        queue.async { [self] in
            do {
                let l = try NWListener(using: Self.parameters())
                l.service = NWListener.Service(name: serviceName, type: Self.serviceType)
                l.stateUpdateHandler = { [weak self] state in
                    if case .failed(let error) = state { self?.onStatus?("Listener failed: \(error)") }
                }
                l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
                l.start(queue: queue)
                listener = l
            } catch {
                onStatus?("Couldn't start listener: \(error)")
            }

            let b = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: Self.parameters())
            b.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed(let error):
                    self?.onStatus?("Discovery failed: \(error)")
                case .waiting(let error):
                    self?.onStatus?("Waiting for Local Network access (\(error)). Check Settings › Privacy › Local Network.")
                default:
                    break
                }
            }
            b.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self else { return }
                self.latestResults = results
                self.connectToDiscovered()
            }
            b.start(queue: queue)
            browser = b

            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 0.5, repeating: 0.5)
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    func stop() {
        queue.async { [self] in
            stopped = true
            timer?.cancel()
            timer = nil
            browser?.cancel()
            browser = nil
            listener?.cancel()
            listener = nil
            let bye = Packet(type: .bye, sender: myID, seq: 0, payload: Data()).encode()
            for p in peers.values {
                let conn = p.connection
                conn.send(content: bye, completion: .contentProcessed { _ in conn.cancel() })
            }
            peers.removeAll()
            for c in unidentified.values { c.cancel() }
            unidentified.removeAll()
            onAudio = nil
            onPeerRemoved = nil
            onPeersChanged = nil
            onStatus = nil
        }
    }

    // MARK: Sending

    func sendAudio(_ samples: [Int16]) {
        let payload = Packet.pcmPayload(samples)
        queue.async { [self] in
            guard !stopped else { return }
            audioSeq &+= 1
            let data = Packet(type: .audio, sender: myID, seq: audioSeq, payload: payload).encode()
            for p in peers.values {
                if case .ready = p.connection.state {
                    p.connection.send(content: data, completion: .idempotent)
                }
            }
        }
    }

    private func send(_ type: PacketType, _ payload: Data = Data(), on conn: NWConnection) {
        let data = Packet(type: type, sender: myID, seq: 0, payload: payload).encode()
        conn.send(content: data, completion: .idempotent)
    }

    private func sendHello(on conn: NWConnection) {
        send(.hello, Data(displayName.utf8), on: conn)
    }

    // MARK: Connections

    private func connectToDiscovered() {
        guard !stopped else { return }
        for result in latestResults {
            guard case let .service(name, _, _, _) = result.endpoint,
                  let parsed = Self.parse(name),
                  parsed.channel == channel, parsed.id != myID,
                  myID < parsed.id,         // the lower ID opens the connection
                  peers[parsed.id] == nil else { continue }
            let id = parsed.id
            let conn = NWConnection(to: result.endpoint, using: Self.parameters())
            peers[id] = Peer(id: id, connection: conn, lastHeard: Self.now())
            setup(conn)
            conn.start(queue: queue)
            publish()
        }
    }

    private func accept(_ conn: NWConnection) {
        guard !stopped else { conn.cancel(); return }
        unidentified[ObjectIdentifier(conn)] = conn
        setup(conn)
        conn.start(queue: queue)
    }

    private func setup(_ conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .ready:
                self.sendHello(on: conn)
            case .failed, .cancelled:
                self.connectionClosed(conn)
            default:
                break
            }
        }
        receive(on: conn)
    }

    private func receive(on conn: NWConnection) {
        conn.receiveMessage { [weak self, weak conn] data, _, _, error in
            guard let self, let conn else { return }
            if let data, let packet = Packet.decode(data) {
                self.handle(packet, from: conn)
            }
            if error == nil && !self.stopped {
                self.receive(on: conn)
            }
        }
    }

    private func connectionClosed(_ conn: NWConnection) {
        unidentified.removeValue(forKey: ObjectIdentifier(conn))
        for (id, p) in peers where p.connection === conn {
            remove(id)
        }
    }

    private func remove(_ id: UInt64) {
        guard let p = peers.removeValue(forKey: id) else { return }
        p.connection.cancel()
        onPeerRemoved?(id)
        publish()
    }

    private func handle(_ packet: Packet, from conn: NWConnection) {
        guard packet.sender != myID, !stopped else { return }
        let now = Self.now()

        let peer: Peer
        if let existing = peers[packet.sender] {
            peer = existing
            if existing.connection !== conn {
                // A newer flow from the same phone. Switch to it if the old one isn't working.
                if case .ready = existing.connection.state {} else {
                    let old = existing.connection
                    existing.connection = conn
                    old.cancel()
                }
            }
        } else {
            if packet.type == .bye { return }
            peer = Peer(id: packet.sender, connection: conn, lastHeard: now)
            peers[packet.sender] = peer
            publish()
        }
        unidentified.removeValue(forKey: ObjectIdentifier(conn))
        peer.lastHeard = now

        switch packet.type {
        case .audio:
            onAudio?(peer.id, packet.seq, Packet.pcmSamples(packet.payload))
        case .hello:
            let name = String(decoding: packet.payload, as: UTF8.self)
            if name != peer.name {
                peer.name = name
                publish()
            }
        case .ping:
            send(.pong, packet.payload, on: conn)
        case .pong:
            if let sent = Packet.uint64(from: packet.payload), now > sent {
                peer.rttMs = Double(now - sent) / 1_000_000
            }
        case .bye:
            remove(peer.id)
        case .keepalive:
            break
        }
    }

    // MARK: Housekeeping

    private func tick() {
        guard !stopped else { return }
        ticks += 1
        let now = Self.now()

        for (id, p) in peers where now &- p.lastHeard > 4_000_000_000 {
            remove(id)
        }

        let ping = Packet.uint64Payload(now)
        for p in peers.values {
            guard case .ready = p.connection.state else { continue }
            send(.ping, ping, on: p.connection)
            if ticks % 4 == 0 { sendHello(on: p.connection) }
        }

        connectToDiscovered()
        publish()
    }

    private func publish() {
        let snaps = peers.values
            .map { PeerSnapshot(id: $0.id, name: $0.name, rttMs: $0.rttMs) }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        onPeersChanged?(snaps)
    }
}
