import Foundation

/// K8 协议 CRC16（与 Android 版 K8Crc.compute 一致）
/// 初值 0xFFFF，多项式 0x8408（反向），逐字节异或后右移 8 次，结果取反。
/// 覆盖范围（按 Android K8FrameCodec.encode/decode）：仅 payload（offset 8 .. 8+payloadLen）。
/// 为兼容真机固件差异，另支持 offset 4 起算与含帧头起算两种模式，由传输探针选定。
enum K8Crc {
    static func compute<S: Sequence>(_ bytes: S) -> UInt16 where S.Element == UInt8 {
        var crc: UInt16 = 0xFFFF
        for b in bytes {
            crc ^= UInt16(b)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0x8408
                } else {
                    crc >>= 1
                }
            }
        }
        return ~crc
    }
}

/// K8 协议帧：AB CD | bodyLen(u16 LE = payloadLen + 4) | type(u16 LE) | payloadLen(u16 LE) | payload | CRC16(u16 LE) | DC BA
struct K8Frame: Equatable {
    let type: UInt16
    let payload: [UInt8]

    var hexDescription: String {
        "type=\(type) len=\(payload.count)"
    }
}

enum K8FrameCodec {
    static let header: [UInt8] = [0xAB, 0xCD]
    static let tail: [UInt8] = [0xDC, 0xBA]
    static let minFrameLength = 12
    /// CRC 覆盖范围：payloadOnly（Android 汇编） / fromOffset4 / fromHeader
    enum CrcScope: Int {
        case payloadOnly = 0
        case fromOffset4 = 1
        case fromHeader = 2
        var label: String {
            switch self {
            case .payloadOnly: return "payload"
            case .fromOffset4: return "off4"
            case .fromHeader: return "header"
            }
        }
    }
    /// 真机（UV-K10 Pro 固件 8.01.53）实测命中：CRC 从 type 字段（offset 4）起算
    static var crcScopeDefault: CrcScope = .fromOffset4

    private static func crcStart(_ scope: CrcScope) -> Int {
        switch scope {
        case .payloadOnly: return 8
        case .fromOffset4: return 4
        case .fromHeader: return 0
        }
    }

    /// 编码一帧。总长度 = payload.count + 12
    static func encode(type: UInt16, payload: [UInt8], crcScope: CrcScope? = nil) -> [UInt8] {
        let scope = crcScope ?? crcScopeDefault
        precondition(payload.count <= 0xFFF0, "K8 frame payload too long")
        var out = [UInt8]()
        out.reserveCapacity(payload.count + 12)
        let bodyLen = UInt16(truncatingIfNeeded: payload.count + 4)
        let plen = UInt16(truncatingIfNeeded: payload.count)
        out.append(contentsOf: header)
        out.append(UInt8(bodyLen & 0xFF))
        out.append(UInt8(bodyLen >> 8))
        out.append(UInt8(type & 0xFF))
        out.append(UInt8(type >> 8))
        out.append(UInt8(plen & 0xFF))
        out.append(UInt8(plen >> 8))
        out.append(contentsOf: payload)
        let crc = K8Crc.compute(out[crcStart(scope)..<(8 + payload.count)])
        out.append(UInt8(crc & 0xFF))
        out.append(UInt8(crc >> 8))
        out.append(contentsOf: tail)
        return out
    }

    /// 解码完整帧数据；校验头尾、长度与 CRC（CRC==0xFFFF 时按原实现跳过校验）。
    /// 依次按当前 scope 及全部候选 scope 验证，提升真机兼容度。
    static func decode(_ data: [UInt8]) -> K8Frame? {
        guard data.count >= minFrameLength,
              data[0] == header[0], data[1] == header[1],
              data[data.count - 2] == tail[0], data[data.count - 1] == tail[1] else {
            return nil
        }
        let bodyLen = Int(data[2]) | (Int(data[3]) << 8)
        let type = UInt16(data[4]) | (UInt16(data[5]) << 8)
        let payloadLen = Int(data[6]) | (Int(data[7]) << 8)
        guard data.count == payloadLen + 12, bodyLen == payloadLen + 4 else { return nil }
        let payload = Array(data[8..<(8 + payloadLen)])
        let crcField = UInt16(data[8 + payloadLen]) | (UInt16(data[9 + payloadLen]) << 8)
        if crcField != 0xFFFF {
            let scopes = [crcScopeDefault, .payloadOnly, .fromOffset4, .fromHeader]
            let ok = scopes.contains { scope in
                K8Crc.compute(data[crcStart(scope)..<(8 + payloadLen)]) == crcField
            }
            guard ok else { return nil }
        }
        return K8Frame(type: type, payload: payload)
    }

    /// BLE 通知是字节流，需要按帧头/长度切分；处理半包、粘包与噪声字节。
    struct StreamParser {
        private var buffer: [UInt8] = []
        private let maxBuffer = 4096

        mutating func reset() { buffer.removeAll(keepingCapacity: true) }

        mutating func feed(_ chunk: [UInt8]) -> [K8Frame] {
            buffer.append(contentsOf: chunk)
            if buffer.count > maxBuffer {
                buffer.removeFirst(buffer.count - maxBuffer)
            }
            var frames: [K8Frame] = []
            var index = 0
            while index + 8 <= buffer.count {
                if buffer[index] == 0xAB && buffer[index + 1] == 0xCD {
                    let payloadLen = Int(buffer[index + 6]) | (Int(buffer[index + 7]) << 8)
                    let total = payloadLen + 12
                    // 合理性保护：协议单帧 payload 上限 512
                    if payloadLen > 512 {
                        index += 1
                        continue
                    }
                    if index + total > buffer.count { break }
                    let candidate = Array(buffer[index..<(index + total)])
                    if let frame = K8FrameCodec.decode(candidate) {
                        frames.append(frame)
                        index += total
                        continue
                    } else {
                        index += 1
                        continue
                    }
                } else {
                    index += 1
                }
            }
            if index > 0 {
                buffer.removeFirst(index)
            }
            return frames
        }
    }
}

// MARK: - 小端读写辅助

extension Array where Element == UInt8 {
    func u16LE(_ offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func u32LE(_ offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        return UInt32(self[offset]) | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16) | (UInt32(self[offset + 3]) << 24)
    }

    mutating func putU16LE(_ value: UInt16, at offset: Int) {
        guard offset + 2 <= count else { return }
        self[offset] = UInt8(value & 0xFF)
        self[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    mutating func putU32LE(_ value: UInt32, at offset: Int) {
        guard offset + 4 <= count else { return }
        self[offset] = UInt8(value & 0xFF)
        self[offset + 1] = UInt8((value >> 8) & 0xFF)
        self[offset + 2] = UInt8((value >> 16) & 0xFF)
        self[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    func hexString() -> String {
        map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}
