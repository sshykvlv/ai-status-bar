import Foundation

struct GoogleParsedUsage: Equatable {
    let usage: Usage
    let email: String?
    let plan: String?
}

struct GoogleParsedQuotaSnapshot: Equatable {
    let writtenAt: Date
    let usage: Usage
}

enum GoogleUsageParser {
    private enum Group: String, CaseIterable {
        case gemini = "Gemini"
        case claudeGPT = "Claude/GPT"
    }

    private enum Window {
        case fiveHour
        case sevenDay
    }

    private struct Candidate {
        let group: Group
        let window: Window
        let value: UsageWindow
    }

    static func parseSummary(_ data: Data) throws -> Usage {
        let root = try json(from: data, context: "quota summary")
        var candidates: [Candidate] = []
        collectSummary(root, context: [], into: &candidates)

        let details = Group.allCases.compactMap { group -> UsageDetail? in
            let groupCandidates = candidates.filter { $0.group == group }
            guard !groupCandidates.isEmpty else { return nil }
            return UsageDetail(
                name: group.rawValue,
                fiveHour: worst(groupCandidates.filter { $0.window == .fiveHour }.map(\.value)),
                sevenDay: worst(groupCandidates.filter { $0.window == .sevenDay }.map(\.value))
            )
        }
        return Usage(
            fiveHour: worst(details.compactMap(\.fiveHour)),
            sevenDay: worst(details.compactMap(\.sevenDay)),
            details: details.isEmpty ? nil : details
        )
    }

    static func parseUserStatus(_ data: Data) throws -> GoogleParsedUsage {
        let root = try json(from: data, context: "user status")
        let userStatus = findDictionary(named: "userstatus", in: root) ?? (root as? [String: Any]) ?? [:]
        var windows: [UsageWindow] = []
        collectQuotaInfo(userStatus, insideQuotaInfo: false, into: &windows)
        let usage = Usage(fiveHour: worst(windows), sevenDay: nil)
        return GoogleParsedUsage(
            usage: usage,
            email: firstString(in: userStatus, keys: ["email", "useremail"]),
            plan: firstString(in: userStatus, keys: ["plan", "planname", "subscription", "subscriptionname"])
        )
    }

    static func parseQuotaSnapshot(_ data: Data, now: Date) throws -> GoogleParsedQuotaSnapshot {
        guard let root = try json(from: data, context: "quota snapshot") as? [String: Any],
              let writtenAtValue = root["written_at"],
              let writtenAtSeconds = numeric(writtenAtValue),
              let quota = root["quota"] as? [String: Any] else {
            throw FetchError.badResponse("Antigravity quota snapshot: invalid schema")
        }
        let writtenAt = Date(timeIntervalSince1970: writtenAtSeconds)

        func bucket(_ key: String) -> UsageWindow? {
            guard let value = quota[key] as? [String: Any],
                  value["disabled"] as? Bool != true,
                  let remaining = fraction(in: value),
                  (0...1).contains(remaining) else { return nil }

            let explicitReset = resetDate(in: value)
            let relativeReset = number(in: value, keys: ["resetinseconds"])
                .map { writtenAt.addingTimeInterval($0) }
            // agy шлёт reset_time = 1970-01-01 для окна, которое ещё не начато (живой снимок 01.12.2026,
            // бакеты 3p-*: remaining 1.0) — это «полное окно без таймера», а не устаревшие данные.
            let unstarted = explicitReset.map { $0.timeIntervalSince1970 < 86_400 } ?? false
            if unstarted { return UsageWindow(utilization: (1 - remaining) * 100, resetsAt: nil) }
            let reset = explicitReset ?? relativeReset
            if let reset, reset <= now { return nil }
            return UsageWindow(utilization: (1 - remaining) * 100, resetsAt: reset)
        }

        let definitions: [(Group, String, String)] = [
            (.gemini, "gemini-5h", "gemini-weekly"),
            (.claudeGPT, "3p-5h", "3p-weekly"),
        ]
        let details = definitions.compactMap { group, fiveHourKey, sevenDayKey -> UsageDetail? in
            guard quota[fiveHourKey] != nil || quota[sevenDayKey] != nil else { return nil }
            return UsageDetail(name: group.rawValue,
                               fiveHour: bucket(fiveHourKey),
                               sevenDay: bucket(sevenDayKey))
        }
        let usage = Usage(fiveHour: worst(details.compactMap(\.fiveHour)),
                          sevenDay: worst(details.compactMap(\.sevenDay)),
                          details: details.isEmpty ? nil : details)
        return GoogleParsedQuotaSnapshot(writtenAt: writtenAt, usage: usage)
    }

