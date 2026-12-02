import XCTest
@testable import AIStatusBar

final class GoogleUsageParserTests: XCTestCase {
    func testSummaryParsesBothGroupsAndUsesWorstWindows() throws {
        let data = Data(#"""
        {"quotaGroups":[
          {"name":"Gemini Models","windows":{"five_hour":{"remaining_fraction":0.88,"reset_time":"2026-12-01T12:00:00Z"},"weekly":{"remainingFraction":0.70,"resetTime":1796126400}}},
          {"name":"Claude and GPT models","limits":{"session":{"remainingFraction":0.55,"resetTime":"2026-12-01T13:00:00Z"},"week":{"remaining_fraction":0.80,"reset_time":1796130000}}}
        ]}
        """#.utf8)

        let usage = try GoogleUsageParser.parseSummary(data)

        XCTAssertEqual(try XCTUnwrap(usage.fiveHour).utilization, 45, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(usage.sevenDay).utilization, 30, accuracy: 0.001)
        XCTAssertEqual(usage.details?.map(\.name), ["Gemini", "Claude/GPT"])
        XCTAssertEqual(try XCTUnwrap(usage.details?[0].fiveHour).utilization, 12, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(usage.details?[1].sevenDay).utilization, 20, accuracy: 0.001)
        XCTAssertEqual(usage.details?[0].fiveHour?.resetsAt?.timeIntervalSince1970, 1_796_126_400)
        XCTAssertEqual(usage.details?[0].sevenDay?.resetsAt?.timeIntervalSince1970, 1_796_126_400)
    }

    func testSummaryWithOneGroupKeepsMissingGroupAndWindowUnknown() throws {
        let data = Data(#"{"data":{"groups":[{"displayName":"Gemini Models","fiveHour":{"remainingFraction":0.4}}]}}"#.utf8)

        let usage = try GoogleUsageParser.parseSummary(data)

        XCTAssertEqual(try XCTUnwrap(usage.fiveHour).utilization, 60, accuracy: 0.001)
        XCTAssertNil(usage.sevenDay)
        XCTAssertEqual(usage.details?.map(\.name), ["Gemini"])
    }

    func testEpochZeroAndNonNumericResetMeanNoReset() throws {
        let data = Data(#"{"groups":[{"name":"Gemini Models","fiveHour":{"remainingFraction":0.5,"resetTime":0},"weekly":{"remainingFraction":0.5,"resetTime":"nan"}}]}"#.utf8)
        let usage = try GoogleUsageParser.parseSummary(data)
        XCTAssertNil(usage.fiveHour?.resetsAt)
        XCTAssertNil(usage.sevenDay?.resetsAt)
        XCTAssertEqual(usage.fiveHour?.utilization, 50)
    }

    func testMissingAndOutOfRangeFractionsStayUnknown() throws {
        let missing = try GoogleUsageParser.parseSummary(Data(#"{"groups":[{"name":"Gemini Models","fiveHour":{"resetTime":1796126400}}]}"#.utf8))
        let invalid = try GoogleUsageParser.parseSummary(Data(#"{"groups":[{"name":"Gemini Models","fiveHour":{"remainingFraction":1.2},"weekly":{"remainingFraction":-0.1}}]}"#.utf8))

        XCTAssertNil(missing.fiveHour)
        XCTAssertNil(missing.sevenDay)
        XCTAssertNil(invalid.fiveHour)
        XCTAssertNil(invalid.sevenDay)
    }

    func testUserStatusFallbackUsesWorstModelAndIdentity() throws {
        let data = Data(#"""
        {"userStatus":{"email":"ultra@example.com","planName":"Google AI Ultra","cascadeModelConfigData":{"clientModelConfigs":[
          {"modelName":"gemini-pro","quotaInfo":{"remainingFraction":0.75,"resetTime":"2026-12-01T12:00:00Z"}},
          {"modelName":"claude-sonnet","quotaInfo":{"remaining_fraction":0.25,"reset_time":1796126400}}
        ]}}}
        """#.utf8)

        let parsed = try GoogleUsageParser.parseUserStatus(data)

        XCTAssertEqual(try XCTUnwrap(parsed.usage.fiveHour).utilization, 75, accuracy: 0.001)
        XCTAssertNil(parsed.usage.sevenDay)
        XCTAssertEqual(parsed.email, "ultra@example.com")
        XCTAssertEqual(parsed.plan, "Google AI Ultra")
    }
}

final class GoogleQuotaSnapshotParserTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_128_000)

    func testFourBucketsProduceTwoGroupsAndWorstWindows() throws {
        let parsed = try GoogleUsageParser.parseQuotaSnapshot(Data(#"""
        {"written_at":1796127600,"quota":{
          "gemini-5h":{"remaining_fraction":0.8,"reset_time":"2026-12-01T18:00:00Z"},
          "gemini-weekly":{"remaining_fraction":0.95,"reset_time":"2026-12-07T10:00:00Z"},
          "3p-5h":{"remaining_fraction":0.6,"reset_in_seconds":7200},
          "3p-weekly":{"remaining_fraction":0.7,"reset_time":"2026-12-06T10:00:00Z"},
          "future-bucket":{"remaining_fraction":0.01,"reset_time":"2026-12-09T10:00:00Z"}
        }}
        """#.utf8), now: now)

        XCTAssertEqual(parsed.writtenAt.timeIntervalSince1970, 1_796_127_600)
        XCTAssertEqual(parsed.usage.details?.map(\.name), ["Gemini", "Claude/GPT"])
        XCTAssertEqual(try XCTUnwrap(parsed.usage.details?[0].fiveHour).utilization, 20, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(parsed.usage.details?[0].sevenDay).utilization, 5, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(parsed.usage.details?[1].fiveHour).utilization, 40, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(parsed.usage.details?[1].sevenDay).utilization, 30, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(parsed.usage.fiveHour).utilization, 40, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(parsed.usage.sevenDay).utilization, 30, accuracy: 0.001)
        XCTAssertEqual(parsed.usage.details?[1].fiveHour?.resetsAt?.timeIntervalSince1970, 1_796_134_800)
    }

    func testUnstartedWindowWithEpochZeroResetIsFullNotUnknown() throws {
        // живой снимок agy 1.5.21, 01.12.2026: окно Claude/GPT ещё не начато
        let parsed = try GoogleUsageParser.parseQuotaSnapshot(Data(#"""
        {"written_at":1796127600,"quota":{
          "3p-5h":{"remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
          "3p-weekly":{"remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}
        }}
        """#.utf8), now: now)
        let claude = try XCTUnwrap(parsed.usage.details?.first { $0.name == "Claude/GPT" })
        XCTAssertEqual(try XCTUnwrap(claude.fiveHour).utilization, 0, accuracy: 0.001)
        XCTAssertNil(claude.fiveHour?.resetsAt)
        XCTAssertEqual(try XCTUnwrap(claude.sevenDay).utilization, 0, accuracy: 0.001)
    }

    func testOnlyGeminiWeeklyLeavesFiveHourUnknown() throws {
        let parsed = try GoogleUsageParser.parseQuotaSnapshot(Data(#"""
        {"written_at":1796127600,"quota":{"gemini-weekly":{
          "remaining_fraction":0.25,"reset_time":"2026-12-07T10:00:00Z"
        }}}
        """#.utf8), now: now)

        XCTAssertNil(parsed.usage.fiveHour)
        XCTAssertEqual(try XCTUnwrap(parsed.usage.sevenDay).utilization, 75, accuracy: 0.001)
        XCTAssertEqual(parsed.usage.details?.map(\.name), ["Gemini"])
        XCTAssertNil(parsed.usage.details?[0].fiveHour)
    }

    func testInvalidMissingRemainingAmountAndDisabledBucketsStayUnknown() throws {
        let parsed = try GoogleUsageParser.parseQuotaSnapshot(Data(#"""
        {"written_at":1796127600,"quota":{
          "gemini-5h":{"remaining_fraction":1.4,"reset_time":"2026-12-01T18:00:00Z"},
          "gemini-weekly":{"remaining_amount":42,"reset_time":"2026-12-07T10:00:00Z"},
          "3p-5h":{"reset_time":"2026-12-01T18:00:00Z"},
          "3p-weekly":{"remaining_fraction":0.2,"disabled":true,"reset_time":"2026-12-07T10:00:00Z"}
        }}
        """#.utf8), now: now)

        XCTAssertNil(parsed.usage.fiveHour)
        XCTAssertNil(parsed.usage.sevenDay)
        XCTAssertEqual(parsed.usage.details?.map(\.name), ["Gemini", "Claude/GPT"])
    }

    func testPastResetMakesOnlyThatWindowUnknown() throws {
        let parsed = try GoogleUsageParser.parseQuotaSnapshot(Data(#"""
        {"written_at":1796127600,"quota":{
          "gemini-5h":{"remaining_fraction":0.2,"reset_time":"2026-12-01T12:00:00Z"},
          "gemini-weekly":{"remaining_fraction":0.5,"reset_time":"2026-12-07T10:00:00Z"}
        }}
        """#.utf8), now: now)

        XCTAssertNil(parsed.usage.fiveHour)
        XCTAssertEqual(try XCTUnwrap(parsed.usage.sevenDay).utilization, 50, accuracy: 0.001)
    }
}

final class GoogleProcessDetectorTests: XCTestCase {
    func testFindsOnlyAntigravityLanguageServersAndExtractsArguments() {
        let ps = """
          101 /Applications/Antigravity.app/Contents/Frameworks/language_server_macos_arm --csrf_token token-a --extension_server_port 43123
          102 /opt/tool/language_server --app_data_dir antigravity --csrf_token=token-b --extension_server_port=43124
          103 /Applications/Other.app/language_server --csrf_token wrong --extension_server_port 9999
          104 /Applications/Antigravity.app/helper --csrf_token not-a-server --extension_server_port 1234
        """

        let servers = GoogleProcessDetector.parsePS(ps)

        XCTAssertEqual(servers, [
            GoogleLanguageServer(pid: 101, csrfToken: "token-a", extensionServerPort: 43_123),
            GoogleLanguageServer(pid: 102, csrfToken: "token-b", extensionServerPort: 43_124),
        ])
    }

    func testParsesListeningPortsWithoutDuplicates() {
        let lsof = """
        language_ 101 user 20u IPv4 TCP 127.0.0.1:43123 (LISTEN)
        language_ 101 user 21u IPv6 TCP *:43124 (LISTEN)
        language_ 101 user 22u IPv4 TCP 127.0.0.1:43123 (LISTEN)
        """
        XCTAssertEqual(GoogleProcessDetector.parseListeningPorts(lsof, pid: 101), [43_123, 43_124])
    }

    // Без `-a` lsof объединяет условия по ИЛИ и отдаёт порты всех процессов пользователя:
    // CSRF-токен Antigravity ушёл бы на чужие локальные серверы.
    func testLsofArgumentsRestrictToOneProcess() {
        let arguments = GoogleProcessDetector.lsofArguments(for: 101)
        XCTAssertTrue(arguments.contains("-a"), "lsof must AND the TCP filter with -p")
        XCTAssertEqual(arguments.suffix(2), ["-p", "101"])
    }

    func testListeningPortsIgnoreOtherProcesses() {
        let lsof = """
        COMMAND   PID USER FD  TYPE DEVICE SIZE/OFF NODE NAME
        node      777 user 20u IPv4 0x1 0t0 TCP 127.0.0.1:3000 (LISTEN)
        language_ 101 user 20u IPv4 0x2 0t0 TCP 127.0.0.1:43123 (LISTEN)
        ssh       1010 user 5u IPv4 0x3 0t0 TCP 127.0.0.1:8443 (LISTEN)
        """
        XCTAssertEqual(GoogleProcessDetector.parseListeningPorts(lsof, pid: 101), [43_123])
    }

    func testLsofForRealProcessReturnsOnlyItsPorts() async throws {
        // У тестового процесса слушающих TCP-портов нет: с `-a` вывод пуст, без него сюда
        // попали бы порты всех процессов пользователя.
        let pid = ProcessInfo.processInfo.processIdentifier
        let output = try await LocalCommand.run("/usr/sbin/lsof",
                                                GoogleProcessDetector.lsofArguments(for: pid))
        let foreign = output.split(whereSeparator: \.isNewline).dropFirst().filter {
            let columns = $0.split(whereSeparator: \.isWhitespace)
            return columns.count > 1 && columns[1] != String(pid)
        }
        XCTAssertTrue(foreign.isEmpty, "lsof returned other processes: \(foreign.count)")
    }

    func testLocalCommandTimesOutInsteadOfHanging() async {
        let started = Date()
        do {
            _ = try await LocalCommand.run("/bin/sleep", ["30"], timeout: 0.3)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? FetchError, .network("sleep timed out"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testNonFiniteNumbersAreIgnored() throws {
        let data = Data(#"{"groups":[{"name":"Gemini Models","fiveHour":{"remainingFraction":"nan"}}]}"#.utf8)
        let usage = try GoogleUsageParser.parseSummary(data)
        XCTAssertNil(usage.fiveHour)
    }
}

final class GoogleProviderTests: XCTestCase {
    private var missingSnapshotURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("aistatusbar-missing-\(UUID().uuidString).json")
    }

    func testNotRunningReturnsDedicatedStateWithoutHTTP() async throws {
        let environment = FakeGoogleEnvironment(servers: [])
        let provider = GoogleProvider(environment: environment, snapshotURL: missingSnapshotURL)

        let snapshot = try await provider.fetch()

        XCTAssertEqual(snapshot.result, .notRunning)
        let count = await environment.requestCount()
        XCTAssertEqual(count, 0)
    }

    func test401And500MapToProviderErrors() async {
        let unauthorized = FakeGoogleEnvironment(summaryStatus: 401)
        do {
            _ = try await GoogleProvider(environment: unauthorized, snapshotURL: missingSnapshotURL).fetch()
            XCTFail("expected unauthorized")
        } catch { XCTAssertEqual(error as? FetchError, .unauthorized) }

        let broken = FakeGoogleEnvironment(summaryStatus: 500, fallbackStatus: 500)
        do {
            _ = try await GoogleProvider(environment: broken, snapshotURL: missingSnapshotURL).fetch()
            XCTFail("expected HTTP error")
        } catch { XCTAssertEqual(error as? FetchError, .badResponse("Antigravity HTTP 500")) }
    }

    func testSummaryFailureFallsBackToUserStatus() async throws {
        let environment = FakeGoogleEnvironment(summaryStatus: 404, fallbackStatus: 200)

        let snapshot = try await GoogleProvider(environment: environment, snapshotURL: missingSnapshotURL).fetch()

        guard case .usage(let usage, _, _) = snapshot.result else {
            return XCTFail("expected fallback usage")
        }
        XCTAssertEqual(try XCTUnwrap(usage.fiveHour).utilization, 20, accuracy: 0.001)
        XCTAssertNil(usage.sevenDay)
    }

    func testCachesEveryAttemptForFiveMinutes() async throws {
        let environment = FakeGoogleEnvironment()
        let clock = LockedGoogleClock(Date(timeIntervalSince1970: 1_000))
        let provider = GoogleProvider(environment: environment, snapshotURL: missingSnapshotURL,
                                      now: { clock.now() })

        _ = try await provider.fetch()
        clock.advance(299)
        _ = try await provider.fetch()
        var count = await environment.requestCount()
        XCTAssertEqual(count, 2)

        clock.advance(2)
        _ = try await provider.fetch()
        count = await environment.requestCount()
        XCTAssertEqual(count, 4)
    }

    func testStaleSnapshotIsIgnored() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let url = try writeSnapshot(#"{"written_at":1799395199,"quota":{"gemini-5h":{"remaining_fraction":0.2}}}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let provider = GoogleProvider(environment: FakeGoogleEnvironment(servers: []),
                                      snapshotURL: url, now: { now })

        let result = try await provider.fetch().result
        XCTAssertEqual(result, .notRunning)
    }

    func testBrokenSnapshotIsIgnored() async throws {
        let url = try writeSnapshot("not json")
        defer { try? FileManager.default.removeItem(at: url) }
        let provider = GoogleProvider(environment: FakeGoogleEnvironment(servers: []),
                                      snapshotURL: url)

        let result = try await provider.fetch().result
        XCTAssertEqual(result, .notRunning)
    }

    func testLanguageServerUsageWinsWithoutReadingSnapshot() async throws {
        let reads = LockedInt()
        let provider = GoogleProvider(
            environment: FakeGoogleEnvironment(), snapshotURL: missingSnapshotURL,
            readSnapshot: { _ in reads.increment(); return nil }
        )

        let snapshot = try await provider.fetch()

        guard case .usage(let usage, _, _) = snapshot.result else {
            return XCTFail("expected language-server usage")
        }
        XCTAssertEqual(try XCTUnwrap(usage.fiveHour).utilization, 20, accuracy: 0.001)
        XCTAssertEqual(reads.value(), 0)
        XCTAssertNil(usage.sourceDescription)
    }

    func testMissingLanguageServerUsesFreshSnapshot() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let writtenAt = now.addingTimeInterval(-720).timeIntervalSince1970
        let url = try writeSnapshot(#"{"written_at":\#(writtenAt),"quota":{"gemini-weekly":{"remaining_fraction":0.25,"reset_in_seconds":86400}}}"#)
        defer { try? FileManager.default.removeItem(at: url) }
        let provider = GoogleProvider(environment: FakeGoogleEnvironment(servers: []),
                                      snapshotURL: url, now: { now })

        let snapshot = try await provider.fetch()

        guard case .usage(let usage, _, _) = snapshot.result else {
            return XCTFail("expected snapshot usage")
        }
        XCTAssertNil(usage.fiveHour)
        XCTAssertEqual(try XCTUnwrap(usage.sevenDay).utilization, 75, accuracy: 0.001)
        XCTAssertEqual(usage.sourceDescription, "From Antigravity CLI")
        XCTAssertEqual(snapshot.fetchedAt, now.addingTimeInterval(-720))
    }

    func testSnapshotFreshnessNamesCLIInSubmenu() {
        let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = Usage(fiveHour: nil, sevenDay: .init(utilization: 75, resetsAt: nil),
                          sourceDescription: "From Antigravity CLI")

        XCTAssertEqual(
            MenuPresentation.statusLines(for: .ok(usage, fetchedAt: fetchedAt),
                                         now: fetchedAt.addingTimeInterval(720)),
            ["From Antigravity CLI · updated 12 min ago"]
        )
    }

    private func writeSnapshot(_ contents: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("aistatusbar-snapshot-\(UUID().uuidString).json")
        try Data(contents.utf8).write(to: url)
        return url
    }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    func increment() { lock.withLock { stored += 1 } }
    func value() -> Int { lock.withLock { stored } }
}

private final class LockedGoogleClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) { self.value = value }
    func now() -> Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
}

private actor FakeGoogleEnvironment: GoogleQuotaEnvironment {
    private let servers: [GoogleLanguageServer]
    private let summaryStatus: Int
    private let fallbackStatus: Int
    private var requests = 0

    init(servers: [GoogleLanguageServer] = [GoogleLanguageServer(pid: 42, csrfToken: "csrf", extensionServerPort: 9_001)],
         summaryStatus: Int = 200,
         fallbackStatus: Int = 200) {
        self.servers = servers
        self.summaryStatus = summaryStatus
        self.fallbackStatus = fallbackStatus
    }

    func languageServers() async throws -> [GoogleLanguageServer] { servers }
    func listeningPorts(for pid: Int32) async throws -> [Int] { [9_001] }

    func post(port: Int, path: String, csrfToken: String) async throws -> GoogleLocalResponse {
        requests += 1
        if path.hasSuffix("GetUnleashData") { return GoogleLocalResponse(statusCode: 200, data: Data("{}".utf8)) }
        if path.hasSuffix("RetrieveUserQuotaSummary") {
            return GoogleLocalResponse(statusCode: summaryStatus,
                data: Data(#"{"groups":[{"name":"Gemini Models","fiveHour":{"remainingFraction":0.8}}]}"#.utf8))
        }
        return GoogleLocalResponse(statusCode: fallbackStatus,
            data: Data(#"{"userStatus":{"cascadeModelConfigData":{"clientModelConfigs":[{"quotaInfo":{"remainingFraction":0.8}}]}}}"#.utf8))
    }

    func requestCount() -> Int { requests }
}


final class LossyAccountDecodingTests: XCTestCase {
    func testUnknownKindIsSkippedNotWholeList() throws {
        let json = """
        [{"id":"\(UUID().uuidString)","name":"Claude 2","kind":"claudeOAuth"},
         {"id":"\(UUID().uuidString)","name":"Future","kind":"someFutureProvider"},
         {"id":"\(UUID().uuidString)","name":"Google","kind":"google"}]
        """
        let list = AccountStore.decodeAccounts(Data(json.utf8))
        XCTAssertEqual(list.map(\.name), ["Claude 2", "Google"])
    }

    func testGarbageGivesEmpty() {
        XCTAssertEqual(AccountStore.decodeAccounts(Data("not json".utf8)), [])
    }
}

final class GoogleAutoDiscoveryTests: XCTestCase {
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "aistatusbar.test.\(UUID().uuidString)")! }

    func testGoogleRowAppearsWhenAntigravityInstalled() {
        let store = AccountStore(defaults: defaults(), hasClaudeMain: { false }, hasCodex: { false },
                                 hasGrok: { false }, hasGoogle: { true })
        XCTAssertEqual(store.accounts.map(\.kind), [.google])
    }

    func testRemovedGoogleRowStaysRemoved() {
        let d = defaults()
        let first = AccountStore(defaults: d, hasClaudeMain: { false }, hasCodex: { false },
                                 hasGrok: { false }, hasGoogle: { true })
        first.remove(id: first.accounts[0].id)
        let again = AccountStore(defaults: d, hasClaudeMain: { false }, hasCodex: { false },
                                 hasGrok: { false }, hasGoogle: { true })
        XCTAssertTrue(again.accounts.isEmpty)
    }
}
