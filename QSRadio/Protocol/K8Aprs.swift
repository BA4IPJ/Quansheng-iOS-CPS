import Foundation

/// APRS / AX.25 组帧（对照 Android 端 k8_aprs_frame.dart 与 k8_radio_protocol.dart 的逻辑）
enum K8Aprs {

    // MARK: - 坐标编码
    /// K8 固定位置 DMS 编码：度*1_000_000 + 分(保留两位小数)*10_000。
    /// 例：35°41.52′ -> 35_000_000 + 415_200 = 35_415_200。
    static func fixedDMS(_ degrees: Double) -> UInt32 {
        let v = abs(degrees)
        var deg = floor(v)
        var minutes = (v - deg) * 60
        // 分的四舍五入可能进位到 60
        minutes = (minutes * 100).rounded() / 100
        if minutes >= 60 {
            deg += 1
            minutes = 0
        }
        let total = Int(deg) * 1_000_000 + Int((minutes * 10_000).rounded())
        return UInt32(max(0, total))
    }

    static func decodeFixedDMS(_ value: UInt32) -> Double {
        let deg = Double(value / 1_000_000)
        let minPart = Double(value % 1_000_000) / 10_000.0
        return deg + minPart / 60.0
    }

    // MARK: - APRS 负载

    /// APRS 位置信标信息字段：`!DDMM.mmN/DDDMM.mmE>注释`
    static func positionInfo(latitude: Double, longitude: Double, comment: String = "") -> String {
        let lat = latLonString(latitude, isLatitude: true)
        let lon = latLonString(longitude, isLatitude: false)
        return "!\(lat)/\(lon)>\(comment)"
    }

    private static func latLonString(_ value: Double, isLatitude: Bool) -> String {
        let hemisphere: String
        let v = abs(value)
        let deg = Int(v)
        let minutes = (v - Double(deg)) * 60
        if isLatitude {
            hemisphere = value >= 0 ? "N" : "S"
            return String(format: "%02d%05.2f%@", deg, minutes, hemisphere)
        } else {
            hemisphere = value >= 0 ? "E" : "W"
            return String(format: "%03d%05.2f%@", deg, minutes, hemisphere)
        }
    }

    /// APRS 文本消息：`:CALLSIGN  :消息`（目标呼号补空格到 9 位）
    static func messageInfo(target: String, text: String) -> String {
        var t = target.uppercased()
        if t.count > 9 { t = String(t.prefix(9)) }
        let padded = t.padding(toLength: 9, withPad: " ", startingAt: 0)
        return ":\(padded):\(text)"
    }

    // MARK: - AX.25 UI 帧

    static func addressField(call: String, ssid: UInt8, last: Bool) -> [UInt8] {
        let cleaned = call.uppercased().filter { $0.isLetter || $0.isNumber || $0 == "-" }
        var out: [UInt8] = []
        for b in cleaned.utf8.prefix(6) {
            out.append(b << 1)
        }
        while out.count < 6 { out.append(0x40) } // 空格左移一位
        var ssidByte: UInt8 = 0x60 | ((ssid & 0x0F) << 1)
        if last { ssidByte |= 0x01 }
        out.append(ssidByte)
        return out
    }

    /// 拆分呼号与 SSID：`BG1ABC-9` -> ("BG1ABC", 9)
    static func splitCall(_ raw: String) -> (String, UInt8) {
        let parts = raw.uppercased().split(separator: "-")
        let call = parts.first.map(String.init) ?? raw.uppercased()
        var ssid: UInt8 = 0
        if parts.count > 1, let n = UInt8(parts[1]), n <= 15 { ssid = n }
        return (call, ssid)
    }

    /// 构建 AX.25 UI 帧（无 FCS，K8 固件自行处理）。
    static func ax25UIFrame(destination: (call: String, ssid: UInt8),
                            source: (call: String, ssid: UInt8),
                            digipeaters: [(call: String, ssid: UInt8)],
                            info: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var addrs: [(String, UInt8)] = [destination, source] + digipeaters
        for i in 0..<addrs.count {
            let last = i == addrs.count - 1
            if i > 0 && i < addrs.count - 1 {
                // 中继地址标记 hasBeenRepeated 位（0x80）可选，这里不加，保持简单
            }
            out.append(contentsOf: addressField(call: addrs[i].0, ssid: addrs[i].1, last: last))
        }
        out.append(0x03) // UI
        out.append(0xF0) // PID: 无层 3 协议
        out.append(contentsOf: info)
        return out
    }

    /// APRS 位置信标的完整 AX.25 帧
    static func positionPacket(latitude: Double, longitude: Double,
                               source: (call: String, ssid: UInt8),
                               destination: (call: String, ssid: UInt8) = ("APRS", 0),
                               path: [(call: String, ssid: UInt8)] = [],
                               comment: String = "") -> [UInt8] {
        let info = positionInfo(latitude: latitude, longitude: longitude, comment: comment)
        return ax25UIFrame(destination: destination, source: source, digipeaters: path, info: Array(info.utf8))
    }

    /// APRS 文本消息的完整 AX.25 帧（发送方为对讲机自身，接收方为目标呼号）
    static func messagePacket(target: (call: String, ssid: UInt8),
                              text: String,
                              source: (call: String, ssid: UInt8),
                              path: [(call: String, ssid: UInt8)] = []) -> [UInt8] {
        let dest = target.call
        let targetStr = target.ssid == 0 ? dest : "\(dest)-\(target.ssid)"
        let info = messageInfo(target: targetStr, text: text)
        return ax25UIFrame(destination: (dest, target.ssid), source: source, digipeaters: path, info: Array(info.utf8))
    }

    /// 解析 APRSPath 设置字符串（如 "WIDE1-1,WIDE2-1" 或 "WIDE1-1, WIDE2-1*"）
    static func parsePath(_ raw: String) -> [(call: String, ssid: UInt8)] {
        raw.split(whereSeparator: { $0 == "," || $0 == " " })
            .map { token in
                var t = String(token).uppercased()
                if t.hasSuffix("*") { t.removeLast() }
                return splitCall(t)
            }
            .filter { !$0.call.isEmpty && $0.call != "WIDE" }
    }
}
