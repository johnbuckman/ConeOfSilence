import Foundation

/// Audio travels as 16 kHz mono 16-bit PCM in 10 ms frames.
/// That is 256 kbit/s per talker: trivial for peer-to-peer Wi-Fi, and it avoids
/// the delay a codec would add. (Opus is a possible later addition.)
enum Wire {
    static let sampleRate: Double = 16_000
    static let frameSamples = 160          // 10 ms
    static let frameMs: Double = 10
}

enum PacketType: UInt8 {
    case hello = 1      // payload: UTF-8 display name
    case audio = 2      // payload: Int16 little-endian samples
    case keepalive = 3  // payload: empty
    case ping = 4       // payload: UInt64 sender uptime in ns
    case pong = 5       // payload: the ping's payload, echoed
    case bye = 6        // payload: empty
}

/// Header (16 bytes, little-endian):
///   0  UInt16 magic "AI"
///   2  UInt8  version
///   3  UInt8  type
///   4  UInt64 sender ID (random per app launch)
///   12 UInt32 sequence number (audio only)
struct Packet {
    static let magic: UInt16 = 0x4941
    static let version: UInt8 = 1
    static let headerSize = 16

    var type: PacketType
    var sender: UInt64
    var seq: UInt32
    var payload: Data

    func encode() -> Data {
        var d = Data(capacity: Packet.headerSize + payload.count)
        d.appendLE(Packet.magic)
        d.append(Packet.version)
        d.append(type.rawValue)
        d.appendLE(sender)
        d.appendLE(seq)
        d.append(payload)
        return d
    }

    static func decode(_ data: Data) -> Packet? {
        let b = [UInt8](data)
        guard b.count >= headerSize,
              readLE(b, 0, as: UInt16.self) == magic,
              b[2] == version,
              let type = PacketType(rawValue: b[3]) else { return nil }
        return Packet(type: type,
                      sender: readLE(b, 4, as: UInt64.self),
                      seq: readLE(b, 12, as: UInt32.self),
                      payload: Data(b[headerSize...]))
    }

    static func readLE<T: FixedWidthInteger>(_ b: [UInt8], _ offset: Int, as type: T.Type) -> T {
        var v: T = 0
        for i in 0..<MemoryLayout<T>.size {
            v |= T(b[offset + i]) << (8 * i)
        }
        return v
    }

    static func pcmPayload(_ samples: [Int16]) -> Data {
        var d = Data(count: samples.count * 2)
        d.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: Int16.self)
            for i in 0..<samples.count { p[i] = samples[i].littleEndian }
        }
        return d
    }

    static func pcmSamples(_ payload: Data) -> [Int16] {
        let n = payload.count / 2
        var out = [Int16](repeating: 0, count: n)
        payload.withUnsafeBytes { raw in
            for i in 0..<n {
                out[i] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))
            }
        }
        return out
    }

    static func uint64Payload(_ v: UInt64) -> Data {
        var d = Data()
        d.appendLE(v)
        return d
    }

    static func uint64(from payload: Data) -> UInt64? {
        let b = [UInt8](payload)
        guard b.count >= 8 else { return nil }
        return readLE(b, 0, as: UInt64.self)
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
