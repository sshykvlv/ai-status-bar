import XCTest
@testable import AIStatusBar

final class PollerTests: XCTestCase {
    func testBackoffScheduleShape() {
        XCTAssertEqual(Poller.backoffSchedule, [120, 240, 480, 900])
        XCTAssertEqual(Poller.interval, 60)
    }

    /// Прогноз расхода пересобирает Usage — ни одно поле по дороге теряться не должно.
    @MainActor
    func testPollKeepsEveryUsageFieldThroughBurnRateForecast() async {
        let store = AccountStore(defaults: UserDefaults(suiteName: "aistatusbar.test.\(UUID().uuidString)")!,
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let id = UUID()
        store.add(Account(id: id, name: "Test", kind: .claudeMain, email: nil,
                          claudeConfigDir: "/unused-because-fetch-is-injected"))
        let fetched = Usage(fiveHour: .init(utilization: 10, resetsAt: nil),
                            sevenDay: .init(utilization: 20, resetsAt: nil),
                            details: [UsageDetail(name: "Group", fiveHour: nil,
                                                  sevenDay: .init(utilization: 5, resetsAt: nil))],
                            statusMessage: "status", sourceDescription: "source",
                            scoped: [ScopedLimit(label: "Fable", window: .init(utilization: 57, resetsAt: nil))])
        let poller = Poller(store: store, fetchUsage: { _ in fetched })

        await poller.pollAll(force: true)

        guard case .ok(let usage, _) = poller.state(for: id) else {
            return XCTFail("expected .ok, got \(poller.state(for: id))")
        }
        XCTAssertEqual(usage, fetched)
    }

    /// Группы Google получают прогноз по своим окнам, по часам опроса: 20% → 50%
    /// за 15 минут = 2%/мин, оставшиеся 50% кончатся через 25 минут.
    @MainActor
    func testGoogleGroupWindowsGetBurnRateForecast() async {
        let store = AccountStore(defaults: UserDefaults(suiteName: "aistatusbar.test.\(UUID().uuidString)")!,
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let id = UUID()
        store.add(Account(id: id, name: "Test", kind: .claudeMain, email: nil,
                          claudeConfigDir: "/unused-because-fetch-is-injected"))
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let reset = base.addingTimeInterval(5 * 3_600)
        var clock = base
        var gemini: Double = 20
        let poller = Poller(store: store, now: { clock }, fetchUsage: { _ in
            Usage(fiveHour: .init(utilization: gemini, resetsAt: reset), sevenDay: nil,
                  details: [UsageDetail(name: "Gemini", fiveHour: .init(utilization: gemini, resetsAt: reset),
                                        sevenDay: .init(utilization: 10, resetsAt: reset))])
        })

        await poller.pollAll(force: true)
        clock = base.addingTimeInterval(15 * 60)
        gemini = 50
        await poller.pollAll(force: true)

        guard case .ok(let usage, _) = poller.state(for: id), let group = usage.details?.first else {
            return XCTFail("expected .ok with a Google group, got \(poller.state(for: id))")
        }
        XCTAssertEqual(group.fiveHour?.projectedExhaustion, base.addingTimeInterval(40 * 60))
        // Ровный расход — прогноза нет: окно не кончится раньше сброса.
        XCTAssertNil(group.sevenDay?.projectedExhaustion)
    }

    func testWorstUtilizationTakesMax() {
        let u = Usage(fiveHour: .init(utilization: 30, resetsAt: nil),
                      sevenDay: .init(utilization: 80, resetsAt: nil))
        XCTAssertEqual(u.worstUtilization, 80)
    }

    // menuWillOpen calls pollNow() (force: true) on every single menu open, and the
    // 60s timer does the same on every tick. For a Keychain-backed account (claudeMain/
    // claudeOAuth) an .unauthorized failure means SecItemCopyMatching came back denied —
    // retrying that on every forced poll re-surfaces the interactive macOS "wants to
    // access key ... in your keychain" dialog again and again, which is exactly what
    // "оно опять логинится" reports. A claudeMain account pointed at a bogus
    // claudeConfigDir reproduces .unauthorized deterministically with no real Keychain
    // prompt or network call: KeychainStore.claudeCodeService hashes the given path into
    // a service name that matches no real Keychain item (unlike CodexAuth.load, which
    // falls back to the real default ~/.codex when the given home has no auth.json —
    // that fallback made a .codex-based version of this test silently hit this
    // machine's real, logged-in Codex account instead of failing).
    @MainActor
    func testUnauthorizedAccountBacksOffAcrossForcedPolls() async {
        let store = AccountStore(defaults: UserDefaults(suiteName: "aistatusbar.test.\(UUID().uuidString)")!,
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let id = UUID()
        store.add(Account(id: id, name: "Test Claude", kind: .claudeMain, email: nil,
                          claudeConfigDir: "/tmp/aistatusbar-test-nonexistent-\(UUID().uuidString)"))

        let poller = Poller(store: store)
        await poller.pollAll(force: true)
        guard case .failed = poller.state(for: id) else {
            return XCTFail("expected .failed after the first unauthorized poll")
        }
        let gateAfterFirst = try? XCTUnwrap(poller.authNextAllowed[id])
        XCTAssertNotNil(gateAfterFirst, "an unauthorized failure must set a backoff gate")

        // Simulates exactly what menuWillOpen does on every open: another forced poll,
        // immediately. Within the backoff window this must NOT re-attempt the fetch —
        // otherwise every menu-open would flash the Keychain dialog again.
        await poller.pollAll(force: true)
        XCTAssertEqual(poller.authNextAllowed[id], gateAfterFirst,
                       "a forced poll inside the backoff window re-attempted the fetch instead of being gated")
    }

    /// Catches a forced menu/wake poll entering the same account while its first
    /// network fetch is suspended. The duplicate must finish without a second fetch.
    @MainActor
    func testConcurrentForcedPollsFetchEachAccountOnlyOnce() async {
        let store = AccountStore(defaults: UserDefaults(suiteName: "aistatusbar.test.\(UUID().uuidString)")!,
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        store.add(Account(id: UUID(), name: "Test", kind: .claudeMain, email: nil,
                          claudeConfigDir: "/unused-because-fetch-is-injected"))
        let fetcher = SuspendedUsageFetcher()
        let duplicateFinished = expectation(description: "duplicate poll is dropped")
        var updateCount = 0
        let poller = Poller(store: store, fetchUsage: { account in
            try await fetcher.fetch(account)
        })
        poller.onUpdate = { _ in updateCount += 1 }

        let first = Task { @MainActor in await poller.pollAll(force: true) }
        guard await fetcher.waitUntilStarted() else {
            first.cancel()
            await fetcher.releaseAll()
            return XCTFail("first fetch did not start")
        }
        let duplicate = Task { @MainActor in
            await poller.pollAll(force: true)
            duplicateFinished.fulfill()
        }

        await fulfillment(of: [duplicateFinished], timeout: 1)
        let callsBeforeRelease = await fetcher.calls()
        XCTAssertEqual(callsBeforeRelease, 1,
                       "duplicate poll did not finish before the active fetch was released")
        await fetcher.releaseAll()
        await first.value
        await duplicate.value

        let totalCalls = await fetcher.calls()
        XCTAssertEqual(totalCalls, 1,
                       "overlapping forced polls started more than one fetch for the same account")
        XCTAssertEqual(updateCount, 1, "a dropped duplicate emitted a stale onUpdate callback")
    }

    @MainActor
    func testDifferentAccountsCanFetchConcurrently() async {
        let store = makeStore()
        let firstID = UUID()
        let secondID = UUID()
        store.add(Account(id: firstID, name: "First", kind: .claudeMain, email: nil))
        store.add(Account(id: secondID, name: "Second", kind: .claudeMain, email: nil))
        let fetcher = SuspendedUsageFetcher()
        let poll = Task { @MainActor in
            await Poller(store: store, fetchUsage: fetcher.fetch).pollAll(force: true)
        }

        let bothStarted = await fetcher.waitUntilStarted(count: 2)
        let startedIDs = await fetcher.startedAccountIDs()
        XCTAssertTrue(bothStarted, "different accounts were serialized behind one global guard")
        XCTAssertEqual(startedIDs, Set([firstID, secondID]))
        await fetcher.releaseAll()
        await poll.value
    }

    @MainActor
    func testWakeUpgradesAnAlreadyRunningPollToRetryUnauthorizedOnce() async {
        let store = makeStore()
        let id = UUID()
        store.add(Account(id: id, name: "Wake", kind: .claudeMain, email: nil))
        let fetcher = WakeRetryFetcher()
        var now = Date(timeIntervalSince1970: 1_000)
        let poller = Poller(store: store, now: { now }, fetchUsage: fetcher.fetch)

        await poller.pollAll(force: true)
        now.addTimeInterval(11)
        let active = Task { @MainActor in await poller.pollAll(force: true) }
        guard await fetcher.waitUntilUnauthorizedFetchStarted() else {
            active.cancel()
            return XCTFail("unauthorized fetch did not start")
        }
        await poller.pollAll(force: true, retryUnauthorizedOnce: true)
        await fetcher.releaseUnauthorizedFetch()
        await active.value

        let callCount = await fetcher.calls()
        XCTAssertEqual(callCount, 3,
                       "the overlapping wake request did not grant one unauthorized retry")
        guard case .ok = poller.state(for: id) else {
            return XCTFail("wake retry should recover the existing ok state")
        }
    }

    @MainActor
    func testCancellationReleasesSingleFlightGuard() async {
        let store = makeStore()
        store.add(Account(id: UUID(), name: "Cancel", kind: .claudeMain, email: nil))
        let fetcher = CancellationFetcher()
        let poller = Poller(store: store, fetchUsage: fetcher.fetch)

        let first = Task { @MainActor in await poller.pollAll(force: true) }
        guard await fetcher.waitUntilStarted(count: 1) else {
            first.cancel()
            return XCTFail("cancellable fetch did not start")
        }
        first.cancel()
        await first.value
        guard case .pending = poller.state(for: store.accounts[0].id) else {
            return XCTFail("cancelling a poll should not publish a false offline state")
        }
        await poller.pollAll(force: true)

        let callCount = await fetcher.calls()
        XCTAssertEqual(callCount, 2,
                       "cancellation left the account permanently marked in flight")
    }

    @MainActor
    func testProviderShapedCancellationDoesNotPublishOffline() async {
        let store = makeStore()
        let id = UUID()
        store.add(Account(id: id, name: "Network cancel", kind: .claudeMain, email: nil))
        var calls = 0
        let poller = Poller(store: store, fetchUsage: { _ in
            calls += 1
            if calls == 1 { throw FetchError.cancelled }
            return Usage(fiveHour: .init(utilization: 20, resetsAt: nil), sevenDay: nil)
        })

        await poller.pollAll(force: true)
        guard case .pending = poller.state(for: id) else {
            return XCTFail("a URLSession cancellation should preserve the previous state")
        }
        await poller.pollAll(force: true)
        guard case .ok = poller.state(for: id) else {
            return XCTFail("the cancellation guard was not released for the next poll")
        }
        XCTAssertEqual(calls, 2)
    }

    @MainActor
    func testHintRowIsNotKeptAsStaleAfterAFailure() async {
        let store = makeStore()
        let id = UUID()
        store.add(Account(id: id, name: "Hint", kind: .claudeMain, email: nil))
        var calls = 0
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let poller = Poller(store: store, now: { clock }, fetchUsage: { _ in
            calls += 1
            if calls == 1 {
                return Usage(fiveHour: nil, sevenDay: nil, statusMessage: "Open Antigravity to see quota")
            }
            throw FetchError.network("offline")
        })

        await poller.pollAll(force: true)
        guard case .ok = poller.state(for: id) else { return XCTFail("expected the hint row first") }
        clock = clock.addingTimeInterval(60)
        await poller.pollAll(force: true)
        XCTAssertEqual(calls, 2)
        guard case .failed = poller.state(for: id) else {
            return XCTFail("a hint message must not be shown as stale usage")
        }
    }

    @MainActor
    private func makeStore() -> AccountStore {
        AccountStore(defaults: UserDefaults(suiteName: "aistatusbar.test.\(UUID().uuidString)")!,
                     hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
    }
}

private actor SuspendedUsageFetcher {
    private(set) var callCount = 0
    private var accountIDs: Set<UUID> = []
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func fetch(_ account: Account) async throws -> Usage {
        callCount += 1
        accountIDs.insert(account.id)
        if callCount == 1 {
            await withCheckedContinuation { continuations.append($0) }
        }
        return Usage(fiveHour: .init(utilization: 20, resetsAt: nil), sevenDay: nil)
    }

    func waitUntilStarted(count: Int = 1) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while callCount < count, clock.now < deadline { await Task.yield() }
        return callCount >= count
    }

    func calls() -> Int { callCount }
    func startedAccountIDs() -> Set<UUID> { accountIDs }

    func releaseAll() {
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor WakeRetryFetcher {
    private var callCount = 0
    private var unauthorizedContinuation: CheckedContinuation<Void, Never>?

    func fetch(_ account: Account) async throws -> Usage {
        callCount += 1
        if callCount == 2 {
            await withCheckedContinuation { unauthorizedContinuation = $0 }
            throw FetchError.unauthorized
        }
        return Usage(fiveHour: .init(utilization: 20, resetsAt: nil), sevenDay: nil)
    }

    func waitUntilUnauthorizedFetchStarted() async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while callCount < 2, clock.now < deadline { await Task.yield() }
        return callCount >= 2
    }

    func releaseUnauthorizedFetch() { unauthorizedContinuation?.resume() }
    func calls() -> Int { callCount }
}

private actor CancellationFetcher {
    private var callCount = 0

    func fetch(_ account: Account) async throws -> Usage {
        callCount += 1
        if callCount == 1 {
            try await Task.sleep(nanoseconds: 60_000_000_000)
        }
        return Usage(fiveHour: .init(utilization: 20, resetsAt: nil), sevenDay: nil)
    }

    func waitUntilStarted(count: Int) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while callCount < count, clock.now < deadline { await Task.yield() }
        return callCount >= count
    }

    func calls() -> Int { callCount }
}

final class AccountStoreTests: XCTestCase {
    private func ephemeralDefaults() -> UserDefaults {
        let d = UserDefaults(suiteName: "aistatusbar.test.\(UUID().uuidString)")!
        return d
    }

    func testDiscoversNoBuiltinsWhenAbsent() {
        let store = AccountStore(defaults: ephemeralDefaults(),
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertTrue(store.accounts.isEmpty)
    }

    func testDiscoversClaudeMainAndCodex() {
        let store = AccountStore(defaults: ephemeralDefaults(),
                                 hasClaudeMain: { true }, hasCodex: { true }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertEqual(store.accounts.first?.kind, .claudeMain)
        XCTAssertEqual(store.accounts.last?.kind, .codex)
    }

    func testDiscoversGrokAfterCodex() {
        let store = AccountStore(defaults: ephemeralDefaults(),
                                 hasClaudeMain: { true }, hasCodex: { true }, hasGrok: { true }, hasGoogle: { false })
        XCTAssertEqual(store.accounts.map(\.kind), [.claudeMain, .codex, .grok])
    }

    func testGrokStaysLastWhenOtherAccountsAreAdded() {
        let store = AccountStore(defaults: ephemeralDefaults(),
                                 hasClaudeMain: { false }, hasCodex: { true }, hasGrok: { true }, hasGoogle: { false })
        store.add(Account(id: UUID(), name: "Claude 2", kind: .claudeOAuth, email: nil))
        XCTAssertEqual(store.accounts.map(\.kind), [.claudeOAuth, .codex, .grok])
    }

    func testRemovingBuiltinGrokDismissesItPermanently() throws {
        let defaults = ephemeralDefaults()
        let store = AccountStore(defaults: defaults,
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { true }, hasGoogle: { false })
        let id = try XCTUnwrap(store.accounts.first(where: { $0.kind == .grok })?.id)
        store.remove(id: id)

        let restarted = AccountStore(defaults: defaults,
                                     hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { true }, hasGoogle: { false })
        XCTAssertTrue(store.dismissedBuiltins.contains(AccountKind.grok.rawValue))
        XCTAssertFalse(restarted.accounts.contains { $0.kind == .grok })
    }

    func testAddKeepsCodexLast() {
        let store = AccountStore(defaults: ephemeralDefaults(),
                                 hasClaudeMain: { false }, hasCodex: { true }, hasGrok: { false }, hasGoogle: { false })
        store.add(Account(id: UUID(), name: "Claude 2", kind: .claudeOAuth, email: nil))
        XCTAssertEqual(store.accounts.last?.kind, .codex)
        XCTAssertEqual(store.accounts.first?.kind, .claudeOAuth)
    }

    func testPersistenceRoundtrip() {
        let d = ephemeralDefaults()
        let store1 = AccountStore(defaults: d, hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let id = UUID()
        store1.add(Account(id: id, name: "Extra", kind: .claudeOAuth, email: "a@b.c"))
        let store2 = AccountStore(defaults: d, hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertEqual(store2.accounts.first(where: { $0.id == id })?.name, "Extra")
    }

    func testMigratingBuiltinCodexPreservesRowAndPreventsRediscovery() throws {
        let defaults = ephemeralDefaults()
        let store = AccountStore(defaults: defaults, hasClaudeMain: { true }, hasCodex: { true }, hasGrok: { false }, hasGoogle: { false })
        let original = try XCTUnwrap(store.accounts.first(where: { $0.kind == .codex }))
        let originalIndex = try XCTUnwrap(store.accounts.firstIndex(where: { $0.id == original.id }))

        store.migrateToOwned(id: original.id, kind: .codexOAuth,
                             email: "sasha@ykv.lv", plan: "Pro")

        let migrated = try XCTUnwrap(store.accounts.first(where: { $0.id == original.id }))
        XCTAssertEqual(migrated.name, original.name)
        XCTAssertEqual(migrated.kind, .codexOAuth)
        XCTAssertEqual(migrated.email, "sasha@ykv.lv")
        XCTAssertEqual(migrated.plan, "Pro")
        XCTAssertNil(migrated.codexHome)
        XCTAssertEqual(store.accounts.firstIndex(where: { $0.id == original.id }), originalIndex)
        XCTAssertTrue(store.dismissedBuiltins.contains(AccountKind.codex.rawValue))

        let restarted = AccountStore(defaults: defaults, hasClaudeMain: { true }, hasCodex: { true }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertEqual(restarted.accounts.filter { $0.kind == .codexOAuth }.count, 1)
        XCTAssertFalse(restarted.accounts.contains { $0.kind == .codex })
    }

    func testMigratingBuiltinClaudePreservesRowAndPreventsRediscovery() throws {
        let defaults = ephemeralDefaults()
        let store = AccountStore(defaults: defaults, hasClaudeMain: { true }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let original = try XCTUnwrap(store.accounts.first)

        store.migrateToOwned(id: original.id, kind: .claudeOAuth,
                             email: "sasha@ykv.lv", plan: "Max")

        let migrated = try XCTUnwrap(store.accounts.first)
        XCTAssertEqual(migrated.id, original.id)
        XCTAssertEqual(migrated.name, original.name)
        XCTAssertEqual(migrated.kind, .claudeOAuth)
        XCTAssertNil(migrated.claudeConfigDir)
        XCTAssertTrue(store.dismissedBuiltins.contains(AccountKind.claudeMain.rawValue))

        let restarted = AccountStore(defaults: defaults, hasClaudeMain: { true }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertEqual(restarted.accounts.map(\.kind), [.claudeOAuth])
    }

    func testReconnectWithoutReturnedIdentityKeepsKnownIdentity() throws {
        let store = AccountStore(defaults: ephemeralDefaults(),
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let id = UUID()
        store.add(Account(id: id, name: "Work", kind: .codex,
                          email: "known@ykv.lv", plan: "Pro",
                          codexHome: "/tmp/work-codex"))

        store.migrateToOwned(id: id, kind: .codexOAuth, email: nil, plan: nil)

        let migrated = try XCTUnwrap(store.accounts.first)
        XCTAssertEqual(migrated.email, "known@ykv.lv")
        XCTAssertEqual(migrated.plan, "Pro")
    }

    func testRenameAndRemove() {
        let store = AccountStore(defaults: ephemeralDefaults(),
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let id = UUID()
        store.add(Account(id: id, name: "Old", kind: .claudeOAuth, email: nil))
        store.rename(id: id, to: "New")
        XCTAssertEqual(store.accounts.first?.name, "New")
        store.remove(id: id)
        XCTAssertTrue(store.accounts.isEmpty)
    }

    func testSetEmailPersistsEmailAndPlan() {
        let store = AccountStore(defaults: ephemeralDefaults(),
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let id = UUID()
        store.add(Account(id: id, name: "Claude", kind: .claudeMain, email: nil))
        store.setEmail(id: id, "sasha@ykv.lv", plan: "Max 20x")
        XCTAssertEqual(store.accounts.first?.email, "sasha@ykv.lv")
        XCTAssertEqual(store.accounts.first?.plan, "Max 20x")
    }

    func testRemovingBuiltinDismissesItPermanently() throws {
        let defaults = ephemeralDefaults()
        let store1 = AccountStore(defaults: defaults, hasClaudeMain: { true }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let id = try XCTUnwrap(store1.accounts.first(where: { $0.kind == .claudeMain })?.id)
        store1.remove(id: id)
        XCTAssertTrue(store1.accounts.isEmpty)
        // Restart with the same "builtin present" signal — dismissal must stick.
        let store2 = AccountStore(defaults: defaults, hasClaudeMain: { true }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertFalse(store2.accounts.contains { $0.kind == .claudeMain })
    }

    // Removing a manually-added Codex account (one with its own codexHome) must NOT
    // dismiss the auto-detected builtin Codex — only the builtin (codexHome == nil) does.
    func testRemovingAddedCodexDoesNotDismissBuiltin() throws {
        let defaults = ephemeralDefaults()
        let store = AccountStore(defaults: defaults, hasClaudeMain: { false }, hasCodex: { true }, hasGrok: { false }, hasGoogle: { false })
        let addedID = UUID()
        store.add(Account(id: addedID, name: "Work", kind: .codex, email: nil,
                          codexHome: "/tmp/second-codex-home"))
        store.remove(id: addedID)
        XCTAssertFalse(store.dismissedBuiltins.contains(AccountKind.codex.rawValue))
        // Builtin codex is still present after a restart.
        let store2 = AccountStore(defaults: defaults, hasClaudeMain: { false }, hasCodex: { true }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertTrue(store2.accounts.contains { $0.kind == .codex && $0.codexHome == nil })
    }

    // Removing a manually-added Claude CLI profile (its own claudeConfigDir) must NOT
    // dismiss the auto-detected builtin claudeMain — only the builtin (configDir == nil) does.
    func testRemovingAddedClaudeCLIProfileDoesNotDismissBuiltin() throws {
        let defaults = ephemeralDefaults()
        let store = AccountStore(defaults: defaults, hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let addedID = UUID()
        store.add(Account(id: addedID, name: "Claude 2", kind: .claudeMain, email: nil,
                          claudeConfigDir: "/tmp/second-claude-home"))
        store.remove(id: addedID)
        XCTAssertFalse(store.dismissedBuiltins.contains(AccountKind.claudeMain.rawValue))
        // Builtin claudeMain is still discoverable after a restart.
        let store2 = AccountStore(defaults: defaults, hasClaudeMain: { true }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertTrue(store2.accounts.contains { $0.kind == .claudeMain && $0.claudeConfigDir == nil })
    }

    // A manually-added Claude CLI profile must coexist with the auto-detected default
    // builtin — a CLAUDE_CONFIG_DIR profile is a *different* Keychain entry, not a
    // substitute for the default ~/.claude one.
    func testBuiltinClaudeMainCoexistsWithCLIProfile() {
        let defaults = ephemeralDefaults()
        let store = AccountStore(defaults: defaults, hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        store.add(Account(id: UUID(), name: "Claude 2", kind: .claudeMain, email: nil,
                          claudeConfigDir: "/tmp/second-claude-home"))
        // Restart with the default builtin now present too.
        let store2 = AccountStore(defaults: defaults, hasClaudeMain: { true }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertTrue(store2.accounts.contains { $0.kind == .claudeMain && $0.claudeConfigDir == nil })
        XCTAssertTrue(store2.accounts.contains { $0.claudeConfigDir == "/tmp/second-claude-home" })
    }

    func testLegacyAccountJSONWithoutRenewsOnDecodes() throws {
        let id = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let json = """
        {"id":"\(id.uuidString)","name":"Grok","kind":"grok","email":"a@b.c","plan":"SuperGrok","codexHome":null,"claudeConfigDir":null}
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(Account.self, from: json)

        XCTAssertEqual(decoded, Account(id: id, name: "Grok", kind: .grok, email: "a@b.c", plan: "SuperGrok"))
        XCTAssertNil(decoded.renewsOn)
    }

    func testSetRenewalPersistsThroughFreshStore() throws {
        let defaults = ephemeralDefaults()
        let store = AccountStore(defaults: defaults,
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        let id = UUID()
        store.add(Account(id: id, name: "Grok", kind: .grok, email: nil))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))

        store.setRenewal(id: id, date)
        let restarted = AccountStore(defaults: defaults,
                                     hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertEqual(restarted.accounts.first(where: { $0.id == id })?.renewsOn, date)

        store.setRenewal(id: id, nil)
        let cleared = AccountStore(defaults: defaults,
                                   hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        XCTAssertNil(cleared.accounts.first(where: { $0.id == id })?.renewsOn)
    }
}
