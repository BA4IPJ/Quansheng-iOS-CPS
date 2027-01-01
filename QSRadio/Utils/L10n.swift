import Foundation

/// 轻量本地化：直接复用 Android 版自带的中英文翻译资源 (zh.json / en.json)
enum L10n {
    /// 用户设置：system / zh / en
    static var preference: String {
        get { UserDefaults.standard.string(forKey: "app.language") ?? "system" }
        set { UserDefaults.standard.set(newValue, forKey: "app.language") }
    }

    private static var dicts: [String: [String: String]] = [:]

    static var currentLanguage: String {
        switch preference {
        case "zh": return "zh"
        case "en": return "en"
        default:
            let sys = Locale.preferredLanguages.first ?? "zh-Hans"
            return sys.hasPrefix("zh") ? "zh" : "en"
        }
    }

    private static func loadIfNeeded() {
        guard dicts.isEmpty else { return }
        for lang in ["zh", "en"] {
            guard let url = Bundle.main.url(forResource: lang, withExtension: "json"),
                  let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            var flat: [String: String] = [:]
            func flatten(_ dict: [String: Any], _ prefix: String) {
                for (k, v) in dict {
                    let key = prefix.isEmpty ? k : "\(prefix).\(k)"
                    if let sub = v as? [String: Any] {
                        flatten(sub, key)
                    } else if let s = v as? String {
                        flat[key] = s
                    }
                }
            }
            flatten(obj, "")
            dicts[lang] = flat
        }
    }

    static func t(_ key: String) -> String? {
        loadIfNeeded()
        let lang = currentLanguage
        if let s = dicts[lang]?[key] { return s }
        if let s = dicts["zh"]?[key] { return s }
        if let s = dicts["en"]?[key] { return s }
        return nil
    }

    /// 取翻译并替换 {} 占位符
    static func format(_ key: String, _ args: [String]) -> String? {
        guard var s = t(key) else { return nil }
        for a in args {
            if let r = s.range(of: "{}") {
                s.replaceSubrange(r, with: a)
            } else { break }
        }
        return s
    }

    static func s(_ key: String, _ fallback: String? = nil) -> String {
        if let v = t(key) { return v }
        return fallback ?? key
    }

    static func formatOr(_ key: String, _ fallback: String, _ args: [String]) -> String {
        if let v = format(key, args) { return v }
        // 没有该翻译键时，回退文案同样需要替换 {} 占位符，否则界面会出现字面量 "{}"
        var s = fallback
        for a in args {
            if let r = s.range(of: "{}") {
                s.replaceSubrange(r, with: a)
            } else { break }
        }
        return s
    }
}
