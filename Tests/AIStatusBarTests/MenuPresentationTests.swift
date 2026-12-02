import XCTest
import AppKit
@testable import AIStatusBar

final class MenuPresentationTests: XCTestCase {
    private let account = Account(id: UUID(), name: "Work", kind: .codexOAuth,
                                  email: "sasha@ykv.lv", plan: "Pro")

    func testApprovedMenuHierarchyHasNoManualRefreshOrLegacyAddActions() {
        XCTAssertEqual(MenuPresentation.topLevelActionTitles,
                       ["Add Account…", "Settings", "About AI Status Bar", "Quit AI Status Bar"])
        XCTAssertEqual(MenuPresentation.settingsActionTitles,
                       ["Launch at Login", "Usage Alerts", "Show Mac Stats", "Check for Updates…"])

        let all = MenuPresentation.topLevelActionTitles + MenuPresentation.settingsActionTitles
        XCTAssertFalse(all.contains { $0.localizedCaseInsensitiveContains("refresh") })
        XCTAssertFalse(all.contains { $0.contains("CLI Profile") || $0.contains("Codex Account") })
    }

    func testMenuWidthFitsContentWithoutHeaderSlack() {
        let item = MenuRowFactory.item(for: account, state: .pending)

        XCTAssertEqual(item.view?.frame.width, 316)
    }

    func testAccountRowStretchesAcrossFinalMenuWidth() throws {
        let item = MenuRowFactory.item(for: account, state: .pending)
        let row = try XCTUnwrap(item.view)
        let container = NSView(frame: row.frame)
        container.addSubview(row)

        container.setFrameSize(NSSize(width: 320, height: row.frame.height))

        XCTAssertEqual(row.frame.width, 320)
    }

    func testWindowTooltipsIdentifyBothWindowsWithoutAHeader() {
        let fiveHour = UsageWindow(utilization: 42, resetsAt: nil)
        let weekly = UsageWindow(utilization: 18, resetsAt: nil)

        XCTAssertEqual(MenuPresentation.windowTooltip(title: "5-hour window", window: fiveHour),
                       "5-hour window · 42% used")
        XCTAssertEqual(MenuPresentation.windowTooltip(title: "Weekly window", window: weekly),
                       "Weekly window · 18% used")
        XCTAssertEqual(MenuPresentation.windowTooltip(title: "Weekly window", window: nil),
                       "Weekly window · no data")
    }

    func testExpiredStaleAccountShowsRetainedDataAge() {
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: .init(utilization: 12, resetsAt: nil),
                          sevenDay: .init(utilization: 23, resetsAt: nil))
        let state = AccountState.stale(usage, fetchedAt: fetched,
                                       badge: MenuPresentation.authFailureBadge)

