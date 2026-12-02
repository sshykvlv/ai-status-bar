import Foundation
import os

struct GoogleLanguageServer: Equatable {
    let pid: Int32
    let csrfToken: String
    let extensionServerPort: Int
}

struct GoogleLocalResponse: Equatable {
    let statusCode: Int
    let data: Data
}

protocol GoogleQuotaEnvironment: Sendable {
    func languageServers() async throws -> [GoogleLanguageServer]
    func listeningPorts(for pid: Int32) async throws -> [Int]
    func post(port: Int, path: String, csrfToken: String) async throws -> GoogleLocalResponse
}

enum GoogleProviderResult: Equatable {
    case notRunning
    case usage(Usage, email: String?, plan: String?)
}

struct GoogleProviderSnapshot: Equatable {
    let result: GoogleProviderResult
    let fetchedAt: Date
}

actor GoogleProvider {
    static let minimumInterval: TimeInterval = 300
    static let snapshotMaximumAge: TimeInterval = 7 * 24 * 60 * 60

    private enum CachedOutcome {
        case success(GoogleProviderSnapshot)
        case failure(FetchError)
    }

    private let environment: GoogleQuotaEnvironment
    private let snapshotURL: URL
    private let readSnapshot: @Sendable (URL) -> Data?
    private let now: @Sendable () -> Date
    private var cached: (attemptedAt: Date, outcome: CachedOutcome)?

    init(environment: GoogleQuotaEnvironment = LocalAntigravityEnvironment(),
         snapshotURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/AIStatusBar/antigravity-quota.json"),
         readSnapshot: @escaping @Sendable (URL) -> Data? = { try? Data(contentsOf: $0) },
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.environment = environment
        self.snapshotURL = snapshotURL
        self.readSnapshot = readSnapshot
        self.now = now
    }

    func fetch() async throws -> GoogleProviderSnapshot {
        let attemptedAt = now()
        if let cached, attemptedAt.timeIntervalSince(cached.attemptedAt) < Self.minimumInterval {
            switch cached.outcome {
            case .success(let snapshot): return snapshot
            case .failure(let error): throw error
            }
        }

        // «Не запущен» и отменённый опрос не кэшируем: иначе открытый следом Antigravity
        // ещё пять минут показывал бы «Open Antigravity», а отмена — блокировала бы опрос.
        do {
            let snapshot = try await fetchFresh(at: attemptedAt)
            cached = snapshot.result == .notRunning ? nil : (attemptedAt, .success(snapshot))
            return snapshot
        } catch let error as FetchError {
            cached = error == .cancelled ? nil : (attemptedAt, .failure(error))
            throw error
        } catch is CancellationError {
            cached = nil
            throw FetchError.cancelled
        } catch {
            let mapped = FetchError.fromNetwork(error)
            cached = (attemptedAt, .failure(mapped))
            throw mapped
        }
    }

    private func fetchFresh(at fetchedAt: Date) async throws -> GoogleProviderSnapshot {
        let servers = try await environment.languageServers()
        if !servers.isEmpty {
            do {
                if let snapshot = try await fetchLanguageServer(servers: servers, fetchedAt: fetchedAt) {
                    return snapshot
                }
            } catch {
                if let snapshot = fileSnapshot(now: fetchedAt) { return snapshot }
                throw error
            }
        }
        return fileSnapshot(now: fetchedAt)
            ?? GoogleProviderSnapshot(result: .notRunning, fetchedAt: fetchedAt)
    }

    private func fetchLanguageServer(servers: [GoogleLanguageServer],
                                     fetchedAt: Date) async throws -> GoogleProviderSnapshot? {
        var probeStatuses: [Int] = []
        var probeError: FetchError?
        var endpoint: (port: Int, token: String)?
        for server in servers {
            let listening = try await environment.listeningPorts(for: server.pid)
            let preferred = listening.contains(server.extensionServerPort) ? [server.extensionServerPort] : []
            let ports = unique(preferred + listening)
            for port in ports {
                do {
                    let response = try await environment.post(
                        port: port,
                        path: Self.servicePath("GetUnleashData"),
                        csrfToken: server.csrfToken
                    )
                    probeStatuses.append(response.statusCode)
                    if response.statusCode == 200 {
                        endpoint = (port, server.csrfToken)
                        break
                    }
                } catch let error as FetchError {
                    probeError = error
                } catch {
                    probeError = FetchError.fromNetwork(error)
                }
            }
            if endpoint != nil { break }
        }

        guard let endpoint else {
            if probeStatuses.contains(where: { $0 == 401 || $0 == 403 }) {
                throw FetchError.unauthorized
            }
            if let status = probeStatuses.last {
                throw FetchError.badResponse("Antigravity HTTP \(status)")
            }
            if let probeError { throw probeError }
            throw FetchError.badResponse("Antigravity language server has no listening port")
        }

        let summary = try await environment.post(
            port: endpoint.port,
            path: Self.servicePath("RetrieveUserQuotaSummary"),
            csrfToken: endpoint.token
        )
        if summary.statusCode == 200 {
            let usage = try GoogleUsageParser.parseSummary(summary.data)
            if Self.hasUsage(usage) {
                return GoogleProviderSnapshot(result: .usage(usage, email: nil, plan: nil),
                                              fetchedAt: fetchedAt)
            }
        }
        if summary.statusCode == 401 || summary.statusCode == 403 { throw FetchError.unauthorized }

        let fallback = try await environment.post(
            port: endpoint.port,
            path: Self.servicePath("GetUserStatus"),
            csrfToken: endpoint.token
        )
        switch fallback.statusCode {
        case 200:
            let parsed = try GoogleUsageParser.parseUserStatus(fallback.data)
            guard Self.hasUsage(parsed.usage) else { return nil }
            return GoogleProviderSnapshot(
                result: .usage(parsed.usage, email: parsed.email, plan: parsed.plan),
                fetchedAt: fetchedAt
            )
        case 401, 403:
            throw FetchError.unauthorized
        default:
            throw FetchError.badResponse("Antigravity HTTP \(fallback.statusCode)")
        }
    }

    private func fileSnapshot(now: Date) -> GoogleProviderSnapshot? {
        guard let data = readSnapshot(snapshotURL),
              let parsed = try? GoogleUsageParser.parseQuotaSnapshot(data, now: now),
              now.timeIntervalSince(parsed.writtenAt) <= Self.snapshotMaximumAge,
              Self.hasUsage(parsed.usage) else { return nil }
        var usage = parsed.usage
        usage.sourceDescription = "From Antigravity CLI"
        return GoogleProviderSnapshot(result: .usage(usage, email: nil, plan: nil),
                                      fetchedAt: parsed.writtenAt)
    }

    private static func hasUsage(_ usage: Usage) -> Bool {
        usage.fiveHour != nil || usage.sevenDay != nil
    }

    private static func servicePath(_ method: String) -> String {
        "/exa.language_server_pb.LanguageServerService/\(method)"
    }

    private func unique(_ ports: [Int]) -> [Int] {
        var seen = Set<Int>()
        return ports.filter { $0 > 0 && $0 <= 65_535 && seen.insert($0).inserted }
    }
}

