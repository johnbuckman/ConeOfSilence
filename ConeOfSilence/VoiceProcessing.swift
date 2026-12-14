import Accelerate
import Foundation

/// What the microphone goes through before it's sent, one 10 ms frame at a time
/// on the capture thread:
///
///   low-cut filter (100 Hz) → background noise reduction → voice leveller
///
/// The voice leveller replaced the old on/off voice gate. Below the threshold it
/// turns sound down gradually (a downward expander: each dB under the threshold
/// takes 4 more dB off, up to 40 dB), so quiet word endings fade instead of being
/// cut off, and background 10 dB under the threshold goes quiet. Above it a
/// gentle compressor evens out loud and soft speech.
final class VoicePipeline {
    struct Output {
        /// Frames to send now (empty while the leveller has faded you out).
        var frames: [[Int16]]
        /// Level after noise reduction, before the leveller, in dBFS. This is
        /// what the threshold is compared with.
        var levelDB: Float
        /// Leveller gain in dB (negative = turned down).
        var gainDB: Float
        var sending: Bool
    }

    let leveller = VoiceLeveller()
    let noise = NoiseSuppressor()
    private var lowCut = Biquad.highPass(cutoff: 100, sampleRate: Float(Wire.sampleRate))
    private var work = [Float](repeating: 0, count: Wire.frameSamples)

    func process(_ frame: [Int16]) -> Output {
        for i in 0..<frame.count { work[i] = Float(frame[i]) / 32_768 }
        lowCut.process(&work)
        noise.process(&work)
        let db = VoicePipeline.dbfs(work)
        let (frames, gain, sending) = leveller.process(work, levelDB: db)
        return Output(frames: frames, levelDB: db, gainDB: gain, sending: sending)
    }

    static func dbfs(_ x: [Float]) -> Float {
        var ms: Float = 0
        vDSP_measqv(x, 1, &ms, vDSP_Length(x.count))
        return 10 * log10(max(ms, 1e-12))
    }
}

// MARK: - Voice leveller (expander + compressor)

final class VoiceLeveller {
    /// Most the expander turns quiet sound down, in dB. Once it's this far down
    /// the phone stops sending: what's left is inaudible, so stopping is not a cliff.
    static let range: Float = 40
    /// Below the threshold, each dB of input takes this many more dB away
    /// (expansion ratio 1:5): 3 dB under → 12 dB softer, 10 dB under → silent.
    static let expansionSlope: Float = 4
    /// Compressor: above this level, 3:1.
    static let compThreshold: Float = -26
    static let compRatio: Float = 3
    /// Make-up gain, so the compressed voice comes out at a comfortable level.
    static let makeup: Float = 6
    /// How fast the gain falls after you stop speaking (dB per 10 ms frame),
    /// after an 80 ms hold. 2 dB/frame fades the full 40 dB in about 0.2 s.
    static let releasePerFrame: Float = 2
    static let holdFrames = 8

    private let lock = UnfairLock()
    private var _threshold: Float = -45
    private var _openMic = false
    private var _muted = false

