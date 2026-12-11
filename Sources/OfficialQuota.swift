import Foundation

struct QuotaWindow: Codable {
    var usedPercent: Double
    var windowDurationMins: Int?
    var resetsAt: Double?
    var remaining: Double { min(100, max(0, 100 - usedPercent)) }
    func recovery(now: Date) -> (seconds: Int, progress: Double)? {
        guard let resetsAt, let minutes = windowDurationMins, minutes > 0, resetsAt.isFinite else { return nil }
        let left = max(0, resetsAt - now.timeIntervalSince1970)
        return (Int(ceil(left)), min(1, max(0, 1 - left / Double(minutes * 60))))
    }
}
struct OfficialLimits: Codable {
    struct Credits: Codable { var hasCredits: Bool; var unlimited: Bool; var balance: String? }
    var primary: QuotaWindow?
    var secondary: QuotaWindow?
    var credits: Credits?
    var planType: String?
    var resetCredits: OfficialResetCredits? = nil
    var windows: [QuotaWindow] { [primary, secondary].compactMap { $0 } }
}

struct OfficialResetCredits: Codable {
    struct Credit: Codable, Identifiable {
        var id: String
        var resetType: String
        var status: String
        var expiresAt: Double?
        var title: String?
    }
    var availableCount: Int
    var credits: [Credit]?

    var nextCredit: Credit? {
        credits?.filter { $0.status == "available" && $0.resetType == "codexRateLimits" && ($0.expiresAt ?? .greatestFiniteMagnitude) > Date().timeIntervalSince1970 }
            .min { ($0.expiresAt ?? .greatestFiniteMagnitude) < ($1.expiresAt ?? .greatestFiniteMagnitude) }
    }
}

struct OfficialResetAttempt: Codable {
    var idempotencyKey = UUID().uuidString
    var creditId: String?
}

enum OfficialResetOutcome: String, Decodable {
    case reset, nothingToReset, noCredit, alreadyRedeemed

    var message: String {
        switch self {
        case .reset: return "已使用 1 张重置卡"
        case .nothingToReset: return "当前没有可重置的额度窗口"
        case .noCredit: return "官方返回没有可用重置卡"
        case .alreadyRedeemed: return "上一次重置已成功"
        }
    }
}
struct OfficialQuotaSnapshot: Codable {
    var identity: String
    var at = Date()
    var limits: OfficialLimits
}

struct OfficialProfileUsage: Codable {
    let lifetimeTokens: Int64
    var at = Date()

    static func file(_ root: URL, identity: String) -> URL {
        root.appendingPathComponent("profile-tokens-\(identity).json")
    }
}

struct OfficialLoginRequired: LocalizedError {
    static let message = "请在「账号管理」重新授权该账号"
    var errorDescription: String? { Self.message }

    static func reported(in diagnostics: URL) -> Bool {
        guard let text = try? String(contentsOf: diagnostics, encoding: .utf8).lowercased() else { return false }
        return ["refresh_token_reused", "refresh_token_invalidated", "refresh_token_expired", "invalid_grant",
                "refresh token was already used", "refresh token has already been used", "refresh token has expired",
                "refresh token was revoked", "refresh token was invalidated"].contains(where: text.contains)
    }
}

// Reading quota never redeems a card. Redemption has its own explicitly invoked RPC.
final class OfficialQuotaReader: @unchecked Sendable {
    let process = Process(), input = Pipe(), output = Pipe()
    let lock = NSLock()
    var buffer = Data()
    var done = false
    private enum Reading {
        case quota(OfficialLimits)
        case login
        case profile(OfficialProfileUsage?)
        case reset(OfficialResetOutcome)
    }
    private var completion: CheckedContinuation<Reading, Error>?

    func read(home: URL, credentials: OfficialCredentials) async throws -> OfficialLimits {
        guard case .quota(let limits) = try await query(home: home, credentials: credentials) else {
            throw AppFailure(message: "官方额度接口返回无效结果")
        }
        return limits
    }

