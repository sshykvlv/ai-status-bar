import Foundation

enum MenuPresentation {
    static let topLevelActionTitles = [
        "Add Account…",
        "Settings",
        "About AI Status Bar",
        "Quit AI Status Bar",
    ]
    static let settingsActionTitles = [
        "Launch at Login",
        "Usage Alerts",
        "Show Mac Stats",
        "Check for Updates…",
    ]
    static let authFailureBadge = "sign in again"
    static let grokAuthFailureBadge = "run grok"
    static let googleAuthFailureBadge = "reopen Antigravity"

    static func authFailureBadge(for kind: AccountKind) -> String {
        if kind == .grok { return grokAuthFailureBadge }
        if kind == .google { return googleAuthFailureBadge }
        return authFailureBadge
    }

    static func windowTooltip(title: String, window: UsageWindow?) -> String {
        guard let window else { return "\(title) · no data" }
        return "\(title) · \(displayPercent(window.utilization))% used"
    }

    /// Полное название лимита модели для сабменю и тултипа: «Fable weekly limit».
    static func scopedTitle(_ limit: ScopedLimit) -> String {
        "\(limit.label) weekly limit"
    }

    /// Окна, которые подменю аккаунта показывает построчно (со сбросом и прогнозом).
    /// У Google — по два окна на каждую группу квот вместо сводного худшего, иначе
    /// не видно, когда вернётся конкретная группа.
    static func submenuWindows(usage: Usage) -> [(title: String, window: UsageWindow?)] {
        guard usage.statusMessage == nil else { return [] }
        if let details = usage.details, !details.isEmpty {
            return details.flatMap { detail in
                [(title: "\(detail.name) · 5-hour", window: detail.fiveHour),
                 (title: "\(detail.name) · weekly", window: detail.sevenDay)]
            }
        }
        return [(title: "5-hour window", window: usage.fiveHour),
                (title: "Weekly window", window: usage.sevenDay)]
            + usage.scoped.map { (title: scopedTitle($0), window: Optional($0.window)) }
    }

    static func statusLines(for state: AccountState, now: Date = .now) -> [String] {
        switch state {
        case .pending:
            return ["Loading…"]
        case .ok(let usage, let fetchedAt):
            return [usage.statusMessage, sourceFreshness(usage: usage, fetchedAt: fetchedAt, now: now)]
                .compactMap { $0 }
        case .failed(let badge):
            if badge == grokAuthFailureBadge {
                return ["Session expired", "Run grok in Terminal to refresh"]
            }
            if badge == googleAuthFailureBadge {
                return ["Antigravity session unavailable", "Reopen Antigravity and sign in there"]
            }
            if badge == authFailureBadge { return ["Session expired", "No saved usage data"] }
            if badge == "offline" { return ["Offline", "No recent usage data"] }
            if badge == "rate-limited" { return ["Temporarily rate-limited"] }
            return [badge]
        case .stale(_, let fetchedAt, let badge):
            // Цифры в строке уже старые — подменю обязано сказать, насколько.
            if badge == grokAuthFailureBadge {
                return ["Session expired", "Run grok in Terminal to refresh",
                        freshness(fetchedAt: fetchedAt, now: now)]
            }
            if badge == googleAuthFailureBadge {
                return ["Antigravity session unavailable", "Reopen Antigravity and sign in there",
                        freshness(fetchedAt: fetchedAt, now: now)]
            }
            if badge == authFailureBadge {
                return ["Session expired", freshness(fetchedAt: fetchedAt, now: now)]
            }
            let title = badge == "offline" ? "Offline"
                : badge == "rate-limited" ? "Temporarily rate-limited"
                : badge
            return [title, freshness(fetchedAt: fetchedAt, now: now)]
        }
    }

    static func renewalLine(renewsOn: Date?, now: Date,
                            calendar: Calendar = .current,
                            locale: Locale = .current) -> String? {
        guard let renewsOn else { return nil }
        guard let days = calendar.dateComponents(
            [.day],
            from: calendar.startOfDay(for: now),
            to: calendar.startOfDay(for: renewsOn)
        ).day else { return nil }

        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        let date = formatter.string(from: renewsOn)
        if days < 0 { return "Renewal date passed (\(date))" }
        let when: String
        switch days {
        case 0: when = " · today"
        case 1: when = " · tomorrow"
        default: when = " · in \(days) days"
        }
        return "Renews \(date)\(when)"
    }

    static func accessibilityTitle(account: Account, state: AccountState,
                                   now: Date = .now) -> String {
        let identity = Account.isGenericPlaceholderName(account.name)
            ? (account.email ?? account.name)
            : account.name
        let provider: String
        switch account.kind {
        case .claudeMain, .claudeOAuth: provider = "Claude"
        case .codex, .codexOAuth: provider = "Codex"
        case .grok: provider = "Grok"
        case .google: provider = "Google"
        }
        var parts = [identity, provider]
        switch state {
        case .ok(let usage, let fetchedAt):
            if let message = usage.statusMessage { parts.append(message.lowercased()) }
            else {
                parts.append("5-hour \(windowPercent(usage.fiveHour))")
                parts.append("week \(windowPercent(usage.sevenDay))")
                parts += scopedParts(usage)
            }
            parts.append(freshness(fetchedAt: fetchedAt, now: now).lowercased())
        case .stale(let usage, let fetchedAt, let badge):
            parts.append("5-hour \(windowPercent(usage.fiveHour))")
            parts.append("week \(windowPercent(usage.sevenDay))")
            parts += scopedParts(usage)
            parts.append(accessibilityStatus(for: badge))
            parts.append(freshness(fetchedAt: fetchedAt, now: now).lowercased())
        case .pending:
            parts.append("loading")
        case .failed(let badge):
            parts.append("no usage data")
            parts.append(accessibilityStatus(for: badge))
        }
        return parts.joined(separator: ", ")
    }

    private static func scopedParts(_ usage: Usage) -> [String] {
        usage.scoped.map { "\($0.label) week \(windowPercent($0.window))" }
    }

    private static func windowPercent(_ window: UsageWindow?) -> String {
        window.map { "\(displayPercent($0.utilization))%" } ?? "no data"
    }

    private static func accessibilityStatus(for badge: String) -> String {
        if badge == authFailureBadge || badge == grokAuthFailureBadge { return "session expired" }
        if badge == googleAuthFailureBadge { return "Antigravity session unavailable" }
        if badge == "rate-limited" { return "temporarily rate-limited" }
        return badge
    }

    private static func freshness(fetchedAt: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(fetchedAt)))
        if seconds < 60 { return "Last updated just now" }
        let minutes = seconds / 60
        if minutes < 60 { return "Last updated \(minutes) min ago" }
        let hours = minutes / 60
        if hours < 24 { return "Last updated \(hours) hr ago" }
        return "Last updated \(hours / 24) d ago"
    }

    private static func sourceFreshness(usage: Usage, fetchedAt: Date, now: Date) -> String {
        let value = freshness(fetchedAt: fetchedAt, now: now)
        guard let source = usage.sourceDescription else { return value }
        let relative = value.replacingOccurrences(of: "Last updated ", with: "updated ")
        return "\(source) · \(relative)"
    }
}
