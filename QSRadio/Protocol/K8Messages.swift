import Foundation

/// K8 协议消息类型（来自 Android 端 k8_messages.dart 反汇编还原）
enum K8MsgType {
    static let connectionRequest: UInt16 = 700      // 0x2BC 握手/状态/定位
    static let connectionResponse: UInt16 = 701     // 0x2BD
    static let readRequest: UInt16 = 707            // 0x2C3
    static let readResponse: UInt16 = 708           // 0x2C4
    static let writeRequest: UInt16 = 709           // 0x2C5
    static let writeResponse: UInt16 = 710          // 0x2C6
    static let aprsSendRequest: UInt16 = 733        // 0x2DD 发送 APRS/AX.25 数据包
    static let aprsSendResponse: UInt16 = 734       // 0x2DE
    static let reboot: UInt16 = 1501                // 0x5DD
}

struct K8ConnectionInfo {
    var versionString: String
    var paramsVersion: UInt32
    var randCode: UInt32
    var uuid: UInt32
    var raw: [UInt8] = []

    var hexDump: String { raw.hexString() }
}

struct K8ReadResult {
    var address: UInt32
    var data: [UInt8]
}

enum K8MessageError: LocalizedError {
    case badLength(String, expected: Int, actual: Int)
    case unexpectedType(expected: UInt16, actual: UInt16)
    case addressMismatch(expected: UInt32, actual: UInt32)
    case malformed(String)

    var errorDescription: String? {
        switch self {
        case let .badLength(what, e, a): return "K8 \(what) 长度不匹配: 期望 \(e)，实际 \(a)"
        case let .unexpectedType(e, a): return "K8 消息类型不匹配: 期望 \(e)，实际 \(a)"
        case let .addressMismatch(e, a): return String(format: "K8 地址不匹配: 期望 0x%X，实际 0x%X", e, a)
        case let .malformed(s): return "K8 消息格式错误: \(s)"
        }
    }
}

enum K8Messages {

    // MARK: - 握手 / 连接状态 (700 -> 701)

    /// 握手请求 payload 48 字节：
    /// [0..3] magicCode, [4..7] 时间戳(UTC 秒), [8] 类型标志, [11] 保留 0,
    /// [12..15] 纬度(固定 DMS，仅定位上报), [16..19] 经度, [20..23] 保留。
    /// 其余字节为 0（原实现中为随机/会话字段，设备握手不强制校验）。
    static func connectionRequestFrame(magic: UInt32, time: UInt32, flag8: UInt8 = 0) -> [UInt8] {
        var payload = [UInt8](repeating: 0, count: 48)
        payload.putU32LE(magic, at: 0)
        payload.putU32LE(time, at: 4)
        payload[8] = flag8
        return K8FrameCodec.encode(type: K8MsgType.connectionRequest, payload: payload)
    }

    /// 定位上报：沿用 700 帧，[8]=1 表示定位同步。
    /// latFixed/lonFixed 为 K8 固定 DMS 编码（度*1e6 + 分*1e4）。
    static func locationReportFrame(latFixed: UInt32, lonFixed: UInt32, time: UInt32) -> [UInt8] {
        var payload = [UInt8](repeating: 0, count: 48)
        payload[8] = 1
        payload.putU32LE(time, at: 4)
        payload.putU32LE(latFixed, at: 12)
        payload.putU32LE(lonFixed, at: 16)
        return K8FrameCodec.encode(type: K8MsgType.connectionRequest, payload: payload)
    }

    static func parseConnectionResponse(_ frame: K8Frame) throws -> K8ConnectionInfo {
        guard frame.type == K8MsgType.connectionResponse else {
            throw K8MessageError.unexpectedType(expected: K8MsgType.connectionResponse, actual: frame.type)
        }
        let p = frame.payload
        // 版本字符串：payload 前部可打印 ASCII 串
        let version = extractPrintableVersion(p)
        var info = K8ConnectionInfo(versionString: version, paramsVersion: 0, randCode: 0, uuid: 0, raw: p)
        if p.count >= 0x2C {
            info.paramsVersion = p.u32LE(0x24)
            info.uuid = p.u32LE(0x28)
            info.randCode = p.u32LE(0x2C)
        }
        return info
    }

