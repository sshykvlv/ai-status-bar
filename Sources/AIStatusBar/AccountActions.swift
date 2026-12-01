import Foundation

enum AccountProviderAddResult: Equatable {
    case started
    case added
    case alreadyExists
}

struct AccountProvider: Equatable {
    typealias AddAction = @MainActor (AccountStore, @escaping () -> Void) -> AccountProviderAddResult
    typealias ReconnectAction = @MainActor (AccountStore, UUID, @escaping () -> Void) -> Void

    let id: String
    let label: String
    let sourceDescription: String
    let accountKinds: [AccountKind]
    private let addAction: AddAction
    private let reconnectAction: ReconnectAction?

    var canReconnect: Bool { reconnectAction != nil }

    @MainActor
    func add(to store: AccountStore, onDone: @escaping () -> Void) -> AccountProviderAddResult {
        addAction(store, onDone)
    }

    @MainActor
    func reconnect(store: AccountStore, accountID: UUID, onDone: @escaping () -> Void) {
        reconnectAction?(store, accountID, onDone)
    }

    static func == (lhs: AccountProvider, rhs: AccountProvider) -> Bool { lhs.id == rhs.id }

    /// Chooser copy, add behavior, and account routing live in one registry record.
    static let all: [AccountProvider] = [
        AccountProvider(
            id: "claude", label: "Claude",
            sourceDescription: "Signs in with Anthropic in your browser and stores a separate session in Keychain.",
            accountKinds: [.claudeMain, .claudeOAuth],
            addAction: { store, onDone in
                OAuthFlow.shared.start(store: store, onDone: onDone)
                return .started
            },
            reconnectAction: { store, id, onDone in
                OAuthFlow.shared.start(store: store, reloginID: id, onDone: onDone)
            }
        ),
        AccountProvider(
            id: "codex", label: "Codex",
            sourceDescription: "Signs in with OpenAI in your browser and stores a separate session in Keychain.",
            accountKinds: [.codex, .codexOAuth],
            addAction: { store, onDone in
                CodexOAuthFlow.shared.start(store: store, onDone: onDone)
                return .started
            },
            reconnectAction: { store, id, onDone in
                CodexOAuthFlow.shared.start(store: store, reloginID: id, onDone: onDone)
            }
        ),
        AccountProvider(
            id: "google", label: "Google",
            sourceDescription: "Reads quota from Antigravity.app or an Antigravity CLI status-line snapshot.",
            accountKinds: [.google],
            addAction: { store, onDone in
                guard store.addProviderIfMissing(.google) else { return .alreadyExists }
                onDone()
                return .added
            }, reconnectAction: nil
        ),
        AccountProvider(
            id: "grok", label: "Grok",
            sourceDescription: "Reads the existing Grok CLI session from ~/.grok/auth.json read-only.",
            accountKinds: [.grok],
            addAction: { store, onDone in
                guard store.addProviderIfMissing(.grok) else { return .alreadyExists }
                onDone()
                return .added
            }, reconnectAction: nil
        ),
    ]

    static var claude: AccountProvider { named("claude") }
    static var codex: AccountProvider { named("codex") }
    static var google: AccountProvider { named("google") }
    static var grok: AccountProvider { named("grok") }

    private static func named(_ id: String) -> AccountProvider { all.first { $0.id == id }! }
}

enum AccountActionPolicy {
    static func provider(for kind: AccountKind) -> AccountProvider? {
        AccountProvider.all.first { $0.accountKinds.contains(kind) }
    }
}