enum GoogleProcessDetector {
    static func parsePS(_ output: String) -> [GoogleLanguageServer] {
        output.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let separator = line.firstIndex(where: \.isWhitespace),
                  let pid = Int32(line[..<separator]) else { return nil }
            let command = String(line[separator...]).trimmingCharacters(in: .whitespaces)
            let lowered = command.lowercased()
            guard lowered.contains("language_server"),
                  isAntigravity(command),
                  let token = argument("csrf_token", in: command),
                  let portString = argument("extension_server_port", in: command),
                  let port = Int(portString), (1...65_535).contains(port)
            else { return nil }
            return GoogleLanguageServer(pid: pid, csrfToken: token, extensionServerPort: port)
        }
    }

    /// Аргументы `lsof` для портов одного процесса. `-a` обязателен: без него условия
    /// `-iTCP -sTCP:LISTEN` и `-p` складываются по ИЛИ, и lsof отдаёт слушающие порты всех
    /// процессов пользователя — тогда CSRF-токен Antigravity ушёл бы на чужие локальные
    /// серверы и ssh-форварды.
    static func lsofArguments(for pid: Int32) -> [String] {
        ["-a", "-nP", "-iTCP", "-sTCP:LISTEN", "-p", String(pid)]
    }

    /// Порты берём только из строк, где второй столбец (PID) — нужный процесс: вторая
    /// защита на случай, если lsof всё же вернёт чужие строки.
    static func parseListeningPorts(_ output: String, pid: Int32) -> [Int] {
        let regex = try! NSRegularExpression(pattern: #":([0-9]{1,5})\s+\(LISTEN\)"#)
        var seen = Set<Int>()
        var result: [Int] = []
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            let columns = line.split(whereSeparator: \.isWhitespace)
            guard columns.count > 1, columns[1] == String(pid) else { continue }
            let range = NSRange(line.startIndex..., in: line)
            for match in regex.matches(in: line, range: range) {
                guard let swiftRange = Range(match.range(at: 1), in: line),
                      let port = Int(line[swiftRange]), (1...65_535).contains(port),
                      seen.insert(port).inserted else { continue }
                result.append(port)
            }
        }
        return result
    }

    private static func isAntigravity(_ command: String) -> Bool {
        let lowered = command.lowercased()
        if lowered.contains("/antigravity.app/") || lowered.contains("/antigravity/") { return true }
        guard let value = argument("app_data_dir", in: command) else { return false }
        return value.lowercased() == "antigravity"
    }

    private static func argument(_ name: String, in command: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let pattern = #"--"# + escaped + #"(?:=|\s+)(\"[^\"]*\"|'[^']*'|\S+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let range = Range(match.range(at: 1), in: command) else { return nil }
        let value = String(command[range])
        if value.count >= 2,
           (value.hasPrefix("\"") && value.hasSuffix("\"") || value.hasPrefix("'") && value.hasSuffix("'")) {
            return String(value.dropFirst().dropLast())
        }
        return value
    }
}

