import Foundation
import os

/// A small wrapper around os_unfair_lock. Critical sections here are a few
/// memcpy-sized operations, so it's acceptable on the audio render thread.
final class UnfairLock {
    private let p: os_unfair_lock_t

    init() {
        p = .allocate(capacity: 1)
        p.initialize(to: os_unfair_lock())
    }

    deinit {
        p.deinitialize(count: 1)
        p.deallocate()
    }

    @inline(__always) func lock() { os_unfair_lock_lock(p) }
    @inline(__always) func unlock() { os_unfair_lock_unlock(p) }
}

/// Fixed-size Float ring buffer. Moves captured microphone samples from the
/// real-time input callback to the capture thread. Drops the oldest samples on overflow.
final class FloatRing {
    let capacity: Int
    private let lock = UnfairLock()
    private let buf: UnsafeMutablePointer<Float>
    private var readIndex = 0
    private var count = 0

    init(capacity: Int) {
        self.capacity = capacity
        buf = .allocate(capacity: capacity)
        buf.initialize(repeating: 0, count: capacity)
    }

    deinit { buf.deallocate() }

    func write(_ source: UnsafePointer<Float>, count n: Int) {
        guard n > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        var src = source
        var n = n
        if n > capacity { src += n - capacity; n = capacity }
        let overflow = count + n - capacity
        if overflow > 0 {
            readIndex = (readIndex + overflow) % capacity
            count -= overflow
        }
        var w = (readIndex + count) % capacity
        var remaining = n
        while remaining > 0 {
            let chunk = min(remaining, capacity - w)
            (buf + w).update(from: src, count: chunk)
            src += chunk
            remaining -= chunk
            w = (w + chunk) % capacity
        }
        count += n
    }

    func read(into dst: UnsafeMutablePointer<Float>, max: Int) -> Int {
        lock.lock(); defer { lock.unlock() }
        let n = min(max, count)
        var r = readIndex
        var done = 0
        while done < n {
            let chunk = min(n - done, capacity - r)
            (dst + done).update(from: buf + r, count: chunk)
            done += chunk
            r = (r + chunk) % capacity
        }
        readIndex = r
        count -= n
        return n
    }

    func clear() {
        lock.lock(); readIndex = 0; count = 0; lock.unlock()
    }
}

/// Per-peer adaptive jitter buffer (16 kHz mono Float).
///
/// - Starts playback once `target` samples are queued.
/// - When it runs dry mid-speech (a packet arrived late), it waits for `target`
///   again and raises `target` by 10 ms.
/// - Every 5 s without a hiccup it lowers `target` by 5 ms, down to 20 ms.
/// - If more than `target` + 60 ms piles up, it skips ahead to `target`, so a
///   delay burst never stays in the conversation.
final class JitterBuffer {
    struct Stats {
        var bufferedMs: Double
        var targetMs: Double
        var underruns: Int
        var talking: Bool
        var level: Float
    }

    private let lock = UnfairLock()
    private let capacity = 16_000
    private let buf: UnsafeMutablePointer<Float>
    private var readIndex = 0
    private var count = 0
    private var lastSeq: UInt32?
    private var buffering = true
    private var target = 640              // 40 ms
    private let minTarget = 320           // 20 ms
    private let maxTarget = 2_400         // 150 ms
    private let maxExtra = 960            // 60 ms
    private var lastPushNanos: UInt64 = 0
    private var pushesSinceUnderrun = 0
    private var underruns = 0
    private var level: Float = 0

    init() {
        buf = .allocate(capacity: capacity)
        buf.initialize(repeating: 0, count: capacity)
    }

    deinit { buf.deallocate() }

    func push(seq: UInt32, samples: [Int16]) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock(); defer { lock.unlock() }

        if let last = lastSeq {
            let delta = Int32(bitPattern: seq &- last)
            if delta <= 0 { return }                       // duplicate or arrived too late
            if delta > 1 && delta <= 5 {                   // lost packets: fill with silence
                writeSilenceLocked(Int(delta - 1) * Wire.frameSamples)
            }
        }
        lastSeq = seq

        var sum: Float = 0
        for s in samples {
            let v = Float(s) / 32_768
            sum += v * v
            writeOneLocked(v)
        }
        level = (sum / Float(max(samples.count, 1))).squareRoot()

        if count > target + maxExtra {
            let drop = count - target
            readIndex = (readIndex + drop) % capacity
            count -= drop
        }
        if buffering && count >= target { buffering = false }