    var threshold: Float {
        get { lock.lock(); defer { lock.unlock() }; return _threshold }
        set { lock.lock(); _threshold = newValue; lock.unlock() }
    }
    /// Open mic: no expander, just the compressor. Sends all the time.
    var openMic: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _openMic }
        set { lock.lock(); _openMic = newValue; lock.unlock() }
    }
    var muted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _muted }
        set { lock.lock(); _muted = newValue; lock.unlock() }
    }

    // Capture-thread state.
    private var gainDB: Float = -range
    private var hold = 0
    private var level: Float = -90
    private var sending = false
    private var preroll: [[Float]] = []
    private var out = [Float](repeating: 0, count: Wire.frameSamples)

    /// The gain the leveller aims for at a given level.
    static func targetGain(level: Float, threshold: Float, openMic: Bool) -> Float {
        var g = makeup
        if level > compThreshold {
            g -= (level - compThreshold) * (1 - 1 / compRatio)
        }
        if !openMic && level < threshold {
            g -= min(range, (threshold - level) * expansionSlope)
        }
        return g
    }

    func process(_ x: [Float], levelDB: Float) -> (frames: [[Int16]], gainDB: Float, sending: Bool) {
        lock.lock()
        let thr = _threshold, open = _openMic, mute = _muted
        lock.unlock()

        if mute {
            gainDB = -Self.range
            hold = 0
            sending = false
            preroll.removeAll()
            return ([], gainDB, false)
        }

        // Level: instant rise, falls at most 3 dB per frame, so the gain doesn't
        // flutter between syllables.
        level = max(levelDB, level - 3)

        let target = Self.targetGain(level: level, threshold: thr, openMic: open)
        let start = gainDB
        if level >= thr { hold = Self.holdFrames }
        if target >= gainDB {
            gainDB = target                       // attack: within this frame
        } else if hold > 0 {
            hold -= 1                             // hold: keep the gain for 80 ms
        } else {
            gainDB = max(target, gainDB - Self.releasePerFrame)
        }

        // Ramp the gain smoothly across the frame (no zipper noise).
        Self.applyRamp(x, from: start, to: gainDB, into: &out)

        let audible = open || gainDB > Self.makeup - Self.range + 3
        var frames: [[Int16]] = []
        if audible {
            if !sending {
                // Just opened: send the last 20 ms too, faded in, so the start of
                // a word isn't lost.
                var faded = [Float](repeating: 0, count: Wire.frameSamples)
                for (i, p) in preroll.enumerated() {
                    let from = gainDB - 18 + Float(i) * 9
                    Self.applyRamp(p, from: from, to: from + 9, into: &faded)
                    frames.append(Self.toInt16(faded))
                }
                preroll.removeAll()
            }
            frames.append(Self.toInt16(out))
            sending = true
        } else {
            sending = false
            preroll.append(x)
            if preroll.count > 2 { preroll.removeFirst() }
        }
        return (frames, gainDB, sending)
    }

    private static func applyRamp(_ x: [Float], from a: Float, to b: Float, into y: inout [Float]) {
        let ga = pow(10, a / 20), gb = pow(10, b / 20)
        let n = x.count
        for i in 0..<n {
            let g = ga + (gb - ga) * Float(i + 1) / Float(n)
            y[i] = softClip(x[i] * g)
        }
    }

    /// Keeps peaks under full scale without the crackle of hard clipping.
    @inline(__always) private static func softClip(_ v: Float) -> Float {
        let a = abs(v)
        if a <= 0.9 { return v }
        let c = 0.9 + 0.1 * tanh((a - 0.9) / 0.1)
        return v < 0 ? -c : c
    }

    static func toInt16(_ x: [Float]) -> [Int16] {
        x.map { Int16(max(-32_767, min(32_767, $0 * 32_767))) }
    }
}

// MARK: - Background noise reduction

/// Spectral noise reduction. It keeps a running estimate of the background's
/// spectrum (a TV, fans, traffic, a room's hum) and turns each frequency down
/// by how much of it is background. "Measure" teaches it the background
/// directly; otherwise it keeps learning from the quiet moments between words.
///
/// 20 ms windows with 50% overlap (sqrt-Hann analysis and synthesis), so it
/// adds 10 ms of delay. Off: no delay.
final class NoiseSuppressor {
    enum Strength: Int, CaseIterable, Identifiable {
        case light, medium, strong
        var id: Int { rawValue }
        var name: String { ["Light", "Medium", "Strong"][rawValue] }
        /// Over-subtraction factor and the floor each frequency can be turned down to (dB).
        var params: (alpha: Float, floorDB: Float) {
            switch self {
            case .light: return (1.0, -10)
            case .medium: return (1.6, -16)
            case .strong: return (2.5, -24)
            }
        }
    }

    static let n = 2 * Wire.frameSamples     // 320 samples = 20 ms
    static let hop = Wire.frameSamples       // 160
    static let bins = n / 2 + 1              // 161
    /// Tracking the quiet moments lands at about half the background's average
    /// power (checked in simulation), so the tracked estimate is doubled.
    static let trackBias: Float = 2

    private let lock = UnfairLock()
    private var _enabled = true
    private var _strength: Strength = .medium
    private var _learnRequested = false
    private var _finishLearning = false

