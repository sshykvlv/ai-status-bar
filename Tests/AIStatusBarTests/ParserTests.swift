import XCTest
@testable import AIStatusBar

final class ParserTests: XCTestCase {
    func fixture(_ name: String) throws -> Data {
        let url = Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "json")!
        return try Data(contentsOf: url)
    }

    func testClaudeParsesLiveFixture() throws {
        let usage = try ClaudeUsageParser.parse(try fixture("claude-usage"))
        let fh = try XCTUnwrap(usage.fiveHour)
        XCTAssert((0...100).contains(fh.utilization))
        XCTAssertNotNil(fh.resetsAt)
        let sd = try XCTUnwrap(usage.sevenDay)
        XCTAssert((0...100).contains(sd.utilization))
    }

    func testClaudeMissingWindowsIsNotCrash() throws {
        let usage = try ClaudeUsageParser.parse(Data("{}".utf8))
        XCTAssertNil(usage.fiveHour); XCTAssertNil(usage.sevenDay)
    }

    /// Форма живого ответа 02.12.2026: лимит модели лежит в `limits`, а не рядом с окнами.
    func testClaudeParsesModelScopedWeeklyLimit() throws {
        let json = """
        {"five_hour": null,
         "seven_day": {"utilization": 87.0, "resets_at": "2026-12-07T08:59:59.672206+00:00"},
         "limits": [
           {"kind": "weekly_all", "group": "weekly", "percent": 87, "scope": null,
            "resets_at": "2026-12-07T08:59:59.672206+00:00"},
           {"kind": "weekly_scoped", "group": "weekly", "percent": 57, "is_active": false,
            "resets_at": "2026-12-07T08:59:59.672419+00:00",
            "scope": {"model": {"id": null, "display_name": "Fable"}, "surface": null}}
         ]}
        """
        let usage = try ClaudeUsageParser.parse(Data(json.utf8))

        XCTAssertNil(usage.fiveHour)
        XCTAssertEqual(usage.sevenDay?.utilization, 87)
        XCTAssertEqual(usage.scoped.map(\.label), ["Fable"])
        let fable = try XCTUnwrap(usage.scoped.first).window
        XCTAssertEqual(fable.utilization, 57)
        XCTAssertEqual(try XCTUnwrap(fable.resetsAt).timeIntervalSince1970, 1_796_633_999.672, accuracy: 0.01)
    }

    func testClaudeLiveFixtureCarriesFableLimit() throws {
        let usage = try ClaudeUsageParser.parse(try fixture("claude-usage"))
        XCTAssertEqual(usage.scoped.map(\.label), ["Fable"])
        XCTAssertEqual(usage.scoped.first?.window.utilization, 29)
    }

    func testClaudeWithoutLimitsListHasNoScopedLimits() throws {
        XCTAssertEqual(try ClaudeUsageParser.parse(Data("{}".utf8)).scoped, [])
    }

    /// Нечем подписать или нечего показать — пропускаем, а не рисуем «0%».
    func testClaudeSkipsScopedLimitWithoutModelNameOrPercent() throws {
        let json = """
        {"limits": [
           {"kind": "weekly_scoped", "percent": 40, "scope": {"model": null, "surface": "x"}},
           {"kind": "weekly_scoped", "scope": {"model": {"display_name": "Fable"}}},
           {"kind": "session", "percent": 12, "scope": {"model": {"display_name": "Fable"}}}
         ]}
        """
        XCTAssertEqual(try ClaudeUsageParser.parse(Data(json.utf8)).scoped, [])
    }

    /// Имя модели служит id чипа и ключом прогноза — двух одинаковых быть не должно.
    func testClaudeKeepsFirstOfScopedLimitsSharingAModelName() throws {
        let json = """
        {"limits": [
           {"kind": "weekly_scoped", "percent": 57, "scope": {"model": {"display_name": "Fable"}, "surface": null}},
           {"kind": "weekly_scoped", "percent": 12, "scope": {"model": {"display_name": "Fable"}, "surface": "x"}},
           {"kind": "weekly_scoped", "percent": 30, "scope": {"model": {"display_name": "Opus"}}}
         ]}
        """
        let scoped = try ClaudeUsageParser.parse(Data(json.utf8)).scoped

        XCTAssertEqual(scoped.map(\.label), ["Fable", "Opus"])
        XCTAssertEqual(scoped.first?.window.utilization, 57)
    }

    func testCodexParsesLiveFixture() throws {
        let usage = try CodexUsageParser.parse(try fixture("codex-usage"))
        let fh = try XCTUnwrap(usage.fiveHour)
        XCTAssert((0...100).contains(fh.utilization))
        XCTAssertNotNil(fh.resetsAt)
        let sd = try XCTUnwrap(usage.sevenDay)
        XCTAssert((0...100).contains(sd.utilization))
        XCTAssertNotNil(sd.resetsAt)
    }

    func testCodexClassifiesSingleWeeklyPrimaryWindowByDuration() throws {
        let data = Data(#"{"rate_limit":{"primary_window":{"used_percent":35,"limit_window_seconds":604800,"reset_at":1788355537},"secondary_window":null}}"#.utf8)

        let usage = try CodexUsageParser.parse(data)

        XCTAssertNil(usage.fiveHour)
        XCTAssertEqual(usage.sevenDay?.utilization, 35)
        XCTAssertEqual(usage.sevenDay?.resetsAt, Date(timeIntervalSince1970: 1_788_355_537))
    }

    func testCodexWindowWithoutUsedPercentIsMissingRatherThanZero() throws {
        let data = Data(#"{"rate_limit":{"primary_window":{"limit_window_seconds":18000,"reset_at":1788355537},"secondary_window":{"used_percent":42,"limit_window_seconds":604800}}}"#.utf8)

        let usage = try CodexUsageParser.parse(data)

        XCTAssertNil(usage.fiveHour)
        XCTAssertEqual(usage.sevenDay?.utilization, 42)
    }

    func testCodexFallsBackToLegacyWindowPositionsWhenDurationsAreMissing() throws {
        let data = Data(#"{"rate_limit":{"primary_window":{"used_percent":12},"secondary_window":{"used_percent":34}}}"#.utf8)

        let usage = try CodexUsageParser.parse(data)

        XCTAssertEqual(usage.fiveHour?.utilization, 12)
        XCTAssertEqual(usage.sevenDay?.utilization, 34)
    }

    func testCodexMissingRateLimitThrows() {
        XCTAssertThrowsError(try CodexUsageParser.parse(Data("{}".utf8)))
    }

    func testCodexMissingWindowsIsNil() throws {
        let usage = try CodexUsageParser.parse(Data(#"{"rate_limit":{}}"#.utf8))
        XCTAssertNil(usage.fiveHour); XCTAssertNil(usage.sevenDay)
    }

    // Int(_:) падает на NaN, бесконечности и числе больше Int.max — процент приходит от провайдера.
    func testDisplayPercentNeverTraps() {
        XCTAssertEqual(displayPercent(57.9), 57)
        XCTAssertEqual(displayPercent(.nan), 0)
        XCTAssertEqual(displayPercent(.infinity), 0)
        XCTAssertEqual(displayPercent(-.infinity), 0)
        XCTAssertEqual(displayPercent(1e30), 999)
        XCTAssertEqual(displayPercent(-5), 0)
        XCTAssertEqual(displayPercent(130), 130)
    }
}
