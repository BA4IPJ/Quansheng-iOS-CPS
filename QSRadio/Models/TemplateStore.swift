import Foundation
import Observation

/// 参数模板：把当前内存中的所有页保存为 JSON 文件（地址 -> Base64 数据）
struct RadioTemplate: Codable, Identifiable {
    var id: String { fileName }
    var fileName: String
    var name: String
    var model: String
    var createdAt: Date
    var pages: [String: String]   // "0x00000000": base64(128 bytes)
}

enum TemplateStore {
    static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Templates", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func list() -> [RadioTemplate] {
        let dir = directory
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var out: [RadioTemplate] = []
        for url in files where url.pathExtension.lowercased() == "json" {
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pages = obj["pages"] as? [String: String] else { continue }
            let model = obj["model"] as? String ?? "K8"
            let name = obj["name"] as? String ?? url.deletingPathExtension().lastPathComponent
            let ts = (obj["createdAt"] as? Double) ?? 0
            out.append(RadioTemplate(fileName: url.lastPathComponent, name: name, model: model,
                                     createdAt: Date(timeIntervalSince1970: ts), pages: pages))
        }
        return out.sorted { $0.createdAt > $1.createdAt }
    }

    static func url(for fileName: String) -> URL {
        directory.appendingPathComponent(fileName)
    }

    @discardableResult
    static func save(name: String, store: RadioStore) throws -> URL {
        var pages: [String: String] = [:]
        for (addr, bytes) in store.pages {
            pages[String(format: "0x%08X", addr)] = Data(bytes).base64EncodedString()
        }
        let safeName = name.isEmpty ? "template" : name.replacingOccurrences(of: "/", with: "_")
        let ts = Int(Date().timeIntervalSince1970)
        let fileName = "\(safeName)_\(ts).json"
        let obj: [String: Any] = [
            "name": name.isEmpty ? "template" : name,
            "model": store.schema.deviceModel,
            "createdAt": Date().timeIntervalSince1970,
            "pages": pages
        ]
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        let url = directory.appendingPathComponent(fileName)
        try data.write(to: url, options: .atomic)
        return url
    }

    static func delete(_ template: RadioTemplate) {
        try? FileManager.default.removeItem(at: url(for: template.fileName))
    }

    static func apply(_ template: RadioTemplate, to store: RadioStore) -> Int {
        var count = 0
        for (addrStr, b64) in template.pages {
            let hex = addrStr.hasPrefix("0x") ? String(addrStr.dropFirst(2)) : addrStr
            guard let addr = UInt32(hex, radix: 16), let data = Data(base64Encoded: b64) else { continue }
            store.storePage(RadioStore.align(addr), bytes: [UInt8](data))
            store.dirtyPages.insert(RadioStore.align(addr))
            count += 1
        }
        return count
    }

    /// 导入外部模板文件（.json），复制到模板目录
    @discardableResult
    static func importFile(from source: URL) -> String? {
        guard source.startAccessingSecurityScopedResource() != false || FileManager.default.isReadableFile(atPath: source.path) else { return nil }
        defer { source.stopAccessingSecurityScopedResource() }
        guard let data = try? Data(contentsOf: source),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pages = obj["pages"] as? [String: String], !pages.isEmpty else { return nil }
        let baseName = obj["name"] as? String ?? source.deletingPathExtension().lastPathComponent
        var fileName = source.lastPathComponent
        var idx = 1
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(fileName).path) {
            fileName = "\(source.deletingPathExtension().lastPathComponent)_\(idx).json"
            idx += 1
        }
        var newObj = obj
        newObj["name"] = baseName
        if newObj["createdAt"] == nil { newObj["createdAt"] = Date().timeIntervalSince1970 }
        if let out = try? JSONSerialization.data(withJSONObject: newObj, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: directory.appendingPathComponent(fileName), options: .atomic)
            return fileName
        }
        return nil
    }
}