struct LocalAntigravityEnvironment: GoogleQuotaEnvironment {
    private let http = LocalAntigravityHTTP()

    func languageServers() async throws -> [GoogleLanguageServer] {
        // Только свои процессы (-x без -a): чужой language server нам не нужен. -ww — без обрезки
        // командной строки, где лежат --csrf_token и порт.
        GoogleProcessDetector.parsePS(try await run("/bin/ps", ["-xww", "-o", "pid=,command="]))
    }

    func listeningPorts(for pid: Int32) async throws -> [Int] {
        GoogleProcessDetector.parseListeningPorts(
            try await run("/usr/sbin/lsof", GoogleProcessDetector.lsofArguments(for: pid)),
            pid: pid
        )
    }

    func post(port: Int, path: String, csrfToken: String) async throws -> GoogleLocalResponse {
        try await http.post(port: port, path: path, csrfToken: csrfToken)
    }

    private func run(_ executable: String, _ arguments: [String]) async throws -> String {
        try await LocalCommand.run(executable, arguments)
    }
}

/// Запуск системной утилиты с потолком по времени. Без потолка зависший `ps` или `lsof`
/// навсегда держит опрос Google. stderr уходит в /dev/null: непрочитанный pipe у болтливой
/// утилиты заполняется и блокирует её.
///
/// По таймауту ответ отдаётся сразу, не дожидаясь утилиты: если она (или её дочерний процесс,
/// держащий pipe) не умрёт и от SIGKILL, опрос всё равно не зависнет. Ответ выдаётся ровно
/// один раз — его охраняет `resumed`.
enum LocalCommand {
    static let defaultTimeout: TimeInterval = 5
    static let killGrace: TimeInterval = 1

    static func run(_ executable: String, _ arguments: [String],
                    timeout: TimeInterval = defaultTimeout) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Result<String, Error>) -> Void = { result in
                let first = resumed.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(with: result) }
            }
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    finish(.failure(error))
                    return
                }
                let pid = process.processIdentifier
                let name = URL(fileURLWithPath: executable).lastPathComponent
                let watchdog = DispatchWorkItem {
                    guard process.isRunning else { return }
                    finish(.failure(FetchError.network("\(name) timed out")))
                    process.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + killGrace) {
                        if process.isRunning { kill(pid, SIGKILL) }
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                watchdog.cancel()
                finish(.success(String(decoding: data, as: UTF8.self)))
            }
        }
    }
}

private final class LocalAntigravityHTTP: @unchecked Sendable {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration, delegate: LocalhostTrustDelegate(), delegateQueue: nil)
    }

    func post(port: Int, path: String, csrfToken: String) async throws -> GoogleLocalResponse {
        guard let url = URL(string: "https://127.0.0.1:\(port)\(path)") else {
            throw FetchError.badResponse("invalid Antigravity local URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue(csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw FetchError.fromNetwork(error) }
        guard let http = response as? HTTPURLResponse else {
            throw FetchError.badResponse("Antigravity non-HTTP response")
        }
        return GoogleLocalResponse(statusCode: http.statusCode, data: data)
    }
}

private final class LocalhostTrustDelegate: NSObject, URLSessionTaskDelegate {
    // Редиректы запрещены: заголовок с CSRF-токеном не должен уйти никуда, кроме 127.0.0.1.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }


    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host == "127.0.0.1",
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}