    var enabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _enabled }
        set { lock.lock(); _enabled = newValue; lock.unlock() }
    }
    var strength: Strength {
        get { lock.lock(); defer { lock.unlock() }; return _strength }
        set { lock.lock(); _strength = newValue; lock.unlock() }
    }
    /// Start averaging the background's spectrum (the user is staying quiet).
    func beginLearning() { lock.lock(); _learnRequested = true; _finishLearning = false; lock.unlock() }
    /// Use the average as the background from now on.
    func endLearning() { lock.lock(); _finishLearning = true; lock.unlock() }

    // Capture-thread state.
    private let fwd: vDSP_DFT_Setup
    private let inv: vDSP_DFT_Setup
    private var window = [Float](repeating: 0, count: n)
    private var input = [Float](repeating: 0, count: n)
    private var overlap = [Float](repeating: 0, count: hop)
    private var noisePSD = [Float](repeating: 0, count: bins)
    private var gains = [Float](repeating: 1, count: bins)
    private var learnSum = [Float](repeating: 0, count: bins)
    private var learnCount = 0
    private var learning = false
    private var framesSeen = 0
    private var wasEnabled = true
    private var invScale: Float = 1

    // Scratch.
    private var evenIn = [Float](repeating: 0, count: n / 2)
    private var oddIn = [Float](repeating: 0, count: n / 2)
    private var re = [Float](repeating: 0, count: n / 2)
    private var im = [Float](repeating: 0, count: n / 2)
    private var psd = [Float](repeating: 0, count: bins)
    private var smooth = [Float](repeating: 0, count: bins)
    private var raw = [Float](repeating: 0, count: bins)
    private var y = [Float](repeating: 0, count: n)

    init() {
        fwd = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(Self.n), .FORWARD)!
        inv = vDSP_DFT_zrop_CreateSetup(fwd, vDSP_Length(Self.n), .INVERSE)!
        // sqrt-Hann (periodic): w² at 50% overlap sums to exactly 1.
        for i in 0..<Self.n { window[i] = sin(Float.pi * Float(i) / Float(Self.n)) }
        invScale = 1 / Self.roundTripScale(fwd: fwd, inv: inv)
    }

    deinit {
        vDSP_DFT_DestroySetup(fwd)
        vDSP_DFT_DestroySetup(inv)
    }

    /// vDSP's forward+inverse real DFT multiplies by a constant; measure it
    /// once rather than depend on the documented factor.
    private static func roundTripScale(fwd: vDSP_DFT_Setup, inv: vDSP_DFT_Setup) -> Float {
        let h = n / 2
        var x = [Float](repeating: 0, count: n)
        for i in 0..<n { x[i] = sin(Float(i) * 0.37) + 0.5 * cos(Float(i) * 1.91) }
        var ei = [Float](repeating: 0, count: h), oi = [Float](repeating: 0, count: h)
        for i in 0..<h { ei[i] = x[2 * i]; oi[i] = x[2 * i + 1] }
        var r = [Float](repeating: 0, count: h), m = [Float](repeating: 0, count: h)
        vDSP_DFT_Execute(fwd, ei, oi, &r, &m)
        var e2 = [Float](repeating: 0, count: h), o2 = [Float](repeating: 0, count: h)
        vDSP_DFT_Execute(inv, r, m, &e2, &o2)
        var dot: Float = 0, xx: Float = 0
        for i in 0..<h {
            dot += e2[i] * x[2 * i] + o2[i] * x[2 * i + 1]
            xx += x[2 * i] * x[2 * i] + x[2 * i + 1] * x[2 * i + 1]
        }
        return dot / xx
    }

    /// Processes one 10 ms frame in place.
    func process(_ frame: inout [Float]) {
        lock.lock()
        let on = _enabled, strength = _strength
        let startLearn = _learnRequested, finishLearn = _finishLearning
        _learnRequested = false
        _finishLearning = false
        lock.unlock()

        let h = Self.hop, n = Self.n, bins = Self.bins

        // Slide the 20 ms window along (kept up to date even when off, so turning
        // it on is seamless).
        input.withUnsafeMutableBufferPointer { b in
            b.baseAddress!.update(from: b.baseAddress! + h, count: n - h)
        }
        for i in 0..<h { input[n - h + i] = frame[i] }

        if startLearn {
            learning = true
            learnCount = 0
            for k in 0..<bins { learnSum[k] = 0 }
        }

        // Spectrum of the current window.
        for i in 0..<(n / 2) {
            evenIn[i] = input[2 * i] * window[2 * i]
            oddIn[i] = input[2 * i + 1] * window[2 * i + 1]
        }
        vDSP_DFT_Execute(fwd, evenIn, oddIn, &re, &im)
        psd[0] = re[0] * re[0]
        psd[bins - 1] = im[0] * im[0]
        for k in 1..<(n / 2) { psd[k] = re[k] * re[k] + im[k] * im[k] }

        // Background estimate.
        framesSeen += 1
        if learning {
            for k in 0..<bins { learnSum[k] += psd[k] }
            learnCount += 1
        }
        // Smoothed spectrum for tracking (raw frames are too jumpy).
        for k in 0..<bins { smooth[k] = framesSeen == 1 ? psd[k] : 0.7 * smooth[k] + 0.3 * psd[k] }
        if learning {
            // Not tracked while learning: the average is used when learning ends.
        } else if framesSeen <= 10 {
            for k in 0..<bins { noisePSD[k] = smooth[k] * Self.trackBias }
        } else {
            // Follows the quiet moments between words: falls quickly, creeps up
            // slowly (about 0.6 dB/s), so speech isn't mistaken for background.
            // Tracking quiet moments underestimates the average, hence the bias.
            for k in 0..<bins {
                let b = smooth[k] * Self.trackBias
                if b < noisePSD[k] {
                    noisePSD[k] = 0.85 * noisePSD[k] + 0.15 * b
                } else {
                    noisePSD[k] *= 1.0015
                }
            }
        }
        if finishLearn && learning {
            learning = false
            if learnCount > 0 {
                for k in 0..<bins { noisePSD[k] = learnSum[k] / Float(learnCount) }
            }
        }

        if !on {
            // Pass straight through with no delay.
            if wasEnabled { overlap = [Float](repeating: 0, count: h); wasEnabled = false }
            return
        }
        if !wasEnabled { wasEnabled = true; for k in 0..<bins { gains[k] = 1 } }

        // Gain per frequency: remove alpha × the background's share, not below the floor.
        let (alpha, floorDB) = strength.params
        let floorGain = pow(10, floorDB / 20)
        for k in 0..<bins {
            let g = 1 - alpha * noisePSD[k] / max(psd[k], 1e-20)
            raw[k] = max(floorGain, min(1, g))
        }
        // Smooth across neighbouring frequencies, and let gains fall slower than
        // they rise: both cut the "musical noise" warble of spectral subtraction.
        for k in 0..<bins {
            let a = raw[max(0, k - 1)], b = raw[k], c = raw[min(bins - 1, k + 1)]
            let s = 0.25 * a + 0.5 * b + 0.25 * c
            gains[k] = s >= gains[k] ? s : 0.6 * gains[k] + 0.4 * s
        }

        re[0] *= gains[0]
        im[0] *= gains[bins - 1]
        for k in 1..<(n / 2) { re[k] *= gains[k]; im[k] *= gains[k] }
        vDSP_DFT_Execute(inv, re, im, &evenIn, &oddIn)
        for i in 0..<(n / 2) {
            y[2 * i] = evenIn[i] * invScale * window[2 * i]
            y[2 * i + 1] = oddIn[i] * invScale * window[2 * i + 1]
        }
        // Overlap-add: the first half completes the previous window.
        for i in 0..<h {
            frame[i] = overlap[i] + y[i]
            overlap[i] = y[h + i]
        }
    }
}

// MARK: - Biquad

struct Biquad {
    var b0: Float, b1: Float, b2: Float, a1: Float, a2: Float
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    init(b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    /// Low-cut for rumble, handling noise and wind (RBJ cookbook, Q 0.707).
    static func highPass(cutoff: Float, sampleRate: Float) -> Biquad {
        let w0 = 2 * Float.pi * cutoff / sampleRate
        let alpha = sin(w0) / (2 * 0.7071)
        let c = cos(w0)
        let a0 = 1 + alpha
        return Biquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0,
                      a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    mutating func process(_ x: inout [Float]) {
        for i in 0..<x.count {
            let v = x[i]
            let out = b0 * v + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = v
            y2 = y1; y1 = out
            x[i] = out
        }
    }
}
