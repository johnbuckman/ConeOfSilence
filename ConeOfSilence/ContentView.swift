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
                                Text("No Bluetooth headset mic. Connect your AirPods, or turn on Apple voice processing (it cancels echo) for the iPhone speaker.")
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
                        Text(levellerText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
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
                    Toggle("Open mic (always sending)", isOn: $engine.openMic)
                    if !engine.openMic {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(String(format: "Threshold: %.0f dBFS", engine.gateDB))
                                Spacer()
                                Button {
                                    engine.measureBackground()
                                } label: {
                                    Label("Measure", systemImage: "waveform.badge.magnifyingglass")
                                }
                                .buttonStyle(.bordered)
                                .disabled(!engine.isRunning || engine.measureProgress != nil)
                            }
                            Slider(value: $engine.gateDB, in: -70 ... -15, step: 1)
                            if let progress = engine.measureProgress {
                                ProgressView(value: progress)
                                Text("Stay quiet: listening to the background…")
                                    .font(.footnote)
                                    .foregroundStyle(.orange)
                            } else if let bg = engine.measuredBackgroundDB {
                                Text(String(format: "Background measured at %.0f dBFS. Threshold set 10 dB above it.", bg))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Voice")
                } footer: {
                    Text(engine.isRunning
                         ? "Below the threshold your voice fades smoothly instead of cutting off: 3 dB under is 12 dB softer, 10 dB under is silent. Loud and soft speech are evened out too. Tap Measure and stay quiet for 3 seconds to set the threshold for the room you're in."
                         : "Below the threshold your voice fades smoothly instead of cutting off. Start the intercom to measure the background and set the threshold for the room you're in.")
                }

                Section {
                    Toggle("Noise reduction", isOn: $engine.noiseReduction)
                    if engine.noiseReduction {
                        Picker("Strength", selection: $engine.noiseStrength) {
                            ForEach(NoiseSuppressor.Strength.allCases) { Text($0.name).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    Button {
                        engine.showMicModes()
                    } label: {
                        HStack {
                            Text("Mic mode")
                            Spacer()
                            Text(engine.micMode).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Apple voice processing", isOn: $engine.echoCancellation)
                } header: {
                    Text("Background noise")
                } footer: {
                    Text("Noise reduction learns the steady sound around you (a TV's hiss, fans, traffic, the room's hum) and takes it out; it adds 10 ms. For other voices, such as people on the TV, choose Voice Isolation under Mic mode: Apple's filter that keeps only the voice nearest the microphone. Mic modes need Apple voice processing, which also cancels echo and adds a little delay. AirPods already aim their microphones at your mouth.")
                }

                Section("Listening") {
                    VStack(alignment: .leading) {
                        Text(String(format: "Volume: %.0f%%", engine.volume * 100))
                        Slider(value: $engine.volume, in: 0 ... 2)
                    }
                }
            }
            .navigationTitle("Cone of Silence")
        }
    }

    private var levellerText: String {
        if engine.muted { return "Muted" }
        if engine.openMic { return String(format: "Open mic · level %+.0f dB", engine.levellerDB) }
        if !engine.transmitting { return "Quiet: not sending" }
        return String(format: "Sending · level %+.0f dB", engine.levellerDB)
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
