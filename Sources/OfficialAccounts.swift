import Foundation
import Darwin

struct OfficialRoutingSettings: Codable {
    var enabled = false
    var priority: [String] = []
    var excluded: [String] = []
    var reservePercent: [String: Int]? = nil
    var allowCredits: Bool? = nil
    static func read(_ root: URL) -> OfficialRoutingSettings {
        (try? Data(contentsOf: root.appendingPathComponent("switcher/official-routing.json"))).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }
    func save(_ root: URL) throws { try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent("switcher/official-routing.json")) }
    func ordered(_ accounts: [SavedAccount]) -> [SavedAccount] {
        priority.compactMap { id in accounts.first { $0.id == id } } + accounts.filter { !priority.contains($0.id) }
    }
}

struct OfficialAccountChoice {
    var id: String
    var name: String
    var identity: String
    var file: URL
}

struct AccountCooldown: Codable {
    var until: Date
    var reason: String
    var probeCanRecover: Bool? = nil
}

enum OfficialRequestCorrection: String {
    case reasoning = "reasoning.effort"
    case serviceTier = "service_tier"

    var notice: String {
        switch self {
        case .reasoning: return "官方拒绝该推理档位，正在以模型默认档位续接"
        case .serviceTier: return "官方拒绝该速度档位，正在使用标准速度续接"
        }
    }

    func apply(to body: [String: Any]) -> [String: Any]? {
        var payload = body
        switch self {
        case .reasoning:
            guard var reasoning = payload["reasoning"] as? [String: Any], reasoning.removeValue(forKey: "effort") != nil else { return nil }
            payload["reasoning"] = reasoning.isEmpty ? nil : reasoning
        case .serviceTier:
            guard payload.removeValue(forKey: rawValue) != nil else { return nil }
        }
        return payload
    }
}

enum JuAPIRequestCorrection: String {
    case effort = "reasoning_effort"
    case effortResponses = "reasoning.effort"
    case streamOptions = "stream_options"
    case includeUsage = "stream_options.include_usage"
    case outputLimit = "max_tokens"

    var field: String {
        self == .effortResponses ? "reasoning.effort" : self == .includeUsage ? "stream_options" : rawValue
    }

    func apply(to body: [String: Any], chat: Bool) -> [String: Any]? {
        var next = body
        switch self {
        case .effortResponses:
            guard !chat, var reasoning = next["reasoning"] as? [String: Any],
                  reasoning.removeValue(forKey: "effort") != nil else { return nil }
            next["reasoning"] = reasoning.isEmpty ? nil : reasoning
        case .effort, .streamOptions, .includeUsage:
            guard chat, next.removeValue(forKey: field) != nil else { return nil }
        case .outputLimit:
            guard chat, next["max_completion_tokens"] == nil,
                  let limit = next.removeValue(forKey: rawValue) else { return nil }
            next["max_completion_tokens"] = limit
        }
        return next
    }
}

enum UpstreamRequestProblem {
    case context, payload, model, tools, input, contentPolicy

    var notice: String {
        switch self {
        case .context: return "本轮上下文超过渠道允许的长度。可先压缩原对话再继续。"
        case .payload: return "本轮请求体超过渠道允许的大小。可减少附件或压缩原对话后继续。"
        case .model: return "该渠道当前拒绝此模型，请核对模型目录或渠道权限。"
        case .tools: return "该渠道拒绝工具定义或工具历史，请核对工具兼容性。"
        case .input: return "该渠道拒绝当前输入格式，请核对消息与附件。"
        case .contentPolicy: return "该渠道的内容政策拒绝了本轮请求。"
        }
    }
}