        pushesSinceUnderrun += 1
        if pushesSinceUnderrun >= 500 && target > minTarget {
            target = max(minTarget, target - 80)
            pushesSinceUnderrun = 0
        }
        lastPushNanos = now
    }

    /// Called on the real-time render thread. Adds into `out`.
    func readAdd(into out: UnsafeMutablePointer<Float>, frames: Int) {
        lock.lock(); defer { lock.unlock() }
        if buffering { return }
        let n = min(frames, count)
        var r = readIndex
        for i in 0..<n {
            out[i] += buf[r]
            r += 1
            if r == capacity { r = 0 }
        }
        readIndex = r
        count -= n
        if n < frames {
            buffering = true
            // If audio arrived in the last 60 ms, the network was late (jitter).
            // Otherwise the talker stopped and the gate closed: not a network problem.
            let gap = DispatchTime.now().uptimeNanoseconds &- lastPushNanos
            if gap < 60_000_000 {
                underruns += 1
                target = min(maxTarget, target + 160)
                pushesSinceUnderrun = 0
            }
        }
    }

    func stats() -> Stats {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock(); defer { lock.unlock() }
        return Stats(bufferedMs: Double(count) / Wire.sampleRate * 1000,
                     targetMs: Double(target) / Wire.sampleRate * 1000,
                     underruns: underruns,
                     talking: lastPushNanos != 0 && now &- lastPushNanos < 250_000_000,
                     level: level)
    }

    private func writeOneLocked(_ v: Float) {
        if count == capacity {
            readIndex = (readIndex + 1) % capacity
            count -= 1
        }
        buf[(readIndex + count) % capacity] = v
        count += 1
    }

    private func writeSilenceLocked(_ n: Int) {
        for _ in 0..<n { writeOneLocked(0) }
    }
}

/// Mixes every peer's jitter buffer into the output.
final class PeerMixer {
    private let lock = UnfairLock()
    private var buffers: [UInt64: JitterBuffer] = [:]
    private var list: [JitterBuffer] = []
    private var gain: Float = 1

    var volume: Float {
        get { lock.lock(); defer { lock.unlock() }; return gain }
        set { lock.lock(); gain = newValue; lock.unlock() }
    }

    func push(peer: UInt64, seq: UInt32, samples: [Int16]) {
        lock.lock()
        let jb: JitterBuffer
        if let existing = buffers[peer] {
            jb = existing
        } else {
            jb = JitterBuffer()
            buffers[peer] = jb
            list.append(jb)
        }
        lock.unlock()
        jb.push(seq: seq, samples: samples)
    }

    func remove(peer: UInt64) {
        lock.lock()
        if let jb = buffers.removeValue(forKey: peer) {
            list.removeAll { $0 === jb }
        }
        lock.unlock()
    }

    func removeAll() {
        lock.lock(); buffers.removeAll(); list.removeAll(); lock.unlock()
    }

    func stats(peer: UInt64) -> JitterBuffer.Stats? {
        lock.lock()
        let jb = buffers[peer]
        lock.unlock()
        return jb?.stats()
    }

    /// Real-time render thread.
    func render(into out: UnsafeMutablePointer<Float>, frames: Int) {
        out.update(repeating: 0, count: frames)
        lock.lock()
        let current = list
        let g = gain
        lock.unlock()
        for jb in current { jb.readAdd(into: out, frames: frames) }
        for i in 0..<frames {
            out[i] = max(-1, min(1, out[i] * g))
        }
    }
}

/// Voice gate for an always-on mic: send only while someone is speaking, plus
/// 20 ms of lead-in so the start of a word isn't clipped and 400 ms of tail.
final class TransmitGate {
    private let lock = UnfairLock()
    private var _threshold: Float = -45
    private var _openMic = false
    private var _muted = false

    // Used only on the capture thread.
    private var hangover = 0
    private var preroll: [[Int16]] = []
    private let hangoverFrames = 40
    private let prerollFrames = 2
    private(set) var isOpen = false

    var threshold: Float {
        get { lock.lock(); defer { lock.unlock() }; return _threshold }
        set { lock.lock(); _threshold = newValue; lock.unlock() }
    }
    var openMic: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _openMic }
        set { lock.lock(); _openMic = newValue; lock.unlock() }
    }
    var muted: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _muted }
        set { lock.lock(); _muted = newValue; lock.unlock() }
    }

    func process(_ frame: [Int16], db: Float) -> [[Int16]] {
        lock.lock()
        let thr = _threshold, open = _openMic, mute = _muted
        lock.unlock()

        if mute {
            isOpen = false
            hangover = 0
            preroll.removeAll()
            return []
        }
        if open {
            isOpen = true
            return [frame]
        }
        if db >= thr {
            var out: [[Int16]] = []
            if !isOpen {
                out = preroll
                preroll.removeAll()
            }
            isOpen = true
            hangover = hangoverFrames
            out.append(frame)
            return out
        }
        if isOpen {
            hangover -= 1
            if hangover <= 0 { isOpen = false }
            return [frame]
        }
        preroll.append(frame)
        if preroll.count > prerollFrames { preroll.removeFirst() }
        return []
    }
}
