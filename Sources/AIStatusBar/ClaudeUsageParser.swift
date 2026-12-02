import Foundation

enum ClaudeUsageParser {
    // Два форматтера: API отдаёт resets_at и с дробными секундами, и без.
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    static func parse(_ data: Data) throws -> Usage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FetchError.badResponse("claude usage: not a JSON object")
        }
        return Usage(fiveHour: window(root["five_hour"]),
                     sevenDay: window(root["seven_day"]),
                     scoped: scopedLimits(root["limits"]))
    }

    /// Лимиты по моделям лежат не рядом с окнами, а в общем списке `limits`:
    /// `{"kind": "weekly_scoped", "percent": 57, "resets_at": "…",
    ///   "scope": {"model": {"display_name": "Fable"}}}`.
    /// Запись без имени модели или без процента пропускаем — показать её нечем.
    /// Имя модели — и подпись чипа, и его id в строке, и ключ прогноза расхода,
    /// поэтому повтор имени отбрасываем: остаётся первая запись.
    private static func scopedLimits(_ any: Any?) -> [ScopedLimit] {
        guard let limits = any as? [[String: Any]] else { return [] }
        var seen = Set<String>()
        return limits.compactMap { limit in
            guard limit["kind"] as? String == "weekly_scoped",
                  let scope = limit["scope"] as? [String: Any],
                  let model = scope["model"] as? [String: Any],
                  let name = model["display_name"] as? String, !name.isEmpty,
                  let percent = (limit["percent"] as? NSNumber)?.doubleValue, percent.isFinite,
                  seen.insert(name).inserted else { return nil }
            return ScopedLimit(label: name,
                               window: UsageWindow(utilization: percent,
                                                   resetsAt: date(limit["resets_at"])))
        }
    }

    private static func window(_ any: Any?) -> UsageWindow? {
        guard let d = any as? [String: Any] else { return nil }
        let raw = (d["utilization"] as? NSNumber)?.doubleValue ?? 0
        let util = raw.isFinite ? raw : 0
        return UsageWindow(utilization: util, resetsAt: date(d["resets_at"]))
    }

    private static func date(_ any: Any?) -> Date? {
        if let s = any as? String {
            return isoFractional.date(from: s) ?? isoPlain.date(from: s)
        }
        if let n = any as? NSNumber {
            return Date(timeIntervalSince1970: n.doubleValue)
        }
        return nil
    }
}