        XCTAssertEqual(MenuPresentation.statusLines(for: state,
                                                     now: fetched.addingTimeInterval(720)),
                       ["Session expired", "Last updated 12 min ago"])
    }

    func testOfflineStaleAccountShowsAccountLevelFreshness() {
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: nil, sevenDay: nil)
        let state = AccountState.stale(usage, fetchedAt: fetched, badge: "offline")

        XCTAssertEqual(MenuPresentation.statusLines(for: state,
                                                     now: fetched.addingTimeInterval(720)),
                       ["Offline", "Last updated 12 min ago"])
    }

    func testHealthyAccountSubmenuShowsWhenDataWasUpdated() {
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: nil, sevenDay: nil)
        let state = AccountState.ok(usage, fetchedAt: fetched)

        XCTAssertEqual(MenuPresentation.statusLines(for: state,
                                                     now: fetched.addingTimeInterval(720)),
                       ["Last updated 12 min ago"])
    }

    func testAccessibilityTitleIncludesIdentityProviderWindowsAndStatus() {
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: .init(utilization: 12, resetsAt: nil),
                          sevenDay: .init(utilization: 23, resetsAt: nil))
        let state = AccountState.stale(usage, fetchedAt: fetched,
                                       badge: MenuPresentation.authFailureBadge)

        XCTAssertEqual(MenuPresentation.accessibilityTitle(account: account, state: state,
                                                            now: fetched.addingTimeInterval(720)),
                       "Work, Codex, 5-hour 12%, week 23%, session expired, last updated 12 min ago")
    }

    func testHealthyAccessibilityTitleIncludesDataFreshness() {
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: .init(utilization: 12, resetsAt: nil),
                          sevenDay: .init(utilization: 23, resetsAt: nil))
        let state = AccountState.ok(usage, fetchedAt: fetched)

        XCTAssertEqual(MenuPresentation.accessibilityTitle(account: account, state: state,
                                                            now: fetched.addingTimeInterval(720)),
                       "Work, Codex, 5-hour 12%, week 23%, last updated 12 min ago")
    }

    func testAccessibilityTitleNamesModelScopedLimit() {
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: nil, sevenDay: .init(utilization: 87, resetsAt: nil),
                          scoped: [ScopedLimit(label: "Fable", window: .init(utilization: 57, resetsAt: nil))])

        XCTAssertEqual(MenuPresentation.accessibilityTitle(account: account, state: .ok(usage, fetchedAt: fetched),
                                                            now: fetched.addingTimeInterval(720)),
                       "Work, Codex, 5-hour no data, week 87%, Fable week 57%, last updated 12 min ago")
    }

    func testScopedLimitRowIsWiderOnlyForAccountsThatHaveOne() {
        let plain = Usage(fiveHour: nil, sevenDay: nil)
        let fable = ScopedLimit(label: "Fable", window: .init(utilization: 57, resetsAt: nil))
        let scoped = Usage(fiveHour: nil, sevenDay: nil, scoped: [fable])
        let chip = MenuRowFactory.scopedChipWidth(fable)

        XCTAssertEqual(MenuRowFactory.rowWidth(for: .ok(plain, fetchedAt: .now)), MenuRowFactory.rowWidth)
        XCTAssertEqual(MenuRowFactory.rowWidth(for: .pending), MenuRowFactory.rowWidth)
        XCTAssertEqual(MenuRowFactory.rowWidth(for: .ok(scoped, fetchedAt: .now)), MenuRowFactory.rowWidth + chip)
        XCTAssertEqual(MenuRowFactory.rowWidth(for: .stale(scoped, fetchedAt: .now, badge: "offline")),
                       MenuRowFactory.rowWidth + chip)
        XCTAssertEqual(MenuRowFactory.rowWidth(for: .failed(badge: "offline")), MenuRowFactory.rowWidth)
    }

    /// Ширина чипа — по тексту: исчерпанный лимит дописывает время сброса и обязан
    /// получить больше места, чем спокойный, иначе чип обрезается.
    func testExhaustedModelChipIsMeasuredWiderThanCalmOne() {
        let now = Date()
        let calm = ScopedLimit(label: "Fable", window: .init(utilization: 57, resetsAt: now.addingTimeInterval(86_400)))
        let out = ScopedLimit(label: "Fable", window: .init(utilization: 100, resetsAt: now.addingTimeInterval(86_400)))
        let calmWidth = MenuRowFactory.scopedChipWidth(calm)

        XCTAssertGreaterThan(calmWidth, 60)
        XCTAssertLessThan(calmWidth, 100)
        XCTAssertGreaterThan(MenuRowFactory.scopedChipWidth(out), calmWidth + 25)
    }

    /// Открытое меню ширину не меняет: строка, построенная без чипа, не получает
    /// содержимое шире себя, когда данные приходят уже при открытом меню.
    func testRowRefreshedInPlaceNeverOutgrowsTheWidthItWasBuiltWith() {
        let now = Date()
        let scoped = Usage(fiveHour: nil, sevenDay: nil,
                           scoped: [ScopedLimit(label: "Fable", window: .init(utilization: 57, resetsAt: nil))])
        let state = AccountState.ok(scoped, fetchedAt: now)
        let builtPending = MenuRowFactory.rowWidth(for: .pending)
        let builtScoped = MenuRowFactory.rowWidth(for: state)

        XCTAssertTrue(MenuRowFactory.inPlaceLayout(width: builtScoped, state: state) == (.max, true))
        XCTAssertEqual(MenuRowFactory.inPlaceLayout(width: builtPending, state: state).maxScopedChips, 0)
        XCTAssertEqual(MenuRowFactory.inPlaceLayout(width: builtScoped - 1, state: state).maxScopedChips, 0)
        XCTAssertTrue(MenuRowFactory.inPlaceLayout(width: 10_000, state: .pending) == (.max, true))
        for width in [builtPending, builtScoped - 1, builtScoped, 100] {
            let layout = MenuRowFactory.inPlaceLayout(width: width, state: state)
            XCTAssertLessThanOrEqual(MenuRowFactory.rowWidth(for: state, maxScopedChips: layout.maxScopedChips,
                                                             showsResets: layout.showsResets),
                                     max(width, builtPending) + 0.5)
        }
    }

    /// Чип модели дорос до 100% при открытом меню: время сброса в старую ширину
    /// не лезет — чип остаётся, без времени, а не пропадает до следующего открытия.
    func testModelChipThatHitsLimitWhileMenuIsOpenStaysVisibleWithoutResetTime() {
        let now = Date()
        let reset = now.addingTimeInterval(86_400)
        let calm = AccountState.ok(Usage(fiveHour: nil, sevenDay: nil,
                                         scoped: [ScopedLimit(label: "Fable", window: .init(utilization: 98, resetsAt: reset))]),
                                   fetchedAt: now)
        let exhausted = AccountState.ok(Usage(fiveHour: nil, sevenDay: nil,
                                              scoped: [ScopedLimit(label: "Fable", window: .init(utilization: 100, resetsAt: reset))]),
                                        fetchedAt: now)
        let built = MenuRowFactory.rowWidth(for: calm)

        let layout = MenuRowFactory.inPlaceLayout(width: built, state: exhausted)
        XCTAssertEqual(layout.maxScopedChips, 1)
        XCTAssertFalse(layout.showsResets)
        XCTAssertLessThanOrEqual(MenuRowFactory.rowWidth(for: exhausted, maxScopedChips: 1, showsResets: false),
                                 built + 0.5)
        // После закрытия меню строка пересобирается во всю ширину — со временем.
        XCTAssertTrue(MenuRowFactory.inPlaceLayout(width: MenuRowFactory.rowWidth(for: exhausted),
                                                   state: exhausted) == (.max, true))
    }

    /// Время сброса убираем, только если это спасает чип: не влезший чип модели
    /// не должен заодно стирать уже показанное время исчерпанного 5H.
    func testInPlaceLayoutKeepsResetTimesThatStillFit() {
        let now = Date()
        let fiveHour = UsageWindow(utilization: 100, resetsAt: now.addingTimeInterval(3_600))
        let built = MenuRowFactory.rowWidth(for: .ok(Usage(fiveHour: fiveHour, sevenDay: nil), fetchedAt: now))
        let withModel = AccountState.ok(Usage(fiveHour: fiveHour, sevenDay: nil,
                                              scoped: [ScopedLimit(label: "Fable", window: .init(utilization: 57, resetsAt: nil))]),
                                        fetchedAt: now)

        XCTAssertTrue(MenuRowFactory.inPlaceLayout(width: built, state: withModel) == (0, true))
    }

    /// У чипа модели при открытом меню появилась молния прогноза: чип остаётся,
    /// а молния и время ждут следующего открытия.
    func testModelChipThatGainsForecastWhileMenuIsOpenStaysVisible() {
        let now = Date()
        func state(_ forecast: Date?) -> AccountState {
            .ok(Usage(fiveHour: nil, sevenDay: nil,
                      scoped: [ScopedLimit(label: "Fable", window: .init(utilization: 50, resetsAt: now.addingTimeInterval(86_400),
                                                                         projectedExhaustion: forecast))]),
                fetchedAt: now)
        }
        let built = MenuRowFactory.rowWidth(for: state(nil))
        let grown = state(now.addingTimeInterval(3_600))

        XCTAssertGreaterThan(MenuRowFactory.rowWidth(for: grown), built)
        XCTAssertTrue(MenuRowFactory.inPlaceLayout(width: built, state: grown) == (1, false))
    }

    /// Исчерпанные 5H и 7D дописывают время сброса — строка обязана стать шире
    /// ровно на эти добавки, иначе их место отнимается у имени аккаунта.
    func testExhaustedWindowsWidenTheRowInsteadOfSqueezingTheName() {
        let now = Date()
        let calm = Usage(fiveHour: .init(utilization: 40, resetsAt: now.addingTimeInterval(3_600)),
                         sevenDay: .init(utilization: 50, resetsAt: now.addingTimeInterval(86_400)))
        let out = Usage(fiveHour: .init(utilization: 100, resetsAt: now.addingTimeInterval(3_600)),
                        sevenDay: .init(utilization: 100, resetsAt: now.addingTimeInterval(86_400)))
        let extra5h = MenuRowFactory.chipWidth(short: "5H", window: out.fiveHour)
            - MenuRowFactory.chipWidth(short: "5H", window: out.fiveHour, showsReset: false)
        let extra7d = MenuRowFactory.chipWidth(short: "7D", window: out.sevenDay)
            - MenuRowFactory.chipWidth(short: "7D", window: out.sevenDay, showsReset: false)

        XCTAssertEqual(MenuRowFactory.rowWidth(for: .ok(calm, fetchedAt: now)), MenuRowFactory.rowWidth)
        XCTAssertGreaterThan(extra5h, 20)
        XCTAssertGreaterThan(extra7d, 20)
        XCTAssertEqual(MenuRowFactory.rowWidth(for: .ok(out, fetchedAt: now)),
                       MenuRowFactory.rowWidth + extra5h + extra7d, accuracy: 0.01)
        XCTAssertEqual(MenuRowFactory.rowWidth(for: .ok(out, fetchedAt: now), showsResets: false),
                       MenuRowFactory.rowWidth)
    }

    /// Подменю Google: по строке на каждое окно каждой группы — со сбросом и
    /// прогнозом, а не одна сводка «5H · x% · 7D · y%» без времени.
    func testGoogleSubmenuListsEveryGroupWindowSeparately() {
        let reset = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: .init(utilization: 60, resetsAt: reset),
                          sevenDay: .init(utilization: 30, resetsAt: reset),
                          details: [UsageDetail(name: "Gemini", fiveHour: .init(utilization: 60, resetsAt: reset),
                                                sevenDay: .init(utilization: 30, resetsAt: reset)),
                                    UsageDetail(name: "Claude/GPT", fiveHour: nil,
                                                sevenDay: .init(utilization: 10, resetsAt: reset))])

        let rows = MenuPresentation.submenuWindows(usage: usage)
        XCTAssertEqual(rows.map(\.title), ["Gemini · 5-hour", "Gemini · weekly",
                                           "Claude/GPT · 5-hour", "Claude/GPT · weekly"])
        XCTAssertEqual(rows[1].window?.resetsAt, reset)
        XCTAssertNil(rows[2].window)
    }

    func testClaudeSubmenuKeepsWindowsThenModelLimit() {
        let usage = Usage(fiveHour: .init(utilization: 1, resetsAt: nil), sevenDay: nil,
                          scoped: [ScopedLimit(label: "Fable", window: .init(utilization: 57, resetsAt: nil))])
        XCTAssertEqual(MenuPresentation.submenuWindows(usage: usage).map(\.title),
                       ["5-hour window", "Weekly window", "Fable weekly limit"])
        var hint = usage
        hint.statusMessage = "Open Antigravity"
        XCTAssertTrue(MenuPresentation.submenuWindows(usage: hint).isEmpty)
    }

    /// Устаревшие цифры Grok и Google в подменю подписаны возрастом, как у остальных.
    func testStaleGrokAndGoogleRowsSayHowOldTheNumbersAre() {
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: nil, sevenDay: nil)
        for badge in [MenuPresentation.grokAuthFailureBadge, MenuPresentation.googleAuthFailureBadge] {
            let lines = MenuPresentation.statusLines(for: .stale(usage, fetchedAt: fetched, badge: badge),
                                                     now: fetched.addingTimeInterval(720))
            XCTAssertEqual(lines.last, "Last updated 12 min ago", badge)
        }
    }

    func testStaleAccessibilityTitleNamesFailureReasonAndFreshness() {
        let fetched = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: nil, sevenDay: nil)
        let state = AccountState.stale(usage, fetchedAt: fetched, badge: "offline")

        XCTAssertEqual(MenuPresentation.accessibilityTitle(account: account, state: state,
                                                            now: fetched.addingTimeInterval(720)),
                       "Work, Codex, 5-hour no data, week no data, offline, last updated 12 min ago")
    }

    func testFailedAccessibilityTitleNamesWhyDataIsUnavailable() {
        let cases = [
            ("offline", "Work, Codex, no usage data, offline"),
            ("rate-limited", "Work, Codex, no usage data, temporarily rate-limited"),
            (MenuPresentation.authFailureBadge, "Work, Codex, no usage data, session expired"),
        ]

        for (badge, expected) in cases {
            XCTAssertEqual(MenuPresentation.accessibilityTitle(
                account: account,
                state: .failed(badge: badge)
            ), expected)
        }
    }

    func testAuthCopyNeverInstructsUserToRepairCLI() {
        for kind in [AccountKind.claudeMain, .claudeOAuth, .codex, .codexOAuth] {
            XCTAssertEqual(MenuPresentation.authFailureBadge(for: kind),
                           MenuPresentation.authFailureBadge)
        }
        XCTAssertEqual(MenuPresentation.authFailureBadge, "sign in again")
    }

    func testGrokAuthFailureHasTerminalRecoveryCopy() {
        let badge = MenuPresentation.authFailureBadge(for: .grok)

        XCTAssertEqual(badge, "run grok")
        XCTAssertEqual(MenuPresentation.statusLines(for: .failed(badge: badge)),
                       ["Session expired", "Run grok in Terminal to refresh"])
    }

    func testGoogleAuthFailureOnlyRefersToAntigravity() {
        let badge = MenuPresentation.authFailureBadge(for: .google)

        XCTAssertEqual(badge, "reopen Antigravity")
        XCTAssertEqual(MenuPresentation.statusLines(for: .failed(badge: badge)),
                       ["Antigravity session unavailable", "Reopen Antigravity and sign in there"])
    }

    func testRenewalLineIsNilWhenUnset() {
        XCTAssertNil(MenuPresentation.renewalLine(renewsOn: nil, now: Date(timeIntervalSince1970: 0),
                                                  calendar: utcCalendar(), locale: posixLocale))
    }

    func testRenewalLineShowsTodayForTheSameCalendarDay() {
        let calendar = utcCalendar()
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 18))!
        let renews = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 0))!

        XCTAssertEqual(MenuPresentation.renewalLine(renewsOn: renews, now: now,
                                                    calendar: calendar, locale: posixLocale),
                       "Renews Nov 23, 2026 · today")
    }

    func testRenewalLineShowsTomorrowAcrossTheNextMidnight() {
        let calendar = utcCalendar()
        // Less than 24 hours apart, but the calendar date has rolled.
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 23))!
        let renews = calendar.date(from: DateComponents(year: 2026, month: 11, day: 24, hour: 1))!

        XCTAssertEqual(MenuPresentation.renewalLine(renewsOn: renews, now: now,
                                                    calendar: calendar, locale: posixLocale),
                       "Renews Nov 24, 2026 · tomorrow")
    }

    func testRenewalLineShowsWholeCalendarDaysUntilRenewal() {
        let calendar = utcCalendar()
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 15))!
        let renews = calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 8))!

        XCTAssertEqual(MenuPresentation.renewalLine(renewsOn: renews, now: now,
                                                    calendar: calendar, locale: posixLocale),
                       "Renews Dec 3, 2026 · in 10 days")
    }

    func testRenewalLineWarnsWhenTheDateIsInThePast() {
        let calendar = utcCalendar()
        // Less than 24 hours ago, but the calendar date has passed.
        let now = calendar.date(from: DateComponents(year: 2026, month: 11, day: 23, hour: 1))!
        let renews = calendar.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: 23))!

        XCTAssertEqual(MenuPresentation.renewalLine(renewsOn: renews, now: now,
                                                    calendar: calendar, locale: posixLocale),
                       "Renewal date passed (Nov 22, 2026)")
    }

    private var posixLocale: Locale { Locale(identifier: "en_US_POSIX") }

    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }
}