    private static func extractPrintableVersion(_ payload: [UInt8]) -> String {
        var best = ""
        var current: [UInt8] = []
        for b in payload {
            if b >= 0x20 && b < 0x7F {
                current.append(b)
            } else {
                if current.count > best.count, let s = String(bytes: current, encoding: .ascii) {
                    best = s
                }
                current.removeAll()
            }
        }
        if current.count > best.count, let s = String(bytes: current, encoding: .ascii) {
            best = s
        }
        return best.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 读参数 (707 -> 708)

    /// 读请求 payload 24 字节：[0..3] 地址(u32 LE), [4..5] 长度(u16 LE, 最大 128), [6..7]=0, [8..11] 会话 magicCode。
    static func readRequestFrame(address: UInt32, length: UInt16, magic: UInt32) -> [UInt8] {
        var payload = [UInt8](repeating: 0, count: 24)
        payload.putU32LE(address, at: 0)
        payload.putU16LE(length, at: 4)
        payload.putU32LE(magic, at: 8)
        return K8FrameCodec.encode(type: K8MsgType.readRequest, payload: payload)
    }

    /// 读响应 payload：[0..3] 地址, [4..5] 数据长度, [6..7] 状态, [8...] 数据。
    static func parseReadResponse(_ frame: K8Frame, expectedAddress: UInt32) throws -> K8ReadResult {
        guard frame.type == K8MsgType.readResponse else {
            throw K8MessageError.unexpectedType(expected: K8MsgType.readResponse, actual: frame.type)
        }
        let p = frame.payload
        guard p.count >= 8 else { throw K8MessageError.malformed("读响应长度不足: \(p.count)") }
        let address = p.u32LE(0)
        let declared = Int(p.u16LE(4))
        guard address == expectedAddress else {
            throw K8MessageError.addressMismatch(expected: expectedAddress, actual: address)
        }
        guard p.count >= 8 + declared else {
            throw K8MessageError.badLength("读响应数据", expected: 8 + declared, actual: p.count)
        }
        return K8ReadResult(address: address, data: Array(p[8..<(8 + declared)]))
    }

    // MARK: - 写参数 (709 -> 710)

    /// 写请求 payload = 12 + data.count：[0..3] 地址, [4..5] 数据长度, [6]=0, [7]=0, [8..11] 会话 magicCode, [12...] 数据。
    /// data 最大 128 字节。
    static func writeRequestFrame(address: UInt32, data: [UInt8], magic: UInt32) -> [UInt8] {
        var payload = [UInt8](repeating: 0, count: 12 + data.count)
        payload.putU32LE(address, at: 0)
        payload.putU16LE(UInt16(data.count), at: 4)
        payload.putU32LE(magic, at: 8)
        for (i, b) in data.enumerated() { payload[12 + i] = b }
        return K8FrameCodec.encode(type: K8MsgType.writeRequest, payload: payload)
    }

    /// 写响应 payload 4 字节：地址(u16 LE) + 结果状态(u16 LE)。
    static func parseWriteResponse(_ frame: K8Frame, expectedAddress: UInt32) throws -> UInt16 {
        guard frame.type == K8MsgType.writeResponse else {
            throw K8MessageError.unexpectedType(expected: K8MsgType.writeResponse, actual: frame.type)
        }
        let p = frame.payload
        guard p.count >= 4 else { throw K8MessageError.badLength("写响应", expected: 4, actual: p.count) }
        let addr = UInt32(p.u16LE(0))
        let status = p.u16LE(2)
        // 协议中写响应地址为 u16，而请求地址为 u32；仅比较低 16 位。
        guard (addr & 0xFFFF) == (expectedAddress & 0xFFFF) else {
            throw K8MessageError.addressMismatch(expected: expectedAddress, actual: addr)
        }
        return status
    }

    /// 预读响应帧中的地址（当无法匹配请求地址时用于定位超时/错位响应）。
    static func peekResponseAddress(_ payload: [UInt8]) -> UInt32? {
        guard payload.count >= 4 else { return nil }
        return UInt32(payload.u16LE(0))
    }

    // MARK: - APRS / AX.25 数据包发送 (733 -> 734)

    /// 发送请求 payload 固定 264 字节：[0..1] AX.25 包长度, [2..3]=0, [4...] AX.25 数据包（≤128 字节）。
    static func aprsSendRequestFrame(packet: [UInt8]) -> [UInt8] {
        var payload = [UInt8](repeating: 0, count: 264)
        payload.putU16LE(UInt16(packet.count), at: 0)
        for (i, b) in packet.enumerated() where 4 + i < 264 { payload[4 + i] = b }
        return K8FrameCodec.encode(type: K8MsgType.aprsSendRequest, payload: payload)
    }

    static func parseAprsSendResponse(_ frame: K8Frame) throws -> UInt16 {
        guard frame.type == K8MsgType.aprsSendResponse else {
            throw K8MessageError.unexpectedType(expected: K8MsgType.aprsSendResponse, actual: frame.type)
        }
        return frame.payload.u16LE(0)
    }

    // MARK: - 重启 (1501)

    static func rebootFrame() -> [UInt8] {
        K8FrameCodec.encode(type: K8MsgType.reboot, payload: [])
    }
}