    func readProfile(home: URL, credentials: OfficialCredentials) async throws -> OfficialProfileUsage? {
        guard case .profile(let value) = try await query(home: home, credentials: credentials, profile: true) else { return nil }
        return value
    }

    func renew(home: URL) async throws {
        let log = home.appendingPathComponent("renewal.log")
        try privateWrite(Data(), to: log)
        let diagnostics = try FileHandle(forWritingTo: log)
        defer { try? diagnostics.close(); try? FileManager.default.removeItem(at: log) }
        let authFile = home.appendingPathComponent("auth.json")
        let before = try OfficialCredentials.read(authFile).access
        let result: Result<Reading, Error>
        do {
            result = .success(try await query(home: home, renewalLog: diagnostics, shouldRenew: {
                guard !OfficialLoginRequired.reported(in: log) else { return false }
                // 官方运行时可在初始化时续期。只在访问令牌未更新时补发续期请求。
                return (try? OfficialCredentials.read(authFile).access) == before
            }))
        }
        catch { result = .failure(error) }
        // 部分官方版本在续期失败时仍返回当前账号，拒绝原因只出现在诊断中。
        if OfficialLoginRequired.reported(in: log) { throw OfficialLoginRequired() }
        _ = try result.get()
    }

    func consumeResetCredit(home: URL, attempt: OfficialResetAttempt) async throws -> OfficialResetOutcome {
        guard case .reset(let outcome) = try await query(home: home, reset: attempt) else {
            throw AppFailure(message: "官方重置接口返回无效结果")
        }
        return outcome
    }

