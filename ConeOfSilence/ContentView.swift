import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var engine: IntercomEngine

    var body: some View {
        NavigationStack {
            List {
                Section {
                    powerButton
                    VStack(alignment: .leading, spacing: 4) {
                        Text(engine.status)
                            .font(.subheadline)
                        if engine.isRunning {
                            Label(engine.route, systemImage: engine.usingBluetoothMic ? "airpodspro" : "iphone")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if !engine.usingBluetoothMic {
                                Text("No Bluetooth headset mic. Connect your AirPods, or turn on echo cancellation for the iPhone speaker.")
                                    .font(.footnote)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }

                if engine.isRunning {
                    Section("You") {
                        MicMeter(db: engine.micDB,
                                 threshold: engine.openMic ? nil : engine.gateDB,
                                 transmitting: engine.transmitting && !engine.muted)
                        Button {
                            engine.muted.toggle()
                        } label: {
                            Label(engine.muted ? "Muted. Tap to talk" : "Mic live. Tap to mute",
                                  systemImage: engine.muted ? "mic.slash.fill" : "mic.fill")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(engine.muted ? .red : .green)
                        Text(String(format: "This phone's audio path: %.0f ms (as iOS reports it)", engine.localLatencyMs))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Section("Nearby") {
                        if engine.peers.isEmpty {
                            Text("No one yet. Open Cone of Silence on another iPhone, with Wi-Fi on and the same channel.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(engine.peers) { peer in
                            PeerRowView(peer: peer)
                        }
                    }
                }

                Section {
                    TextField("Channel", text: $engine.channel)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Your name", text: $engine.displayName)
                } header: {
                    Text("Channel")
                } footer: {
                    Text("Phones on the same channel connect automatically. Letters and numbers only. Anyone nearby who picks the same channel can listen in.")
                }
                .disabled(engine.isRunning)

                Section {
                    Toggle("Open mic (no voice gate)", isOn: $engine.openMic)
                    if !engine.openMic {
                        VStack(alignment: .leading) {
                            Text(String(format: "Voice gate: %.0f dBFS", engine.gateDB))
                            Slider(value: $engine.gateDB, in: -70 ... -15, step: 1)
                        }
                    }
                    Toggle("Echo cancellation", isOn: $engine.echoCancellation)
                    VStack(alignment: .leading) {
                        Text(String(format: "Volume: %.0f%%", engine.volume * 100))
                        Slider(value: $engine.volume, in: 0 ... 2)
                    }
                } header: {
                    Text("Audio")
                } footer: {
                    Text("Echo cancellation adds a little delay. AirPods in your ears don't need it; the iPhone speaker does.")
                }
            }
            .navigationTitle("Cone of Silence")
        }
    }

    private var powerButton: some View {
        Button {
            engine.toggle()
        } label: {
            HStack {
                Image(systemName: engine.isRunning ? "stop.circle.fill" : "dot.radiowaves.left.and.right")
                    .font(.title)
                Text(engine.isRunning ? "Stop intercom" : "Start intercom")
                    .font(.title3.weight(.semibold))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
        }
        .buttonStyle(.borderedProminent)
        .tint(engine.isRunning ? .gray : .blue)
    }
}

struct MicMeter: View {
    let db: Float
    let threshold: Double?
    let transmitting: Bool

    private func fraction(_ v: Double) -> Double { min(1, max(0, (v + 70) / 70)) }

    var body: some View {
        HStack(spacing: 10) {
            Text(transmitting ? "ON AIR" : "IDLE")
                .font(.caption.monospaced().weight(.bold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(transmitting ? Color.red : Color.gray.opacity(0.3), in: Capsule())
                .foregroundStyle(transmitting ? Color.white : Color.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.gray.opacity(0.2))
                    Capsule()
                        .fill(transmitting ? Color.green : Color.gray)
                        .frame(width: geo.size.width * fraction(Double(db)))
                    if let threshold {
                        Rectangle()
                            .fill(Color.orange)
                            .frame(width: 2)
                            .offset(x: geo.size.width * fraction(threshold))
                    }
                }
            }
            .frame(height: 10)
        }
        .animation(.linear(duration: 0.05), value: db)
    }
}

struct PeerRowView: View {
    let peer: IntercomEngine.PeerRow

    var body: some View {
        HStack {
            Circle()
                .fill(peer.talking ? Color.green : Color.gray.opacity(0.3))
                .frame(width: 12, height: 12)
            VStack(alignment: .leading, spacing: 2) {
                Text(peer.name).font(.body.weight(.medium))
                Text(details)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let est = peer.estimatedMs {
                Text(String(format: "≈%.0f ms", est))
                    .font(.callout.monospacedDigit())
            }
        }
    }

    private var details: String {
        var parts: [String] = []
        if let rtt = peer.rttMs { parts.append(String(format: "ping %.0f ms", rtt)) }
        parts.append(String(format: "buffer %.0f/%.0f ms", peer.bufferMs, peer.targetMs))
        if peer.underruns > 0 { parts.append("\(peer.underruns) glitches") }
        return parts.joined(separator: " · ")
    }
}
