# AirIntercom

An always-on walkie-talkie for people wearing AirPods. Each person runs the app on
their own iPhone. The phones talk **directly to each other over peer-to-peer Wi-Fi**
(AWDL, the same radio link AirDrop uses), so no router, cellular signal or internet
is involved.

## Why two phones and not two pairs of AirPods on one phone

That was the original idea, but iOS and Bluetooth rule it out:

- iOS takes microphone input from one Bluetooth headset at a time.
- Audio Sharing (two pairs of AirPods on one phone) only works in listen-only
  Bluetooth mode. Once a mic opens, the link switches to call mode (HFP) and the
  second pair drops.
- The Bluetooth call link alone adds roughly 100–200 ms, so one phone wouldn't
  have been faster than this design anyway.

These are limits of iOS and the Bluetooth hardware, not App Store rules, so private
APIs don't get around them.

## How it works

```
AirPods mic ─HFP─▶ iPhone A ─ AVAudioSinkNode (~5 ms I/O) ─▶ resample to 16 kHz
     ─▶ voice gate ─▶ 10 ms PCM frames ─UDP over AWDL─▶ iPhone B
     ─▶ adaptive jitter buffer (20–150 ms) ─▶ mixer ─HFP─▶ AirPods
```

| File | What it does |
|---|---|
| `AudioIO.swift` | Audio session (`playAndRecord` / `voiceChat` / Bluetooth HFP), capture through `AVAudioSinkNode` (a mic tap would deliver 100 ms+ buffers), playback through `AVAudioSourceNode` |
| `Buffers.swift` | Lock-protected ring buffer, per-peer adaptive jitter buffer, mixer, voice gate |
| `PeerLink.swift` | Bonjour discovery plus UDP over `includePeerToPeer`, the voice traffic class, ping/RTT, peer timeouts |
| `Packet.swift` | 16-byte header and 16 kHz 16-bit PCM payload (no codec, so no codec delay; 256 kbit/s per talker) |
| `IntercomEngine.swift` | Connects everything above and publishes state to SwiftUI |
| `ContentView.swift` | UI: start/stop, mic meter, mute, nearby peers with ping, buffer and estimated latency, settings |

### Latency budget (rough guide, still to be measured on real phones)

| Stage | ms |
|---|---|
| AirPods → iPhone (HFP mic) | 30–80 |
| I/O buffer + 10 ms framing | ~15 |
| AWDL one-way | 2–15 |
| Jitter buffer | 20–40 typical |
| iPhone → AirPods (HFP playback) | 30–80 |
| **Mouth to ear** | **~100–230** |

Bluetooth is the largest part, on both ends. Peer-to-peer Wi-Fi is the smallest.

## Build and install

1. Open `AirIntercom.xcodeproj` in Xcode 16 or newer.
2. Set your team and change `PRODUCT_BUNDLE_IDENTIFIER` (currently
   `com.example.AirIntercom`), or let SideStep re-sign it.
3. Build to two iPhones running iOS 17 or later.

CI (`.github/workflows/build.yml`) builds an unsigned `.ipa` on every push, which you
can download from the run's artifacts and sideload.

## Using it

1. On both phones: Wi-Fi **on** (it doesn't need to be joined to a network), AirPods in.
2. Use the same channel name on both phones, then tap **Start intercom**.
3. Allow microphone and Local Network access the first time.
4. Talk. The voice gate sends only while you're speaking. Use **Open mic** for
   continuous audio, or **Mute** when you want privacy.
5. Lock the phone if you like: background audio keeps it running.

Tips:
- Latency and range are best when **neither phone is connected to a Wi-Fi network**,
  or both are on the same one. Otherwise AWDL has to share the radio with another
  channel, which adds jitter.
- If AirPods aren't connected, the app uses the iPhone mic and speaker. Turn on
  **Echo cancellation** in that case.
- More than two phones work: everyone on the channel hears everyone.

## Known limits and next steps

- **No encryption yet.** Anyone nearby running the app on the same channel can hear
  you. Next step: DTLS with a pre-shared key derived from the channel passphrase
  (`sec_protocol_options_add_pre_shared_key`).
- **Range** is Wi-Fi peer-to-peer range: tens of metres outdoors, less through walls.
- **Opus codec** (`AVAudioConverter` + `kAudioFormatOpus`) would cut bandwidth about
  10× and help at the edge of range, at a cost of about 5–20 ms.
- **AirPods high-quality recording** (the newer, wider-band Bluetooth mic mode on
  recent iOS) could improve voice quality if it can be combined with simultaneous playback.
- **Lock-screen push-to-talk** through Apple's PushToTalk framework, as an alternative
  to always-on.
- Not yet tested on hardware.