    private static func collectSummary(_ value: Any, context: [String], into result: inout [Candidate]) {
        if let array = value as? [Any] {
            for item in array { collectSummary(item, context: context, into: &result) }
            return
        }
        guard let dictionary = value as? [String: Any] else { return }

        let labels = dictionary.compactMap { key, value -> String? in
            let normalized = normalize(key)
            guard ["name", "displayname", "groupname", "label", "title", "window", "windowname", "period"].contains(normalized),
                  let string = value as? String else { return nil }
            return string
        }
        let localContext = context + labels
        if let remaining = fraction(in: dictionary),
           (0...1).contains(remaining),
           let group = classifyGroup(localContext),
           let window = classifyWindow(localContext) {
            result.append(Candidate(
                group: group,
                window: window,
                value: UsageWindow(utilization: (1 - remaining) * 100,
                                   resetsAt: resetDate(in: dictionary))
            ))
        }

        for (key, child) in dictionary {
            collectSummary(child, context: localContext + [key], into: &result)
        }
    }

    private static func collectQuotaInfo(_ value: Any, insideQuotaInfo: Bool,
                                         into result: inout [UsageWindow]) {
        if let array = value as? [Any] {
            for child in array { collectQuotaInfo(child, insideQuotaInfo: insideQuotaInfo, into: &result) }
            return
        }
        guard let dictionary = value as? [String: Any] else { return }
        if insideQuotaInfo, let remaining = fraction(in: dictionary), (0...1).contains(remaining) {
            result.append(UsageWindow(utilization: (1 - remaining) * 100,
                                      resetsAt: resetDate(in: dictionary)))
        }
        for (key, child) in dictionary {
            collectQuotaInfo(child, insideQuotaInfo: insideQuotaInfo || normalize(key) == "quotainfo",
                             into: &result)
        }
    }

    private static func fraction(in dictionary: [String: Any]) -> Double? {
        number(in: dictionary, keys: ["remainingfraction"])
    }

    private static func resetDate(in dictionary: [String: Any]) -> Date? {
        for (key, value) in dictionary where normalize(key) == "resettime" {
            // numeric() уже разобрал строку-число; нулевая эпоха — «сброса нет», а не 1970 год.
            if let number = numeric(value) {
                return number > 86_400 ? Date(timeIntervalSince1970: number) : nil
            }
            if let string = value as? String {
                let fractional = ISO8601DateFormatter()
                fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                return fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
            }
        }
        return nil
    }

    private static func classifyGroup(_ context: [String]) -> Group? {
        let text = normalize(context.joined(separator: " "))
        if text.contains("gemini") { return .gemini }
        if text.contains("claude") || text.contains("gpt") { return .claudeGPT }
        return nil
    }

    private static func classifyWindow(_ context: [String]) -> Window? {
        let text = normalize(context.joined(separator: " "))
        if text.contains("five") || text.contains("5h") || text.contains("session") { return .fiveHour }
        if text.contains("week") || text.contains("7d") || text.contains("sevenday") { return .sevenDay }
        return nil
    }

    private static func worst(_ windows: [UsageWindow]) -> UsageWindow? {
        windows.max { $0.utilization < $1.utilization }
    }

    private static func json(from data: Data, context: String) throws -> Any {
        do { return try JSONSerialization.jsonObject(with: data) }
        catch { throw FetchError.badResponse("Antigravity \(context): invalid JSON") }
    }

    private static func findDictionary(named name: String, in value: Any) -> [String: Any]? {
        if let dictionary = value as? [String: Any] {
            for (key, child) in dictionary where normalize(key) == name {
                if let found = child as? [String: Any] { return found }
            }
            for child in dictionary.values {
                if let found = findDictionary(named: name, in: child) { return found }
            }
        } else if let array = value as? [Any] {
            for child in array {
                if let found = findDictionary(named: name, in: child) { return found }
            }
        }
        return nil
    }

    private static func firstString(in dictionary: [String: Any], keys: Set<String>) -> String? {
        for (key, value) in dictionary where keys.contains(normalize(key)) {
            if let string = value as? String, !string.isEmpty { return string }
        }
        for value in dictionary.values {
            if let nested = value as? [String: Any], let found = firstString(in: nested, keys: keys) {
                return found
            }
        }
        return nil
    }

    private static func number(in dictionary: [String: Any], keys: Set<String>) -> Double? {
        for (key, value) in dictionary where keys.contains(normalize(key)) {
            if let number = numeric(value) { return number }
        }
        return nil
    }

    private static func numeric(_ value: Any) -> Double? {
        // Double("nan") и Double("inf") разбираются успешно, а дальше такое число роняет Int(_:)
        // и ломает даты сброса — нечисловое считаем отсутствующим.
        let parsed: Double?
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            parsed = number.doubleValue
        } else if let string = value as? String {
            parsed = Double(string)
        } else {
            parsed = nil
        }
        return parsed.flatMap { $0.isFinite ? $0 : nil }
    }

    private static func normalize(_ value: String) -> String {
        String(value.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}
