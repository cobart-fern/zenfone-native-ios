import Foundation

/// Wire protocol shared with the Zenfone sender. All integers are big-endian.
/// Header is 32 bytes, payload is at most 1200 bytes, UDP port 8767.
enum ZID {
    static let port: UInt16 = 8767
    static let headerSize = 32
    static let maxPayload = 1200
    static let magic: [UInt8] = [0x5A, 0x49, 0x44, 0x31] // "ZID1"
    static let version: UInt8 = 1

    enum MessageType: UInt8 {
        case hello = 1
        case welcome = 2
        case video = 3
        case ping = 4
        case pong = 5
        case touch = 6
        case keyframeReq = 7
        case stats = 8
        case bye = 9
    }

    struct Header {
        var type: MessageType
        var flags: UInt8
        var frameId: UInt32
        var fragIdx: UInt16
        var fragCount: UInt16
        var payloadLen: UInt16
        var width: UInt16
        var height: UInt16
        var sendElapsedMs: UInt64

        var isKeyframe: Bool { flags & 0x01 != 0 }
    }

    /// Monotonic clock in milliseconds (client side).
    static func nowMs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }

    static func makePacket(type: MessageType,
                           flags: UInt8 = 0,
                           frameId: UInt32 = 0,
                           fragIdx: UInt16 = 0,
                           // Spec: non-VIDEO packets carry fragCount 1.
                           // The Android parser drops fragCount < 1, so
                           // defaulting to 0 would silently kill HELLO.
                           fragCount: UInt16 = 1,
                           width: UInt16 = 0,
                           height: UInt16 = 0,
                           payload: [UInt8] = []) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(headerSize + payload.count)
        out.append(contentsOf: magic)
        out.append(version)
        out.append(type.rawValue)
        out.append(flags)
        out.append(0) // reserved
        appendU32(&out, frameId)
        appendU16(&out, fragIdx)
        appendU16(&out, fragCount)
        appendU16(&out, UInt16(min(payload.count, maxPayload)))
        appendU16(&out, width)
        appendU16(&out, height)
        appendU16(&out, 0) // reserved
        appendU64(&out, nowMs())
        out.append(contentsOf: payload.prefix(maxPayload))
        return out
    }

    /// Returns header + payload, or nil if the datagram is not a valid ZID1 packet.
    static func parse(_ bytes: [UInt8]) -> (header: Header, payload: [UInt8])? {
        guard bytes.count >= headerSize else { return nil }
        guard Array(bytes[0..<4]) == magic else { return nil }
        guard bytes[4] == version else { return nil }
        guard let type = MessageType(rawValue: bytes[5]) else { return nil }
        let payloadLen = Int(readU16(bytes, 16))
        // Strict, mirroring the Android parser: payloadLen must match the
        // datagram length exactly and the fragment range must be sane.
        guard payloadLen <= maxPayload, bytes.count == headerSize + payloadLen else { return nil }
        let fragIdx = readU16(bytes, 12)
        let fragCount = readU16(bytes, 14)
        guard fragCount >= 1, fragIdx < fragCount else { return nil }
        let header = Header(
            type: type,
            flags: bytes[6],
            frameId: readU32(bytes, 8),
            fragIdx: fragIdx,
            fragCount: fragCount,
            payloadLen: UInt16(payloadLen),
            width: readU16(bytes, 18),
            height: readU16(bytes, 20),
            sendElapsedMs: readU64(bytes, 24)
        )
        let payload = Array(bytes[headerSize..<(headerSize + payloadLen)])
        return (header, payload)
    }

    // MARK: - Big-endian helpers

    static func appendU16(_ out: inout [UInt8], _ v: UInt16) {
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    }

    static func appendU32(_ out: inout [UInt8], _ v: UInt32) {
        out.append(UInt8((v >> 24) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    }

    static func appendU64(_ out: inout [UInt8], _ v: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            out.append(UInt8((v >> UInt64(shift)) & 0xFF))
        }
    }

    static func appendF32(_ out: inout [UInt8], _ v: Float) {
        appendU32(&out, v.bitPattern)
    }

    static func readU16(_ b: [UInt8], _ o: Int) -> UInt16 {
        (UInt16(b[o]) << 8) | UInt16(b[o + 1])
    }

    static func readU32(_ b: [UInt8], _ o: Int) -> UInt32 {
        (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
    }

    static func readU64(_ b: [UInt8], _ o: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(b[o + i]) }
        return v
    }

    // MARK: - Payload builders / parsers

    static func helloPayload(code: String) -> [UInt8] {
        Array("code=\(code)".utf8)
    }

    static func pingPayload(seq: UInt32, clientMs: UInt64) -> [UInt8] {
        var p: [UInt8] = []
        appendU32(&p, seq)
        appendU64(&p, clientMs)
        return p
    }

    /// PONG payload: seq u32 + clientMs u64 + serverMs u64 (20 bytes).
    static func parsePong(_ payload: [UInt8]) -> (seq: UInt32, clientMs: UInt64, serverMs: UInt64)? {
        guard payload.count >= 20 else { return nil }
        return (readU32(payload, 0), readU64(payload, 4), readU64(payload, 12))
    }

    enum TouchAction: UInt8 {
        case down = 0
        case move = 1
        case up = 2
        case cancel = 3
        case hover = 4
    }

    /// TOUCH payload is exactly 28 bytes.
    static func touchPayload(action: TouchAction,
                             pointerType: UInt8, // 0 touch, 1 mouse
                             buttons: UInt8,
                             xNorm: Float,
                             yNorm: Float,
                             seq: UInt32,
                             clientMs: UInt64) -> [UInt8] {
        var p: [UInt8] = []
        p.reserveCapacity(28)
        p.append(action.rawValue)
        p.append(pointerType)
        p.append(buttons)
        p.append(0) // reserved
        appendF32(&p, xNorm)
        appendF32(&p, yNorm)
        appendU32(&p, seq)
        appendU32(&p, 0) // padding: clientMs is at offset 20
        appendU64(&p, clientMs)
        return p
    }

    /// Parses "k=v;k=v" UTF-8 payloads (WELCOME / STATS).
    static func parseKeyValues(_ payload: [UInt8]) -> [String: String] {
        guard let text = String(bytes: payload, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        for part in text.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.count == 2 {
                result[String(kv[0])] = String(kv[1])
            }
        }
        return result
    }
}