private func juapiErrorDiagnostic(object: [String: Any], response: [String: Any],
                                  error: [String: Any], headers: HTTPURLResponse,
                                  credential: String?) -> JuAPIErrorDiagnostic? {
    func safe(_ source: String?, pattern: String, maxLength: Int) -> String? {
        guard let source, !source.isEmpty, source.utf8.count <= maxLength,
              !source.contains(where: { $0.isWhitespace }),
              source.range(of: pattern, options: .regularExpression) != nil else { return nil }
        let folded = source.lowercased()
        guard !["sk-", "sk_", "api-key-", "apikey_", "bearer_", "ghp_", "eyj"].contains(where: folded.hasPrefix),
              credential.map({ $0.isEmpty || !folded.contains($0.lowercased()) }) ?? true else { return nil }
        return source
    }

    let codePattern = #"\A(?:[a-zA-Z][a-zA-Z0-9]*(?:[_-][a-zA-Z0-9]+)*|[0-9]{1,10})\z"#
    let rawCode = [error["code"], error["type"], object["code"]].compactMap { item in
        (item as? String) ?? (item as? Int).map(String.init)
    }
    let code = rawCode.lazy.compactMap { safe($0, pattern: codePattern, maxLength: 56) }.first

    // Accept API field paths and array indices. Names of user-defined schema
    // properties can contain private terms and are deliberately not recorded.
    let roots = #"messages|input|instructions|tools|tool_choice|parallel_tool_calls|reasoning|reasoning_effort|model|stream|stream_options|max_tokens|max_output_tokens|max_completion_tokens|temperature|top_p|text|response_format|metadata|modalities|audio|n|stop|service_tier|store|user|frequency_penalty|presence_penalty|logprobs|top_logprobs|seed|logit_bias"#
    let members = #"role|content|type|text|image_url|image|url|detail|file|file_id|image_id|input_audio|audio_url|format|data|id|name|description|function|parameters|tool_calls|tool_call_id|arguments|call_id|output|schema|strict|required|properties|additionalProperties|effort|summary|include_usage|include_obfuscation"#
    let index = #"(?:\[[0-9]{1,6}\]|\.[0-9]{1,6})"#
    let paramPattern = "\\A(?:\(roots))(?:\(index)|\\.(?:\(members)))*\\z"
    let param = safe(error["param"] as? String ?? error["field"] as? String,
                     pattern: paramPattern, maxLength: 128)

    let idPattern = #"\A(?:[0-9a-fA-F]{16,64}|[0-9]{10,24}[a-zA-Z0-9_-]{2,60}|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|(?:req|request|rid)[_-][a-zA-Z0-9][a-zA-Z0-9_-]{3,109})\z"#
    let headerNames = ["X-Oneapi-Request-Id", "X-JuAPI-Request-ID", "X-Request-ID", "Request-ID", "X-New-API-Request-ID"]
    var ids = headerNames.compactMap { headers.value(forHTTPHeaderField: $0) }
    for envelope in [error, response, object] {
        ids += ["request_id", "requestId", "requestID"].compactMap { envelope[$0] as? String }
    }
    // Some One API deployments put the request ID at the end of the error message.
    // Keep only the explicitly delimited identifier, never the surrounding message.
    if let message = error["message"] as? String,
       let marker = message.range(of: #"(?i)\(request[ _-]id:[ \t]*"#, options: [.regularExpression, .backwards]),
       message.last == ")" {
        ids.append(String(message[marker.upperBound..<message.index(before: message.endIndex)]))
    }
    let requestID = ids.lazy.compactMap { safe($0, pattern: idPattern, maxLength: 120) }.first
    guard code != nil || param != nil || requestID != nil else { return nil }
    return JuAPIErrorDiagnostic(code: code, param: param, requestID: requestID)
}

struct UpstreamFailure {
    var code: Int
    var reason: String
    var limited = false
    var retryAt: Date?
    var unavailable = false
    var needsNetworkCheck = false
    var audioInputUnavailable = false
    var safeToReconnect = false
    var upstreamHTTPStatus: Int?
    var transportErrorCode: Int?
    var officialCorrection: OfficialRequestCorrection?
    var upstreamRetryAfter: Date?
    var reportsUsage = false
    var requestProblem: UpstreamRequestProblem?
    var juapiCorrection: JuAPIRequestCorrection?
    var juapiDiagnostic: JuAPIErrorDiagnostic?
    static func response(code: Int, data: Data, retryAfter: String? = nil, now: Date = Date(),
                         juapiResponse: HTTPURLResponse? = nil, juapiCredential: String? = nil) -> Self {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let response = object["response"] as? [String: Any] ?? object
        let error = response["error"] as? [String: Any] ?? response
        let diagnostic = juapiResponse.flatMap { headers in
            (400...599).contains(headers.statusCode) ? juapiErrorDiagnostic(object: object, response: response,
                error: error, headers: headers, credential: juapiCredential) : nil
        }
        let kinds = [error["type"], error["code"], (response["incomplete_details"] as? [String: Any])?["reason"]].compactMap { $0 as? String }
        let message = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let eventStatus = object["status"] as? Int
        if (code == 400 || (code == 200 && (eventStatus == nil || eventStatus == 400))),
           kinds.contains("invalid_request_error"),
           message == "audio input is not available." {
            return Self(code: 400, reason: "该模型的服务端暂不接受音频输入，原始记录已保留",
                        audioInputUnavailable: true, juapiDiagnostic: diagnostic)
        }
        let param = (error["param"] as? String)?.lowercased()
        let rejection = (code == 400 || (code == 200 && (eventStatus == nil || eventStatus == 400))) &&
            kinds.contains { ["invalid_request_error", "invalid_value", "unsupported_value", "unsupported_parameter", "unknown_parameter"].contains($0) }
        let officialCorrection = rejection ? param.flatMap(OfficialRequestCorrection.init(rawValue:)) : nil
        let limited = code == 429 || code == 402 || kinds.contains { ["usage_limit_reached", "usage_limit_exceeded", "rate_limit_exceeded", "quota_exceeded", "insufficient_quota", "insufficient_balance"].contains($0) }
        var reset = (error["resets_at"] as? Double).map { Date(timeIntervalSince1970: $0) }
        if reset == nil, let seconds = error["resets_in_seconds"] as? Double { reset = now.addingTimeInterval(max(0, seconds)) }
        var advertisedRetry: Date?
        if let retryAfter {
            if let seconds = Double(retryAfter.trimmingCharacters(in: .whitespaces)), seconds.isFinite {
                advertisedRetry = now.addingTimeInterval(max(0, seconds))
            }
            else {
                let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"; advertisedRetry = formatter.date(from: retryAfter)
            }
        }
        // Persist a classification, never an upstream body containing user data.
        let handledCode = code == 200 && (eventStatus == 400 || officialCorrection != nil) ? 400 : code
        var problem: UpstreamRequestProblem?
        if handledCode == 400 || handledCode == 413 {
            if kinds.contains(where: ["context_length_exceeded", "context_window_exceeded", "max_context_length_exceeded", "prompt_too_long"].contains) {
                problem = .context
            } else if handledCode == 413 ||
                        kinds.contains(where: ["request_too_large", "payload_too_large", "request_entity_too_large"].contains) {
                problem = .payload
            } else if kinds.contains(where: ["content_filter", "content_policy_violation", "safety_violation"].contains) {
                problem = .contentPolicy
            } else if kinds.contains("model_not_found") || param == "model" {
                problem = .model
            } else if let param, param == "tools" || param.hasPrefix("tools[") || param == "tool_choice" {
                problem = .tools
            } else if let param, ["input", "messages"].contains(param) || param.hasPrefix("messages[") {
                problem = .input
            }
        }
        let rejectsField = kinds.contains(where: ["invalid_value", "unsupported_value", "unsupported_parameter", "unknown_parameter"].contains) ||
            (kinds.contains("invalid_request_error") && message.map {
                $0.contains("not supported") || $0.contains("unsupported") ||
                $0.contains("unknown parameter") || $0.contains("unrecognized")
            } == true)
        let juapiCorrection = code == 400 && problem == nil && rejectsField ? param.flatMap(JuAPIRequestCorrection.init(rawValue:)) : nil
        let reason: String
        if limited { reason = "账号达到额度或速率限制" }
        else if let officialCorrection {
            reason = officialCorrection == .reasoning ? "官方拒绝所选推理档位" : "官方拒绝所选速度档位"
        } else if handledCode == 400 {
            if kinds.contains("context_length_exceeded") { reason = "官方拒绝请求：上下文超过模型上限（HTTP 400）" }
            else if kinds.contains("invalid_encrypted_content") { reason = "官方拒绝请求：无法读取当前对话的加密上下文（HTTP 400）" }
            else if kinds.contains("model_not_found") { reason = "官方拒绝请求：账号当前无法使用该模型（HTTP 400）" }
            else { reason = "官方服务拒绝了本轮请求（HTTP 400）" }
        } else { reason = "HTTP \(code)" }
        return Self(code: handledCode, reason: reason, limited: limited,
                    retryAt: limited ? (reset ?? advertisedRetry ?? now.addingTimeInterval(60)) : nil,
                    unavailable: code >= 500 || code == 408, needsNetworkCheck: [502, 503, 504, 408].contains(code),
                    upstreamHTTPStatus: code, officialCorrection: officialCorrection, upstreamRetryAfter: advertisedRetry,
                    reportsUsage: response["usage"] is [String: Any] || object["usage"] is [String: Any],
                    requestProblem: problem, juapiCorrection: juapiCorrection, juapiDiagnostic: diagnostic)
    }
}

final class OfficialAccountPool: @unchecked Sendable {
    let root: URL
    let authFile: URL?
    let lock = NSLock()
    var cooldowns: [String: AccountCooldown]
    init(root: URL, authFile: URL?) {
        self.root = root; self.authFile = authFile
        cooldowns = (try? Data(contentsOf: root.appendingPathComponent("official-account-status.json"))).flatMap { try? JSONDecoder().decode([String: AccountCooldown].self, from: $0) } ?? [:]
    }
    func choices(target: String = "auto", now: Date = Date(), respectCooldown: Bool = false, payWithCredits: Bool = false) throws -> [OfficialAccountChoice] {
        let accounts = (try? Data(contentsOf: root.appendingPathComponent("switcher/accounts.json"))).flatMap { try? JSONDecoder().decode([SavedAccount].self, from: $0) } ?? []
        let settings = OfficialRoutingSettings.read(root)
        let currentIdentity = authFile.flatMap { try? Data(contentsOf: $0) }.flatMap { try? accountInfo($0).identity }
        func choice(_ account: SavedAccount) -> OfficialAccountChoice {
            OfficialAccountChoice(id: account.id, name: account.name, identity: account.identity,
                file: account.identity == currentIdentity ? authFile! : root.appendingPathComponent("switcher/accounts/\(account.id).json"))
        }
        lock.lock(); let blocked = cooldowns; lock.unlock()
        func available(_ account: SavedAccount) -> Bool {
            if let status = blocked[account.id], status.until > now { return false }
            let reserve = min(99, max(0, settings.reservePercent?[account.id] ?? 0))
            guard let data = try? Data(contentsOf: root.appendingPathComponent("quota-\(account.identity).json")),
                  let quota = try? JSONDecoder().decode(OfficialQuotaSnapshot.self, from: data) else {
                return !payWithCredits && reserve == 0
            }
            let activeWindows = quota.limits.windows.filter { window in
                if let reset = window.resetsAt { return reset > now.timeIntervalSince1970 }
                return now.timeIntervalSince(quota.at) < 90
            }
            let exhausted = activeWindows.contains { $0.remaining <= 0 }
            if payWithCredits {
                guard settings.allowCredits == true, exhausted, let credits = quota.limits.credits else { return false }
                return credits.hasCredits && (credits.unlimited || (credits.balance.flatMap(Double.init) ?? 0) > 0)
            }
            if exhausted { return false }
            if reserve == 0 { return true }
            return !activeWindows.isEmpty && activeWindows.allSatisfy { $0.remaining > Double(reserve) }
        }
        if target != "auto" && target != "current" {
            guard let account = accounts.first(where: { $0.id == target }) else { throw AppFailure(message: "所选官方账号已移除，请重新选择模型中的账号。") }
            return respectCooldown && !available(account) ? [] : [choice(account)]
        }
        if target == "current" || !settings.enabled || accounts.isEmpty {
            guard let authFile else { throw AppFailure(message: "没有当前官方登录。") }
            let account = accounts.first { $0.identity == currentIdentity }
            if (respectCooldown || target == "auto"), let account, !available(account) { return [] }
            return [OfficialAccountChoice(id: account?.id ?? "current", name: account?.name ?? "当前登录账号", identity: currentIdentity ?? "", file: authFile)]
        }
        return settings.ordered(accounts).filter { !settings.excluded.contains($0.id) && available($0) }.map(choice)
    }
    func limited(_ id: String, failure: UpstreamFailure) {
        lock.lock(); defer { lock.unlock() }
        cooldowns[id] = AccountCooldown(until: failure.retryAt ?? Date().addingTimeInterval(60), reason: failure.reason)
        try? privateWrite(JSONEncoder().encode(cooldowns), to: root.appendingPathComponent("official-account-status.json"))
    }
    func recovered(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        if cooldowns.removeValue(forKey: id) != nil { try? privateWrite(JSONEncoder().encode(cooldowns), to: root.appendingPathComponent("official-account-status.json")) }
    }
}

actor SavedOfficialAccountReader {
    static let shared = SavedOfficialAccountReader()
    func quota(_ account: OfficialAccountChoice, root: URL, sharedHome: URL) async throws -> OfficialQuotaSnapshot {
        let desktop = sharedHome.appendingPathComponent("auth.json")
        let credentials: OfficialCredentials
        if account.file == desktop {
            credentials = try checkedCredentials(account)
            if (jwtClaims(credentials.access)["exp"] as? Double ?? .greatestFiniteMagnitude) <= Date().timeIntervalSince1970 {
                throw OfficialLoginRequired()
            }
        } else {
            credentials = try await renewedCredentials(account, root: root, sharedHome: sharedHome, allowDesktopWrite: false)
        }
        let home = root.appendingPathComponent("switcher/quota-runtimes/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = fixtureEndpoint(from: sharedHome)
        if !fixture.isEmpty { try privateWrite(Data(fixture.utf8), to: home.appendingPathComponent("config.toml")) }
        let limits = try await OfficialQuotaReader().read(home: home, credentials: credentials)
        let value = OfficialQuotaSnapshot(identity: account.identity, limits: limits)
        try privateWrite(JSONEncoder().encode(value), to: root.appendingPathComponent("quota-\(account.identity).json"))
        return value
    }
    private func fixtureEndpoint(from sharedHome: URL) -> String {
        guard ProcessInfo.processInfo.environment["CODEX_API_TEST_HOME"] != nil,
              let fixture = try? String(contentsOf: sharedHome.appendingPathComponent("config.toml"), encoding: .utf8),
              let line = fixture.split(separator: "\n").first(where: { $0.hasPrefix("chatgpt_base_url = ") }),
              let endpoint = line.split(separator: "\"").dropFirst().first,
              ["127.0.0.1", "localhost"].contains(URL(string: String(endpoint))?.host ?? "") else { return "" }
        return line + "\n"
    }

    func refreshModels(_ account: OfficialAccountChoice, root: URL, sharedHome: URL) async throws {
        let auth = try Data(contentsOf: account.file)
        guard try accountInfo(auth).identity == account.identity else {
            throw AppFailure(message: "账号身份已改变，请重新读取账号列表。")
        }
        let credentials = try OfficialCredentials.read(auth)
        let app = try sourceApp()
        let cli = app.appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
        let versionText = try run(cli.path, ["--version"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let version = versionText.split(separator: " ").last?.split(separator: "-").first else {
            throw AppFailure(message: "无法核对官方运行时版本")
        }
        var components = URLComponents(string: "https://chatgpt.com/backend-api/codex/models")!
        if ProcessInfo.processInfo.environment["CODEX_API_TEST_HOME"] != nil,
           let text = try? String(contentsOf: sharedHome.appendingPathComponent("config.toml"), encoding: .utf8),
           let line = text.split(separator: "\n").first(where: { $0.hasPrefix("chatgpt_base_url = ") }),
           let endpoint = line.split(separator: "\"").dropFirst().first,
           let fixture = URLComponents(string: String(endpoint)), ["127.0.0.1","localhost"].contains(fixture.host ?? "") {
            components = fixture
            components.path += "/models"
        }
        components.queryItems = [URLQueryItem(name: "client_version", value: String(version))]
        let object = try ServiceHTTP.checked(await ServiceHTTP.request(components.url!, token: credentials.access,
            headers: ["ChatGPT-Account-Id": credentials.account, "User-Agent": "codex-cli/" + String(version)],
            maximumBytes: 8 * 1024 * 1024, useSystemProxy: true))
        guard let metadata = object["models"] as? [[String: Any]], !metadata.isEmpty,
              metadata.allSatisfy({ ($0["slug"] as? String)?.isEmpty == false }) else {
            throw AppFailure(message: "官方模型目录暂不可读，上次目录已保留。")
        }
        let slugs = metadata.compactMap { $0["slug"] as? String }
        guard Set(slugs).count == slugs.count, !slugs.contains(where: { $0.contains(where: \.isWhitespace) }) else {
            throw AppFailure(message: "官方模型目录格式无效，上次目录已保留。")
        }
        let cacheHome = root.appendingPathComponent("official-catalogs/" + account.id)
        try FileManager.default.createDirectory(at: cacheHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !metadata.isEmpty {
            let snapshot: [String: Any] = ["models": metadata, "account_identity": account.identity,
                                           "fetched_at": ISO8601DateFormatter().string(from: Date())]
            try privateWrite(JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]),
                             to: cacheHome.appendingPathComponent("models_cache.json"))
        }
        let ids = root.appendingPathComponent("official-models")
        try FileManager.default.createDirectory(at: ids, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try privateWrite(JSONEncoder().encode(slugs), to: ids.appendingPathComponent(account.id + ".json"))
    }

    func consumeResetCredit(_ account: OfficialAccountChoice, root: URL, sharedHome: URL,
                            attempt: OfficialResetAttempt) async throws -> OfficialResetOutcome {
        let auth = try Data(contentsOf: account.file)
        guard try accountInfo(auth).identity == account.identity else { throw AppFailure(message: "账号身份已改变，请重新读取账号列表。") }
        let home = root.appendingPathComponent("switcher/quota-runtimes/" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        try privateWrite(auth, to: home.appendingPathComponent("auth.json"))
        try privateWrite(Data(("cli_auth_credentials_store = \"file\"\n" + fixtureEndpoint(from: sharedHome)).utf8),
                         to: home.appendingPathComponent("config.toml"))
        return try await OfficialQuotaReader().consumeResetCredit(home: home, attempt: attempt)
    }

    func profileUsage(_ account: OfficialAccountChoice, root: URL, sharedHome: URL) async throws -> OfficialProfileUsage? {
        let auth = try Data(contentsOf: account.file)
        guard try accountInfo(auth).identity == account.identity else {
            throw AppFailure(message: "账号身份已改变，请重新读取账号列表。")
        }
        let credentials = try OfficialCredentials.read(auth)
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("TeamProfile-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = fixtureEndpoint(from: sharedHome)
        if !fixture.isEmpty { try privateWrite(Data(fixture.utf8), to: home.appendingPathComponent("config.toml")) }
        let value = try await OfficialQuotaReader().readProfile(home: home, credentials: credentials)
        if let value { try privateWrite(JSONEncoder().encode(value), to: OfficialProfileUsage.file(root, identity: account.identity)) }
        return value
    }

    private func checkedCredentials(_ account: OfficialAccountChoice, data: Data? = nil) throws -> OfficialCredentials {
        let auth = try data ?? Data(contentsOf: account.file)
        guard try accountInfo(auth).identity == account.identity else {
            throw AppFailure(message: "账号身份已改变，请重新读取账号列表。")
        }
        return try OfficialCredentials.read(auth)
    }

    func renewedCredentials(_ account: OfficialAccountChoice, root: URL, sharedHome: URL,
                            allowDesktopWrite: Bool = true) async throws -> OfficialCredentials {
        func needsRenewal(_ value: OfficialCredentials) -> Bool {
            (jwtClaims(value.access)["exp"] as? Double ?? .greatestFiniteMagnitude) <= Date().timeIntervalSince1970 + 60
        }
        let existing = try checkedCredentials(account)
        guard needsRenewal(existing) else { return existing }
        let base = root.appendingPathComponent("switcher/account-runtimes")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = base.appendingPathComponent(account.identity + ".lock")
        let lease = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lease >= 0 else { throw AppFailure(message: "无法协调官方账号续期") }
        defer { close(lease) }
        let deadline = Date().addingTimeInterval(28)
        while flock(lease, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, Date() < deadline else { throw AppFailure(message: "该账号正在续期，请稍后刷新") }
            try await Task.sleep(for: .milliseconds(120))
        }

        let auth = try Data(contentsOf: account.file)
        let latest = try checkedCredentials(account, data: auth)
        guard needsRenewal(latest) else { return latest }
        let desktop = sharedHome.appendingPathComponent("auth.json")
        let saved = root.appendingPathComponent("switcher/accounts/\(account.id).json")
        func isDesktopLogin() -> Bool {
            (try? accountInfo(Data(contentsOf: desktop)).identity) == account.identity
        }
        guard account.file == desktop ? allowDesktopWrite : !isDesktopLogin() else {
            throw AppFailure(message: "该账号已打开在 Codex 中，请在官方窗口续期后刷新")
        }
        let denied = base.appendingPathComponent(account.identity + ".needs-login")
        let revision = (try FileManager.default.attributesOfItem(atPath: account.file.path)[.modificationDate]) as? Date
        if let revision, let data = try? Data(contentsOf: denied),
           (try? JSONDecoder().decode(Date.self, from: data)) == revision { throw OfficialLoginRequired() }

        let home = base.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        let isolated = home.appendingPathComponent("auth.json")
        try privateWrite(auth, to: isolated)
        try privateWrite(Data(("cli_auth_credentials_store = \"file\"\n" + fixtureEndpoint(from: sharedHome)).utf8),
                         to: home.appendingPathComponent("config.toml"))
        var renewalError: Error?
        do {
            try await OfficialQuotaReader().renew(home: home)
        } catch { renewalError = error }

        let current = try Data(contentsOf: account.file)
        if current != auth {
            let replacement = try checkedCredentials(account, data: current)
            guard !needsRenewal(replacement) else { throw AppFailure(message: "登录状态已改变，请重新刷新") }
            return replacement
        }
        let refreshed = try Data(contentsOf: isolated)
        if refreshed == auth {
            if renewalError is OfficialLoginRequired, let revision {
                try? privateWrite(JSONEncoder().encode(revision), to: denied)
            }
            throw renewalError ?? AppFailure(message: "官方未返回新的登录，请稍后刷新")
        }
        let renewed = try checkedCredentials(account, data: refreshed)
        guard !needsRenewal(renewed) else { throw renewalError ?? AppFailure(message: "官方未返回有效的新登录") }
        guard account.file == desktop || !isDesktopLogin() else {
            throw AppFailure(message: "该账号已打开在 Codex 中，请在官方窗口续期后刷新")
        }
        try privateWrite(refreshed, to: account.file)
        if account.file == desktop, account.id != "current", (try? Data(contentsOf: saved)) == auth {
            try privateWrite(refreshed, to: saved)
        }
        try? FileManager.default.removeItem(at: denied)
        return renewed
    }
}
