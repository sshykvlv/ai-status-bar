import Foundation

struct GrokAuth: Equatable {
    let accessToken: String
    let userID: String
    let email: String?
    let expiresAt: Date?

    static var defaultURL: URL {
        let home = ProcessInfo.processInfo.environment["GROK_HOME"]
            .map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok")
        return home.appendingPathComponent("auth.json")
    }

    // Read-only: auth.json belongs to the Grok CLI and must never be refreshed here.
    static func load(from url: URL = defaultURL) -> GrokAuth? {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        // Порядок ключей словаря случаен — сортируем, чтобы выбор записи был стабильным.
        let entries = root.keys.sorted().compactMap { root[$0] as? [String: Any] }.filter {
            !(($0["key"] as? String) ?? "").isEmpty && !(($0["user_id"] as? String) ?? "").isEmpty
        }
        // Токен уходит на api.x.ai, поэтому берём только запись, выданную ровно auth.x.ai:
        // префикс пропустил бы auth.x.ai.evil.com. Запись без издателя — только если она одна.
        let entry = entries.first {
            guard let issuer = ($0["oidc_issuer"] as? String).flatMap(URL.init(string:)) else { return false }
            return issuer.scheme == "https" && issuer.host == "auth.x.ai"
        } ?? (entries.count == 1 ? entries.first : nil)

        guard let entry,
              let key = entry["key"] as? String,
              let userID = entry["user_id"] as? String
        else { return nil }
        let expiresAt = (entry["expires_at"] as? String).flatMap(parseDate)
        let email = (entry["email"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return GrokAuth(accessToken: key, userID: userID, email: email, expiresAt: expiresAt)
    }

    func isExpired(now: Date = .now) -> Bool {
        expiresAt.map { $0 <= now } ?? false
    }

    private static func parseDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        return ISO8601DateFormatter().date(from: value)
    }
}

struct GrokProvider {
    let session: URLSession
    init(session: URLSession = .shared) { self.session = session }

    func fetchUsage(auth: GrokAuth) async throws -> Usage {
        guard !auth.isExpired() else { throw FetchError.unauthorized }
        var request = URLRequest(url: URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!)
        request.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("xai-grok-cli", forHTTPHeaderField: "X-XAI-Token-Auth")
        request.setValue(auth.userID, forHTTPHeaderField: "x-userid")

        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw FetchError.fromNetwork(error) }
        guard let http = response as? HTTPURLResponse else {
            throw FetchError.badResponse("non-HTTP response")
        }
        switch http.statusCode {
        case 200: return try GrokUsageParser.parse(data)
        case 401, 403: throw FetchError.unauthorized
        case 429: throw FetchError.rateLimited
        case let status: throw FetchError.badResponse("HTTP \(status)")
        }
    }
}
