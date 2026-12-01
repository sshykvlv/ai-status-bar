import XCTest
@testable import AIStatusBar

final class AccountActionsTests: XCTestCase {
    func testGrokKindIsBuiltinAndDistinctFromCodex() {
        XCTAssertEqual(AccountKind.grok.rawValue, "grok")
        XCTAssertFalse(AccountKind.grok.isCodex)
        XCTAssertFalse(AccountKind.grok.isOwned)
    }

    func testEveryAccountKindRoutesReconnectToItsProvider() {
        XCTAssertEqual(AccountActionPolicy.provider(for: .claudeMain), .claude)
        XCTAssertEqual(AccountActionPolicy.provider(for: .claudeOAuth), .claude)
        XCTAssertEqual(AccountActionPolicy.provider(for: .codex), .codex)
        XCTAssertEqual(AccountActionPolicy.provider(for: .codexOAuth), .codex)
        XCTAssertEqual(AccountActionPolicy.provider(for: .grok), .grok)
        XCTAssertEqual(AccountActionPolicy.provider(for: .google), .google)
        XCTAssertFalse(AccountProvider.grok.canReconnect)
        XCTAssertFalse(AccountProvider.google.canReconnect)
    }

    func testProviderLabelsMatchChooserButtons() {
        XCTAssertEqual(AccountProvider.claude.label, "Claude")
        XCTAssertEqual(AccountProvider.codex.label, "Codex")
        XCTAssertEqual(AccountProvider.google.label, "Google")
        XCTAssertEqual(AccountProvider.grok.label, "Grok")
        XCTAssertEqual(AccountProvider.all.map(\.label), ["Claude", "Codex", "Google", "Grok"])
        XCTAssertEqual(AccountProvider.google.sourceDescription,
                       "Reads quota from Antigravity.app or an Antigravity CLI status-line snapshot.")
    }

    func testAddingGoogleAndGrokTwiceDoesNotDuplicateRows() {
        let defaults = UserDefaults(suiteName: "aistatusbar.test.\(UUID().uuidString)")!
        let store = AccountStore(defaults: defaults,
                                 hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })

        XCTAssertTrue(store.addProviderIfMissing(.google))
        XCTAssertFalse(store.addProviderIfMissing(.google))
        XCTAssertTrue(store.addProviderIfMissing(.grok))
        XCTAssertFalse(store.addProviderIfMissing(.grok))

        XCTAssertEqual(store.accounts.filter { $0.kind == .google }.count, 1)
        XCTAssertEqual(store.accounts.filter { $0.kind == .grok }.count, 1)
    }

    func testDiscoveredGrokKeepsExistingOrderAheadOfGoogle() {
        let defaults = UserDefaults(suiteName: "aistatusbar.test.\(UUID().uuidString)")!
        let initial = AccountStore(defaults: defaults,
                                   hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { false }, hasGoogle: { false })
        initial.addProviderIfMissing(.google)

        let restarted = AccountStore(defaults: defaults,
                                     hasClaudeMain: { false }, hasCodex: { false }, hasGrok: { true }, hasGoogle: { false })

        XCTAssertEqual(restarted.accounts.map(\.kind), [.grok, .google])
    }
}