    private func query(home: URL, credentials: OfficialCredentials? = nil, profile: Bool = false,
                       reset: OfficialResetAttempt? = nil, renewalLog: FileHandle? = nil,
                       shouldRenew: (() -> Bool)? = nil) async throws -> Reading {
        let app = try sourceApp(), cli = app.appendingPathComponent("Contents/Resources/codex-cli")
        process.executableURL = cli.appendingPathComponent("CodexCLI.app/Contents/MacOS/codex")
        process.arguments = ["app-server", "--listen", "stdio://", "-c", "skills.bundled.enabled=false", "-c", "analytics.enabled=false", "-c", "feedback.enabled=false",
                             "-c", "features.plugins=false", "-c", "features.plugin_discovery_prefetch=false"]
        process.currentDirectoryURL = home
        if credentials != nil {
            process.arguments?.append(contentsOf: ["-c", #"cli_auth_credentials_store="ephemeral""#])
        }
        var env = ProcessInfo.processInfo.environment
        let testRefresh = env["CODEX_API_TEST_HOME"] == nil ? nil : env["TEAM_TEST_REFRESH_ORIGIN"]
        for name in Array(env.keys) where name.hasPrefix("CODEX_") || name.hasPrefix("OPENAI_") || name.hasPrefix("NODE_REPL_") { env.removeValue(forKey: name) }
        env["CODEX_HOME"] = home.path
        if credentials != nil { env["HOME"] = home.path }
        if renewalLog != nil, let value = testRefresh, let url = URLComponents(string: value),
           url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
           url.user == nil, url.password == nil, url.query == nil, url.fragment == nil {
            env["CODEX_REFRESH_TOKEN_URL_OVERRIDE"] = value
        }
        env["PATH"] = cli.appendingPathComponent("bin").path + ":" + cli.appendingPathComponent("codex-path").path + ":" + (env["PATH"] ?? "")
        process.environment = env; process.standardInput = input; process.standardOutput = output
        process.standardError = renewalLog ?? FileHandle.nullDevice
        return try await withCheckedThrowingContinuation { continuation in
            completion = continuation
            output.fileHandleForReading.readabilityHandler = { [self] handle in
                let chunk = handle.availableData
                if chunk.isEmpty { finish(.failure(AppFailure(message: "官方额度读取进程已结束"))); return }
                lock.lock(); buffer.append(chunk); var lines: [Data] = []
                while let end = buffer.firstIndex(of: 10) { lines.append(Data(buffer[..<end])); buffer.removeSubrange(...end) }
                lock.unlock()
                for line in lines {
                    guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let id = object["id"] as? Int else { continue }
                    if object["method"] as? String == "account/chatgptAuthTokens/refresh" {
                        send(["id": id, "error": ["code": -32000, "message": "Refresh in the official app"]])
                        finish(.failure(OfficialLoginRequired()))
                        return
                    }
                    guard object["method"] == nil else { continue }
                    if object["error"] != nil {
                        let message = renewalLog != nil ? "官方登录续期暂未完成" : reset == nil ? "官方额度暂不可用" : "重置结果尚未确认，可右键重试同一操作"
                        finish(.failure(AppFailure(message: message)))
                        return
                    }
                    if let credentials {
                        if id == 1 {
                            send(["method": "initialized"])
                            send(["id": 5, "method": "account/login/start", "params": [
                                "type": "chatgptAuthTokens", "accessToken": credentials.access, "chatgptAccountId": credentials.account
                            ]])
                        } else if id == 5 {
                            send(["id": profile ? 6 : 2, "method": profile ? "account/usage/read" : "account/rateLimits/read", "params": [:]])
                        } else if id == 6 {
                            let summary = (object["result"] as? [String: Any])?["summary"] as? [String: Any]
                            let tokens = summary?["lifetimeTokens"] as? Int64
                            finish(.success(.profile(tokens.map { OfficialProfileUsage(lifetimeTokens: $0) })))
                            return
                        }
                    }
                    if id == 1, credentials == nil {
                        send(["method": "initialized"])
                        if let reset {
                            var params: [String: Any] = ["idempotencyKey": reset.idempotencyKey]
                            params["creditId"] = reset.creditId
                            send(["id": 7, "method": "account/rateLimitResetCredit/consume", "params": params])
                        } else if let shouldRenew {
                            if shouldRenew() {
                                send(["id": 3, "method": "account/read", "params": ["refreshToken": true]])
                            } else {
                                finish(.success(.login)); return
                            }
                        }
                    }
                    if id == 3 { finish(.success(.login)); return }
                    if id == 7, let result = object["result"] as? [String: Any],
                       let name = result["outcome"] as? String, let outcome = OfficialResetOutcome(rawValue: name) {
                        finish(.success(.reset(outcome))); return
                    }
                    if id == 2, let result = object["result"] as? [String: Any], let limits = result["rateLimits"],
                       let data = try? JSONSerialization.data(withJSONObject: limits), var value = try? JSONDecoder().decode(OfficialLimits.self, from: data) {
                        if let owner = result["accountId"] as? String, owner != credentials?.account {
                            finish(.failure(AppFailure(message: "官方额度回执不属于所选账号"))); return
                        }
                        if let summary = result["rateLimitResetCredits"] as? [String: Any],
                           let bytes = try? JSONSerialization.data(withJSONObject: summary) {
                            value.resetCredits = try? JSONDecoder().decode(OfficialResetCredits.self, from: bytes)
                        }
                        finish(.success(.quota(value))); return
                    }
                }
            }
            do {
                try process.run()
                send(["id": 1, "method": "initialize", "params": ["clientInfo": ["name": "codex_work_desktop", "version": "0.6.4"], "capabilities": ["experimentalApi": true]]])
                DispatchQueue.global().asyncAfter(deadline: .now() + 25) { [self] in
                    let message = renewalLog != nil ? "官方登录续期超时" : reset == nil ? "官方额度查询超时" : "重置结果尚未确认，可右键重试同一操作"
                    finish(.failure(AppFailure(message: message)))
                }
            } catch { finish(.failure(AppFailure(message: "无法启动官方额度查询"))) }
        }
    }
    func send(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        var line = data; line.append(10)
        do { try input.fileHandleForWriting.write(contentsOf: line) }
        catch { finish(.failure(AppFailure(message: "官方额度连接已断开"))) }
    }
    private func finish(_ result: Result<Reading, Error>) {
        lock.lock(); guard !done else { lock.unlock(); return }; done = true
        let continuation = completion; completion = nil; lock.unlock()
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        continuation?.resume(with: result)
    }
}

