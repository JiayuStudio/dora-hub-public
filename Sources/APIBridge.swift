import Foundation
import AppKit
import Network
import CryptoKit

actor ModelConcurrencyGate {
    static let shared = ModelConcurrencyGate()
    private var busy = Set<String>()
    private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    func acquire(_ key: String) async {
        if busy.insert(key).inserted { return }
        await withCheckedContinuation { waiters[key, default: []].append($0) }
    }

    func release(_ key: String) {
        if var pending = waiters[key], !pending.isEmpty {
            let next = pending.removeFirst()
            waiters[key] = pending
            next.resume()
        } else {
            busy.remove(key)
        }
    }
}

final class ModelConcurrencyLease: @unchecked Sendable {
    private let key: String
    private let lock = NSLock()
    private var released = false
    private var transferred = false
    init(_ key: String) { self.key = key }
    func transfer() { lock.lock(); transferred = true; lock.unlock() }
    func release() {
        lock.lock()
        if released { lock.unlock(); return }
        released = true
        lock.unlock()
        Task { await ModelConcurrencyGate.shared.release(key) }
    }
    func endScope() {
        lock.lock()
        if transferred { lock.unlock(); return }
        lock.unlock()
        release()
    }
    deinit { if !transferred { release() } }
}

// Loopback transport adapter. Large request bodies use unlinked temporary storage;
// prompts and responses never enter configuration, journals or usage ledgers.
final class RejectRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

private struct OfficialContextError: Error { let message: String }

final class Bridge {
    private static let teamVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? PublicEdition.version
    let paths: AppPaths, token: String
    let listener: NWListener
    let sideOnly: Bool
    var conversationRoot: URL { sideOnly ? paths.root : libraryRoot }
    let gatewayMode: Bool
    var offlineOnly: Bool { paths.root.lastPathComponent.hasPrefix("signal-offline-") }
    let queue = DispatchQueue(label: "codex-api-bridge")
    var monitor: DispatchSourceTimer?
    let authFile: URL?
    let journal: RouteJournal
    let automatic: AutomaticRouting
    let libraryRoot: URL
    let initialAccessToken: String?
    let officialAccounts: OfficialAccountPool
    let audioCompatibility: OfficialAudioCompatibility
    let turnRoutes = TurnRoutes()
    let signalTurns = SignalReviewTurns()
    let memoryRecall = SignalMemoryRecall()
    let countedSubmissions = TeamCountedSubmissions()
    let stepContinuations = StepContinuationTurns()
    let rotationRecovery = RotationRecovery()
    init(paths: AppPaths, authFile: URL? = nil, gatewayMode: Bool = false, sideLibrary: URL? = nil) throws {
        sideOnly = sideLibrary != nil
        self.paths = paths
        self.gatewayMode = gatewayMode
        libraryRoot = sideLibrary ?? bridgeLibraryRoot(paths)
        automatic = AutomaticRouting(root: libraryRoot)
        journal = RouteJournal(root: sideOnly ? paths.root : bridgeLibraryRoot(paths), profile: paths.root.lastPathComponent,
                               teamVersion: Self.teamVersion, teamBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        self.authFile = authFile
        officialAccounts = OfficialAccountPool(root: bridgeLibraryRoot(paths), authFile: authFile)
        audioCompatibility = OfficialAudioCompatibility(root: libraryRoot)
        initialAccessToken = paths.root.lastPathComponent.hasPrefix("signal-offline-") ? nil : Self.accessToken(authFile)
        token = try gatewayMode ? TeamGatewaySettings.credential(libraryRoot) : String(contentsOf: paths.bridgeToken, encoding: .utf8)
        let parameters = NWParameters.tcp
        let environment = ProcessInfo.processInfo.environment
        let fixedPort = (!gatewayMode || environment["CODEX_API_TEST_HOME"] != nil ? environment["CODEX_API_BIND_PORT"] : nil)
            .flatMap(UInt16.init).flatMap(NWEndpoint.Port.init(rawValue:))
        let publicPort = NWEndpoint.Port(rawValue: TeamGatewaySettings.port)!
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: fixedPort ?? (gatewayMode ? publicPort : .any))
        listener = try NWListener(using: parameters)
    }
    static func accessToken(_ file: URL?) -> String? {
        guard let file, let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (object["tokens"] as? [String: Any])?["access_token"] as? String
    }
    func authenticated(_ value: String?) -> Bool {
        guard let value else { return false }
        if sideOnly { return value == "Bearer " + token }
        return [Optional(token), initialAccessToken, offlineOnly ? nil : Self.accessToken(authFile)].compactMap { $0 }.contains { value == "Bearer " + $0 }
    }
    func start() {
        listener.stateUpdateHandler = { [self] state in
            if case .ready = state, let port = listener.port {
                journal.bind(port: Int(port.rawValue), statusRoot: offlineOnly ? paths.root : nil)
                print("{\"port\":\(port.rawValue)}"); fflush(stdout)
            }
            if case .failed = state { exit(1) }
        }
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue); receive(connection, buffer: Data())
        }
        listener.start(queue: queue)
        if gatewayMode { watchGatewaySetting(); return }
        if sideOnly {
            // Side 桌面关闭后回收其专用端口，正在执行的回合有机会先结束。
            let started = Date()
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 90, repeating: 15)
            timer.setEventHandler { [self] in
                guard !journal.hasActiveRequests, Date().timeIntervalSince(started) >= 90 else { return }
                let lock = paths.root.deletingLastPathComponent().appendingPathComponent("Desktop/SingletonLock")
                let target = try? FileManager.default.destinationOfSymbolicLink(atPath: lock.path)
                if let suffix = target?.split(separator: "-").last, let pid = Int32(suffix), pid > 1,
                   let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == "com.openai.codex",
                   !app.isTerminated { return }
                exit(0)
            }
            timer.resume(); monitor = timer; return
        }
        if offlineOnly { return }
        rotationRecovery.start(on: queue)
        let start = Date()
        var unownedSince: Date?
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let tick = rotationInterval("CODEX_API_TEST_ROTATION_TICK", 5)
        timer.schedule(deadline: .now() + tick, repeating: tick)
        timer.setEventHandler { [self] in
            journal.update { _ in }; pollRotation()
            let now = Date()
            guard now.timeIntervalSince(start) > rotationInterval("CODEX_API_TEST_WORKER_GRACE", 90),
                  let port = listener.port.map({ Int($0.rawValue) }) else { return }
            let nativeConfig = authFile.flatMap { try? String(contentsOf: $0.deletingLastPathComponent().appendingPathComponent("config.toml"), encoding: .utf8) }
            let direct = nativeConfig.flatMap(localGateway).flatMap { URL(string: $0)?.port } == port
            let managed = managedRoutePort(libraryRoot) == port && runtimeIsRunning(paths) != nil
            let busy = journal.snapshot.events.contains { $0.phase == "connecting" || $0.phase == "streaming" }
            if direct || managed || busy { unownedSince = nil }
            else if let unownedSince, now.timeIntervalSince(unownedSince) >= rotationInterval("CODEX_API_TEST_WORKER_IDLE", 15) { exit(0) }
            else if unownedSince == nil { unownedSince = now }
        }
        timer.resume(); monitor = timer
    }
    func receive(_ connection: NWConnection, buffer: Data) {
        HTTPRequestReceiver(connection: connection, authenticate: { [self] headers in
            if let bearer = headers["authorization"] { return authenticated(bearer) }
            return gatewayMode && headers["x-api-key"] == token
        }, ready: { [self] method, path, headers, content in
            if sideOnly {
                if method == "GET", path == "/v1/health" {
                    reply(connection, code: 200, content: Data(#"{"service":"dora-codex-side"}"#.utf8)); return
                }
                if method == "GET", path == "/v1/models", let data = try? Data(contentsOf: paths.catalog) {
                    reply(connection, code: 200, content: data); return
                }
                if method == "GET", path == "/v1/responses" { reply(connection, code: 426, content: Data()); return }
                guard method == "POST", ["/v1/responses", "/v1/responses/compact"].contains(path) else {
                    reply(connection, code: 404, content: Data()); return
                }
                Task { await handle(connection, data: content, suffix: String(path.dropFirst(3)), headers: headers) }
                return
            }
            if gatewayMode { gatewayRequest(connection, method: method, path: path, headers: headers, content: content); return }
            if method == "GET" && path == "/v1/health" {
                let state = journal.snapshot
                reply(connection, code: 200, content: try! JSONSerialization.data(withJSONObject: ["gatewayID": state.gatewayID, "pid": ProcessInfo.processInfo.processIdentifier, "version": state.version, "implementation": "team-" + Self.teamVersion]))
                return
            }
            if method == "GET" && path == "/v1/models" {
                guard let data = try? Data(contentsOf: paths.catalog) else {
                    reply(connection, code: 503, content: Data("{}".utf8)); return
                }
                let fields = paths.root.lastPathComponent == officialMultiProfile ? ["ETag": TeamLiveModelCatalog.tag(data)] : [:]
                reply(connection, code: 200, content: data, headers: fields); return
            }
            if path == "/v1/activity-output" && method == "GET" {
                reply(connection, code: 200, content: (try? JSONEncoder().encode(journal.observeOutput())) ?? Data("[]".utf8))
                return
            }
            if path == "/v1/activity-output" && method == "DELETE" {
                journal.stopObservingOutput()
                reply(connection, code: 200, content: Data("{}".utf8))
                return
            }
            if method == "POST" && path == "/v1/account/reset-notice" {
                guard let object = try? JSONSerialization.jsonObject(with: content) as? [String: Any],
                      let account = object["accountID"] as? String, teamAccounts(libraryRoot).contains(where: { $0.id == account }) else {
                    fail(connection, message: "重置通知中的账号无效"); return
                }
                officialAccounts.recovered(account)
                for model in officialCatalog(authFile?.deletingLastPathComponent() ?? libraryRoot) {
                    guard let slug = model["slug"] as? String else { continue }
                    let route = "official/" + account + "/" + slug
                    for prefix in ["", "credit:"] {
                        for suffix in ["", "#compactV1", "#compactV2"] { automatic.recovered(prefix + route + suffix) }
                    }
                    rotationRecovery.recovered(route)
                }
                reply(connection, code: 200, content: Data("{}".utf8)); return
            }
            if path.hasPrefix("/v1/services/") {
                reply(connection, code: 404, content: Data()); return
            }
            // Codex negotiates HTTP/SSE after an unsupported WebSocket upgrade.
            if method == "GET" && path == "/v1/responses" { reply(connection, code: 426, content: Data()); return }
            if method == "POST", ["/v1/images/generations", "/v1/images/edits", "/v1/alpha/search"].contains(path) {
                Task { await officialTool(connection, data: content, suffix: String(path.dropFirst(3)), headers: headers) }
                return
            }
            guard method == "POST", ["/v1/responses", "/v1/responses/compact"].contains(path) else { reply(connection, code: 404, content: Data()); return }
            Task { await handle(connection, data: content, suffix: String(path.dropFirst(3)), headers: headers) }
        }, failure: { [self] code, message in
            let data = try! JSONSerialization.data(withJSONObject: ["error": ["type": "bridge_request_error", "message": message]])
            reply(connection, code: code, content: data)
        }).read()
    }
    func reply(_ connection: NWConnection, code: Int, content: Data, sse: Bool = false, headers: [String: String] = [:], contentType: String? = nil) {
        let extra = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
        var data = Data("HTTP/1.1 \(code) Result\r\nContent-Type: \(contentType ?? (sse ? "text/event-stream" : "application/json"))\r\nContent-Length: \(content.count)\r\nConnection: close\r\n\(extra)\r\n".utf8)
        data.append(content)
        connection.send(content: data, completion: .contentProcessed { _ in connection.cancel() })
    }
    private func relatedOfficialAccount(_ body: ReviewJSON, headers: [String: String], auxiliary: Bool) -> String? {
        guard !gatewayMode, paths.root.lastPathComponent == officialMultiProfile else { return nil }
        return journal.relatedOfficialAccount(conversation: requestConversation(body, headers: headers),
            turn: requestTurn(body, headers: headers), parent: requestParent(body, headers: headers),
            activeSince: auxiliary ? Date().addingTimeInterval(-streamIdleTimeout()) : nil)
    }

    private func forwardOfficialHeaders(_ headers: [String: String], to request: inout URLRequest, accountChanged: Bool) {
        for (key, value) in headers where key.hasPrefix("x-codex-") || ["originator", "user-agent", "version", "session_id", "conversation_id", "openai-beta"].contains(key) {
            if key.hasPrefix("x-codex-api-") { continue }
            if accountChanged && (key.contains("account") || key.contains("workspace") || key.contains("conversation")) { continue }
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    // 按同回合或已识别的父任务使用官方账号。保留官方工具协议和文件标识。
    func officialTool(_ connection: NWConnection, data: Data, suffix: String, headers: [String: String]) async {
        guard !offlineOnly, let policy = try? BridgePolicy.read(libraryRoot), policy.allows("official/current/tool", library: nil), suffix != "/alpha/search" || policy.enabled(.network) else {
            fail(connection, message: "此模式禁止官方工具计费；请使用桥的接口工具或本地工具。"); return
        }
        let image = suffix.hasPrefix("/images/")
        let operation = image ? (suffix.hasSuffix("/edits") ? "官方图片编辑" : "官方绘图") : "官方网页搜索"
        let object = (try? JSONSerialization.jsonObject(with: data)) as? ReviewJSON ?? [:]
        let model = object["model"] as? String ?? (image ? "image-generation" : "web-search")
        let conversation = requestConversation(object, headers: headers)
        let bound = relatedOfficialAccount(object, headers: headers, auxiliary: true)
        let reason = bound == nil ? "官方专属工具 · 当前登录账号" : "官方专属工具 · 跟随对话账号"
        var event = RouteEvent(requestedModel: model, model: model, provider: "ChatGPT 官方账号", destination: "official", operation: operation, phase: "connecting", reason: reason, role: "official-tool")
        event.taskID = conversation
        event.turnID = requestTurn(object, headers: headers)
        event.parentID = requestParent(object, headers: headers)
        do {
            guard let account = try officialAccounts.choices(target: bound ?? "current").first else { throw AppFailure(message: "官方工具需要可用的官方登录。") }
            let display = account.id == teamPrimaryAccountID(libraryRoot) ? "主账号" : account.name
            event.accountID = account.id; event.accountName = display; event.provider = "官方 · " + display
            journal.record(event)
            let credentials = try await SavedOfficialAccountReader.shared.renewedCredentials(account, root: libraryRoot,
                sharedHome: authFile?.deletingLastPathComponent() ?? libraryRoot)
            var base = "https://chatgpt.com/backend-api/codex"
            if ProcessInfo.processInfo.environment["CODEX_API_TEST_HOME"] != nil,
               let test = ProcessInfo.processInfo.environment["CODEX_API_TEST_OFFICIAL_BASE"],
               let url = URL(string: test), url.host == "127.0.0.1", url.scheme == "http" { base = test }
            var request = URLRequest(url: URL(string: base + suffix)!)
            request.httpMethod = "POST"; request.httpBody = data
            request.timeoutInterval = max(600, streamIdleTimeout())
            request.setValue("Bearer " + credentials.access, forHTTPHeaderField: "Authorization")
            request.setValue(credentials.account, forHTTPHeaderField: "ChatGPT-Account-ID")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let differentLogin = (try? OfficialCredentials.read(authFile))?.account != credentials.account
            forwardOfficialHeaders(headers, to: &request, accountChanged: differentLogin)
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = request.timeoutInterval
            configuration.timeoutIntervalForResource = .greatestFiniteMagnitude
            let session = URLSession(configuration: configuration, delegate: RejectRedirect(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            connection.stateUpdateHandler = { state in
                if case .cancelled = state { session.invalidateAndCancel() }
                if case .failed = state { session.invalidateAndCancel() }
            }
            event.phase = "streaming"; journal.record(event)
            let (result, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw AppFailure(message: "官方工具未返回 HTTP 响应。") }
            let success = (200..<300).contains(http.statusCode)
            let usage = ((try? JSONSerialization.jsonObject(with: result)) as? [String: Any])?["usage"] as? [String: Any]
            event.phase = success ? "completed" : "failed"; event.http = http.statusCode
            event.tokens = usage.flatMap(TokenUsage.init)
            event.reason = success ? reason : "官方工具 HTTP \(http.statusCode)"
            journal.record(event)
            if image || usage != nil {
                let total = AppPaths(root: libraryRoot.appendingPathComponent("official-usage"))
                let perAccount = AppPaths(root: total.root.appendingPathComponent("accounts/" + account.id))
                for path in [total.root, perAccount.root] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
                let timestamp = Date()
                for paths in [total, perAccount] {
                    UsageRecorder(paths: paths, model: model).record(usage: usage, conversation: conversation, status: success ? "completed" : "failed", at: timestamp)
                }
            }
            var responseHeaders: [String: String] = [:]
            for key in ["x-codex-imagegen-request-id", "x-request-id", "retry-after"] {
                if let value = http.value(forHTTPHeaderField: key), !value.contains("\r"), !value.contains("\n") { responseHeaders[key] = value }
            }
            reply(connection, code: http.statusCode, content: result, headers: responseHeaders)
        } catch {
            event.phase = "failed"; event.reason = (error as? AppFailure)?.message ?? "官方工具连接中断；未重复提交生成任务"
            journal.record(event); fail(connection, message: event.reason)
        }
    }
    func handle(_ connection: NWConnection, data: Data, suffix: String, headers: [String: String]) async {
        do {
            guard var original = try JSONSerialization.jsonObject(with: data) as? [String: Any], var requested = original["model"] as? String else { throw AppFailure(message: "请求格式无效。") }
            if sideOnly {
                guard requested.hasPrefix("api/"), headers["x-codex-guardian"] == nil,
                      TeamGatewaySettings.read(libraryRoot).exposes(requested) else {
                    throw AppFailure(message: "Side 仅可使用中枢发布的 API 模型。")
                }
            }
            let conversation = requestConversation(original, headers: headers)
            let home = authFile?.deletingLastPathComponent() ?? libraryRoot
            var audit: SignalAutomaticReview?
            if ReviewModelProfile.isRoute(requested) && headers["x-codex-guardian"] == nil {
                let policy = try BridgePolicy.read(libraryRoot)
                let profile = try ReviewModelProfile.read(libraryRoot, id: requested)
                guard offlineOnly ? profile?.mode == "Offline" : paths.root.lastPathComponent == officialMultiProfile else {
                    throw AppFailure(message: "当前 Team 线路未启用审核模型。")
                }
                if let profile, profile.enabled, profile.workConfigured == true,
                   BridgeOperation(suffix: suffix, body: original).compaction || !SignalReviewBridge.explicitWorkflow(original) {
                    let mode = try ReviewRPC.call("signalReviewRunMode", [:], root: libraryRoot) as? ReviewJSON
                    guard mode?["runMode"] as? String == profile.mode else {
                        throw AppFailure(message: "组合模型与 Token·Bridge 当前运行模式不同。")
                    }
                    let current = offlineOnly ? nil : (try? officialAccounts.choices(target: "current").first?.id)
                    var selected = try signalTurns.choose(profile: profile, body: original, suffix: suffix, headers: headers,
                                                           conversation: conversation, root: libraryRoot, journal: journal,
                                                           offline: offlineOnly || profile.mode == "Offline", policy: policy,
                                                           home: home, currentAccount: current)
                    original = selected.workerRequest(original)
                    selected.requestedEffort = (original["reasoning"] as? ReviewJSON)?["effort"] as? String
                    requested = selected.route
                    audit = selected
                } else {
                    SignalReviewBridge.handle(connection, original: original, suffix: suffix, headers: headers,
                                              conversation: conversation, home: home, bridge: self)
                    return
                }
            }
            let memory = paths.root.lastPathComponent == officialMultiProfile && !gatewayMode && requested != "codex-auto-review"
                ? SignalMemoryTurn(body: original, suffix: suffix, headers: headers, conversation: conversation, home: home, root: libraryRoot) : nil
            if requested.hasPrefix(SignalLocalCatalog.prefix) && headers["x-codex-guardian"] == nil {
                guard offlineOnly || paths.root.lastPathComponent == officialMultiProfile else {
                    throw AppFailure(message: "本机对话需从 Token·Bridge 连接的 Codex 入口启动。")
                }
                original["model"] = requested
                let context: String?
                if let memory { context = await memoryRecall.context(memory) } else { context = nil }
                SignalLocalBridge.handle(connection, original: original, suffix: suffix, headers: headers,
                                         conversation: conversation, bridge: self, audit: audit, memory: memory, context: context)
                return
            }
            guard !offlineOnly else {
                throw AppFailure(message: "离线 Codex 入口仅使用已验证的本机模型。")
            }
            original = try BridgeCheckpoint(root: conversationRoot).expand(original, conversation: conversation, home: home)
            if (original["input"] as? [[String: Any]])?.contains(where: {
                ["compaction", "context_compaction"].contains($0["type"] as? String ?? "") &&
                ($0["encrypted_content"] as? String)?.hasPrefix(BridgeCheckpoint.legacyPrefix) == true
            }) == true {
                original = try replayLocalCheckpoint(original, conversation: conversation, home: home)
            }
            let modePolicy = try BridgePolicy.read(libraryRoot)
            if !modePolicy.enabled(.network) {
                let kinds = ["web_search", "web_search_preview"]
                if let chosen = (original["tool_choice"] as? [String: Any])?["type"] as? String, kinds.contains(chosen) { throw AppFailure(message: "桥内联网工具已关闭。") }
                if let tools = original["tools"] as? [[String: Any]] { original["tools"] = tools.filter { !kinds.contains($0["type"] as? String ?? "") } }
            }
            let operation = BridgeOperation(suffix: suffix, body: original).label
            if requested == "codex-auto-review" || headers["x-codex-guardian"] != nil {
                guard modePolicy.allows("official/current/codex-auto-review", library: nil) else { throw AppFailure(message: "当前模式禁止官方调用；官方安全审核未执行，不会绕过审核或扣官方额度。请切换官方模式完成需审核操作。") }
                let target = relatedOfficialAccount(original, headers: headers, auxiliary: true) ?? "current"
                let event = RouteEvent(requestedModel: requested, model: requested, provider: "ChatGPT 官方账号", destination: "official", operation: "官方安全审核", phase: "connecting", reason: "保留官方安全审核流程")
                official(connection, original: original, suffix: suffix, headers: headers, event: event, model: requested,
                    reason: event.reason, conversation: conversation, target: target)
                return
            }
            if requested.hasPrefix("api/openai/") {
                throw AppFailure(message: "OpenAI API 渠道已移除。请重新选择官方订阅账号或其他已配置渠道。")
            }
            if requested.hasPrefix("api/") {
                let route = requested.split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
                guard route.count == 3, let provider = TeamAPIProvider(rawValue: String(route[1])) else {
                    throw AppFailure(message: "API 渠道不存在，请在模型框重新选择。")
                }
                guard modePolicy.enabled(.api), audit == nil || modePolicy.enabled(.network) else {
                    throw AppFailure(message: provider.label + " 线路已暂停或订阅渠道已变化。")
                }
                guard let entry = provider.entries(libraryRoot).first(where: { $0.id == String(route[2]) }) else {
                    throw AppFailure(message: provider.label + " 的当前密钥目录未开放所选模型，请刷新目录。")
                }
                externalAPI(connection, original: original, suffix: suffix, headers: headers, requested: requested,
                            provider: provider, entry: entry, conversation: conversation,
                            reason: audit == nil ? "手选 " + provider.label : "组合模型工作线路", audit: audit, memory: memory)
                return
            }
            guard modePolicy.enabled(.official) else { throw AppFailure(message: "官方路由暂不可用。") }
            let main = try officialAccounts.choices(target: "current").first
            let automaticSelection = isOfficialAutoRoute(requested)
            let fixedRoute = automaticSelection ? nil : try officialRoute(requested)
            let model = automaticSelection ? String(requested.dropFirst(officialAutoPrefix.count)) : fixedRoute?.model ?? requested
            if automaticSelection && OfficialRoutingSettings.read(libraryRoot).enabled {
                var candidates = officialAutoCandidates(model)
                if OfficialRoutingSettings.read(libraryRoot).allowCredits == true {
                    candidates += candidates.map { "credit:" + $0 }
                }
                let juapiSettings = TeamJuAPISettings.read(libraryRoot)
                if juapiSettings.paidFallback, TeamAPIProvider.juapi.entries(libraryRoot).contains(where: { $0.id == model }),
                   modePolicy.enabled(.api) {
                    candidates.append(TeamJuAPISettings.route(model))
                }
                guard !model.contains("/"), teamNativeModels(home, root: libraryRoot).contains(where: { $0["slug"] as? String == model }), !candidates.isEmpty else {
                    throw AppFailure(message: "没有配置支持这个模型的 Auto 账号。")
                }
                attempt(connection, original: original, suffix: suffix, headers: headers, requested: requested,
                    candidates: candidates, conversation: conversation, reason: "按官方账号优先顺序轮换", memory: memory)
            } else {
                let related = fixedRoute == nil ? relatedOfficialAccount(original, headers: headers, auxiliary: false) : nil
                let owner = fixedRoute?.account ?? related
                guard owner.map({ id in teamAccounts(libraryRoot).contains { $0.id == id } }) != false,
                      !model.contains("/"), mainOfficialModels(home, root: libraryRoot, account: owner ?? main?.id).contains(where: {
                        $0["slug"] as? String == model
                      }) else { throw AppFailure(message: "所选官方账号或模型不可用，请在模型框重新选择。") }
                let reason = related != nil ? "跟随本轮官方账号" : (owner == nil ? "固定主账号" : "固定所选官方账号")
                let event = RouteEvent(requestedModel: audit?.profile.id ?? requested, model: model, provider: "ChatGPT 官方账号", destination: "official", operation: operation, phase: "connecting", reason: reason)
                official(connection, original: original, suffix: suffix, headers: headers, event: event, model: model,
                    reason: reason, conversation: conversation, target: owner ?? "current", audit: audit, memory: memory)
            }
        } catch {
            fail(connection, message: (error as? AppFailure)?.message ?? "请求无法解析")
        }
    }
    func attempt(_ connection: NWConnection, original: [String: Any], suffix: String, headers: [String: String], requested: String,
                 candidates: [String], conversation: String?, reason: String, continued: Bool = false, memory: SignalMemoryTurn? = nil) {
        if case .cancelled = connection.state { return }
        if case .failed = connection.state { return }
        guard let policy = try? BridgePolicy.read(libraryRoot) else { fail(connection, message: "路由设置无法读取；未发送请求。"); return }
        let rotation = isOfficialAutoRoute(requested)
        let held = rotation && !continued ? turnRoutes.route(conversation, body: original, requested: requested) : nil
        // Preserve turn affinity while the account works. A fresh request can still
        // move after an upstream rejection, before forwarding any of its output.
        let preferred = held.map { route in [route] + candidates.filter { $0 != route } } ?? candidates
        let candidates = preferred.filter { policy.allows($0.hasPrefix("credit:") ? String($0.dropFirst(7)) : $0, library: nil) }
        guard let candidate = candidates.first else {
            fail(connection, message: "Auto 暂无可用账号，当前进度已保留。"); return
        }
        let operation = BridgeOperation(suffix: suffix, body: original)
        let routeKey = operation.key(candidate)
        let rest = Array(candidates.dropFirst())
        func advance(_ failure: String, coolDown: Bool, retryAt: Date? = nil, probeCanRecover: Bool = false) {
            if coolDown {
                let retry = automatic.failed(routeKey, reason: failure, retryAt: retryAt, probeCanRecover: probeCanRecover)
                journal.update { $0.retryAfter = retry }
            }
            if rotation && coolDown { rotationRecovery.watch(candidate, key: routeKey) }
            attempt(connection, original: original, suffix: suffix, headers: headers, requested: requested,
                    candidates: rest, conversation: conversation, reason: failure, continued: true, memory: memory)
        }
        if let cooling = automatic.fallbackReason(routeKey) {
            if rotation { rotationRecovery.watch(candidate, key: routeKey) }
            advance(cooling, coolDown: false); return
        }
        func upstream(_ failure: UpstreamFailure, at url: URL?) {
            guard rotation else { advance(failure.reason, coolDown: true, retryAt: failure.retryAt); return }
            if failure.limited { advance(failure.reason, coolDown: true, retryAt: failure.retryAt) }
            else if failure.unavailable {
                Task {
                    if failure.needsNetworkCheck {
                        let reachable = await rotationNetworkHealthy()
                        if !reachable { fail(connection, message: "无法确认外部网络畅通，已暂停轮换；恢复网络后可继续。"); return }
                    }
                    let nextProbe = Date().addingTimeInterval(rotationInterval("CODEX_API_TEST_PROBE_INTERVAL", 240) + rotationInterval("CODEX_API_TEST_ROTATION_TICK", 5))
                    advance(failure.reason, coolDown: true, retryAt: nextProbe, probeCanRecover: true)
                }
            } else if [401, 403, 404, 410].contains(failure.code) {
                advance(failure.reason, coolDown: true, retryAt: Date().addingTimeInterval(240), probeCanRecover: true)
            } else {
                fail(connection, message: failure.reason + "；上游已响应但拒绝了请求，未重复提交。")
            }
        }
        let routeReason = continued && rotation ? "按分组切换 · " + reason : reason
        do {
            if let model = TeamJuAPISettings.model(for: candidate) {
                guard let entry = TeamAPIProvider.juapi.entries(libraryRoot).first(where: { $0.id == model }) else {
                    fail(connection, message: "JuAPI 当前密钥目录未开放 " + model + "。"); return
                }
                externalAPI(connection, original: original, suffix: suffix, headers: headers, requested: requested,
                            provider: .juapi, entry: entry, conversation: conversation,
                            reason: continued ? "官方线路已跳过 · " + reason : "同一轮的 JuAPI 线路", memory: memory)
                return
            }
            let credits = candidate.hasPrefix("credit:")
            if let selected = try officialRoute(credits ? String(candidate.dropFirst(7)) : candidate) {
                guard !rotation || selected.account != "auto" else { advance("已移除的自动账号路线", coolDown: false); return }
                if try officialAccounts.choices(target: selected.account, respectCooldown: true, payWithCredits: credits).isEmpty {
                    if rotation { rotationRecovery.watch(candidate, key: routeKey) }
                    advance("官方账号额度已用完或当前不可用", coolDown: false); return
                }
                var event = RouteEvent(requestedModel: requested, model: selected.model, provider: "ChatGPT 官方账号", destination: "official", operation: operation.label, phase: "connecting", reason: routeReason)
                event.billing = credits ? "允许使用额外积分" : "订阅额度"
                official(connection, original: original, suffix: suffix, headers: headers, event: event, model: selected.model,
                         reason: routeReason, conversation: conversation, target: selected.account,
                         exhausted: { advance($0, coolDown: false) }, recovered: { self.automatic.recovered(routeKey); self.rotationRecovery.recovered(candidate) },
                         respectCooldown: true, payWithCredits: credits, heldRoute: candidate,
                         rotationFailure: rotation ? { upstream($0, at: self.officialResponsesURL(suffix)) } : nil, memory: memory)
            } else { fail(connection, message: "Team 不接受第三方线路。") }
        } catch { advance((error as? AppFailure)?.message ?? "线路配置不可用", coolDown: false) }
    }
    func fail(_ connection: NWConnection, message: String) {
        let data = try! JSONSerialization.data(withJSONObject: ["error": ["message": message, "type": "routing_error"]])
        reply(connection, code: 400, content: data)
    }
    func officialResponsesURL(_ suffix: String) -> URL {
        if ProcessInfo.processInfo.environment["CODEX_API_TEST_HOME"] != nil,
           let base = ProcessInfo.processInfo.environment["CODEX_API_TEST_OFFICIAL_BASE"],
           let url = URL(string: base), url.host == "127.0.0.1", url.scheme == "http" { return URL(string: base + suffix)! }
        return URL(string: "https://chatgpt.com/backend-api/codex" + suffix)!
    }
    func official(_ connection: NWConnection, original: [String: Any], suffix: String, headers: [String: String], event: RouteEvent, model: String, reason: String, conversation: String?, target: String = "auto", tried: Set<String> = [], exhausted: ((String) -> Void)? = nil, recovered: (() -> Void)? = nil, respectCooldown: Bool = false, payWithCredits: Bool = false, heldRoute: String? = nil, rotationFailure: ((UpstreamFailure) -> Void)? = nil, audit: SignalAutomaticReview? = nil, memory: SignalMemoryTurn? = nil) {
        let route = "official/" + target + "/" + model
        guard (try? BridgePolicy.read(libraryRoot).allows(route, library: nil)) == true else { fail(connection, message: "官方路由模块已停用；未消耗官方额度。"); return }
        var event = event; event.destination = "official"; event.model = model
        event.taskLabel = event.taskLabel ?? shortTaskLabel(original)
        event.reasoningEffort = (original["reasoning"] as? [String: Any])?["effort"] as? String
        if event.requestedModel == visionModelRoute { event.role = "vision"; event.operation = "视觉辅助"; event.parentID = headers["x-codex-api-assist-id"] }
        event.taskID = conversation
        event.turnID = requestTurn(original, headers: headers)
        event.parentID = event.parentID ?? requestParent(original, headers: headers)
        if event.role == nil, event.parentID != nil { event.role = "subtask" }
        event.phase = "connecting"; event.reason = reason
        event.automaticAccount = target == "auto" && OfficialRoutingSettings.read(libraryRoot).enabled
        do {
            let held = turnRoutes.route(conversation, body: original, requested: event.requestedModel).flatMap { try? officialRoute($0) }
            let selectedTarget = target == "auto" && held?.model == model && !tried.contains(held!.account) ? held!.account : target
            guard let account = try officialAccounts.choices(target: selectedTarget, respectCooldown: respectCooldown, payWithCredits: payWithCredits).first(where: { !tried.contains($0.id) }) else {
                event.phase = "failed"; event.provider = "ChatGPT 官方账号"; event.reason = "候选官方账号已达订阅限额或暂不可用；自动选择不会用官方积分补位。"; journal.record(event)
                if let exhausted { exhausted(event.reason); return }
                let body = try JSONSerialization.data(withJSONObject: ["error": ["type": "route_unavailable", "message": event.reason]])
                reply(connection, code: 503, content: body); return
            }
            let display = account.id == teamPrimaryAccountID(libraryRoot) ? "主账号" : account.name
            event.accountID = account.id; event.accountName = display; event.provider = "官方 · " + display
            journal.record(event)
            Task {
                do {
                    let sharedHome = authFile?.deletingLastPathComponent() ?? libraryRoot
                    let credentials = try await SavedOfficialAccountReader.shared.renewedCredentials(account, root: libraryRoot, sharedHome: sharedHome)
                    var body = original; body["model"] = model
                    // Cached server handles and account metadata must not cross identities.
                    let current = try? OfficialCredentials.read(authFile)
                    let previous = event.operation == "官方安全审核" ? nil : (held?.account ?? journal.lastOfficialAccount(conversation, turn: event.turnID))
                    let changedAccount = previous.map { $0 != account.id } ?? (current?.account != credentials.account)
                    let differentLogin = current?.account != credentials.account
                    let changedProvider = event.operation != "官方安全审核" && journal.lastInferenceUsedExternalAPI(conversation)
                    body = nativeHandoffItems(body)
                    if changedAccount || changedProvider {
                        do {
                            body = try prepareOfficialHandoff(body, conversation: conversation, home: sharedHome,
                                                              preserveNativeContext: !changedProvider)
                            body = nativeHandoffItems(body)
                        }
                        catch { throw OfficialContextError(message: (error as? AppFailure)?.message ?? "无法核对跨账号续接上下文，已保留进度。") }
                        body.removeValue(forKey: "previous_response_id")
                    }
                    if changedAccount || differentLogin || changedProvider {
                        for key in ["prompt_cache_key", "client_metadata", "metadata", "user"] { body.removeValue(forKey: key) }
                    }
                    if let memory { body = memory.injecting(await memoryRecall.context(memory), into: body) }
                    var request = URLRequest(url: officialResponsesURL(suffix))
                    request.httpMethod = "POST"; request.timeoutInterval = streamIdleTimeout()
                    request.setValue("Bearer " + credentials.access, forHTTPHeaderField: "Authorization")
                    request.setValue(credentials.account, forHTTPHeaderField: "ChatGPT-Account-ID")
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    forwardOfficialHeaders(headers, to: &request, accountChanged: changedAccount || differentLogin || changedProvider)
                    let requestTemplate = request
                    let totalPaths = AppPaths(root: libraryRoot.appendingPathComponent("official-usage"))
                    let accountPaths = AppPaths(root: totalPaths.root.appendingPathComponent("accounts/" + account.id))
                    for path in [totalPaths.root, accountPaths.root] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
                    let outputID = event.id, outputThread = event.parentID ?? conversation
                    let operation = BridgeOperation(suffix: suffix, body: original)
                    if changedProvider, operation.compaction, let conversation {
                        request.url = officialResponsesURL("/responses")
                        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                        let history = try officialHandoffSummary(body)
                        request.httpBody = try JSONSerialization.data(withJSONObject: history)
                        let usage = ResponseUsage(recorder: UsageRecorder(paths: totalPaths, model: model), conversation: conversation,
                                                  mirror: UsageRecorder(paths: accountPaths, model: model))
                        event.reasoningEffort = nil
                        event.reason = "API 对话切回官方，正在生成兼容检查点"
                        journal.record(event)
                        _ = ResponseForwarder(connection: connection, request: request, usage: usage, operation: operation,
                            wantsStream: operation == .compactV2 && original["stream"] as? Bool == true,
                            resultTransform: { result in
                                try officialHandoffCheckpoint(result, operation: operation,
                                                              root: self.libraryRoot, conversation: conversation, model: model)
                            }, onFailure: { [self] failure in
                                event.phase = "failed"; event.http = failure.code
                                event.reason = display + "：接续摘要未完成 · " + failure.reason
                                journal.record(event)
                                if failure.limited { officialAccounts.limited(account.id, failure: failure) }
                                let body = try! JSONSerialization.data(withJSONObject: ["error": ["type": "route_unavailable", "message": event.reason]])
                                reply(connection, code: failure.code >= 400 ? failure.code : 502, content: body)
                            }, onStarted: {}, onFinished: { [self] code, failed, tokens in
                                event.phase = failed ? "interrupted" : "completed"; event.http = code; event.tokens = tokens
                                if !failed { event.reason = "已生成官方接续检查点" }
                                journal.record(event)
                            })
                        return
                    }
                    let audioAccount = account.identity.isEmpty ? account.id : account.identity
                    let canProjectToolAudio = event.operation != "官方安全审核"
                    let audioNotice = "服务端暂不接受工具音频，使用保留的文字继续。原始音频仍在历史中。"

                    // Retry only a rejected request whose output has not started, on the same
                    // prepared account, model and context. Do not create another visible route.
                    func forward(_ payload: [String: Any], canRetryAudio: Bool, reconnects: Int = 0, corrected: Bool = false) throws {
                        var request = requestTemplate
                        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
                        let usage = ResponseUsage(recorder: UsageRecorder(paths: totalPaths, model: model), conversation: conversation,
                                                  mirror: UsageRecorder(paths: accountPaths, model: model))
                        usage.onFinalResponse = memory.map { turn in { turn.deliveredResponse($0) } }
                        usage.onProgress = { [self] count in event.estimatedOutputTokens = count; journal.record(event) }
                        usage.onText = { [self] delta in journal.output(delta, eventID: outputID, threadID: outputThread) }
                        _ = ResponseForwarder(connection: connection, request: request, usage: usage, operation: operation,
                            wantsStream: original["stream"] as? Bool ?? false, rotation: rotationFailure != nil,
                            terminalInterruption: true, audit: audit,
                            onFailure: { [self] failure in
                                // Never replay a request whose delivery is uncertain. The next
                                // attempt opens a fresh connection using the system proxy.
                                if failure.safeToReconnect, reconnects < 2 {
                                    event.reason = "网络切换，正在原账号重连"
                                    journal.record(event)
                                    DispatchQueue.global().asyncAfter(deadline: .now() + (reconnects == 0 ? 0.5 : 1.0)) {
                                        switch connection.state {
                                        case .cancelled, .failed: return
                                        default: break
                                        }
                                        do { try forward(payload, canRetryAudio: canRetryAudio, reconnects: reconnects + 1, corrected: corrected) }
                                        catch { self.fail(connection, message: "网络重连请求无法编码。") }
                                    }
                                    return
                                }
                                if !corrected, !failure.limited, let correction = failure.officialCorrection,
                                   let compatible = correction.apply(to: payload),
                                   (try? BridgePolicy.read(libraryRoot).allows(route, library: nil)) == true {
                                    event.reason = correction.notice
                                    if correction == .reasoning { event.reasoningEffort = nil }
                                    journal.record(event)
                                    do {
                                        try forward(compatible, canRetryAudio: canRetryAudio, reconnects: reconnects, corrected: true)
                                        return
                                    } catch {
                                        // Preserve the original rejection if encoding the repaired payload fails.
                                    }
                                }
                                if canRetryAudio, failure.audioInputUnavailable,
                                   let projection = projectUnsupportedToolAudio(payload),
                                   (try? BridgePolicy.read(libraryRoot).allows(route, library: nil)) == true {
                                    audioCompatibility.recordRejection(account: audioAccount, model: model, suffix: suffix)
                                    event.reason = audioNotice
                                    journal.record(event)
                                    do {
                                        try forward(projection, canRetryAudio: false, reconnects: reconnects, corrected: corrected)
                                        return
                                    } catch {
                                        // Report the original rejection if the temporary request cannot be encoded.
                                    }
                                }
                                event.phase = "failed"; event.http = failure.code; event.reason = display + "：" + failure.reason; journal.record(event)
                                if failure.limited { officialAccounts.limited(account.id, failure: failure) }
                                if failure.limited && event.automaticAccount == true {
                                    var next = event; next.id = UUID().uuidString
                                    official(connection, original: original, suffix: suffix, headers: headers, event: next, model: model, reason: display + " 已限额，按优先顺序切换", conversation: conversation, target: target, tried: tried.union([account.id]), exhausted: exhausted, recovered: recovered, respectCooldown: respectCooldown, payWithCredits: payWithCredits, heldRoute: heldRoute)
                                } else if let rotationFailure { rotationFailure(failure)
                                } else if let exhausted { exhausted(event.reason)
                                } else {
                                    let body = try! JSONSerialization.data(withJSONObject: ["error": ["type": "route_unavailable", "message": event.reason]])
                                    reply(connection, code: failure.limited ? 503 : (failure.code >= 400 ? failure.code : 502), content: body)
                                }
                            }, onStarted: { [self] in
                                if event.requestedModel != visionModelRoute, !operation.compaction {
                                    turnRoutes.hold(heldRoute ?? ("official/" + account.id + "/" + model), conversation: conversation, body: original, requested: event.requestedModel)
                                }
                                recovered?(); officialAccounts.recovered(account.id); event.phase = "streaming"; journal.record(event)
                                recentRoute(event.requestedModel)
                            }, onFinished: { [self] code, failed, tokens in
                                if usage.endsTurn && !failed && !operation.compaction { turnRoutes.finish(conversation, body: original, requested: event.requestedModel) }
                                event.phase = failed ? "interrupted" : "completed"; event.http = code; event.tokens = tokens
                                if failed { event.reason = "输出中断，未跨账号重放" }
                                journal.record(event)
                            })
                    }

                    if canProjectToolAudio, audioCompatibility.unavailable(account: audioAccount, model: model, suffix: suffix),
                       let projection = projectUnsupportedToolAudio(body) {
                        event.reason = audioNotice
                        journal.record(event)
                        try forward(projection, canRetryAudio: false)
                    } else {
                        try forward(body, canRetryAudio: canProjectToolAudio)
                    }
                } catch {
                    event.phase = "failed"; event.reason = (error as? OfficialContextError)?.message ?? (error as? AppFailure)?.message ?? "官方账号登录无法读取或刷新，请重新登录该账号。"; journal.record(event)
                    if let exhausted, !(error is OfficialContextError) { exhausted(event.reason) } else { fail(connection, message: event.reason) }
                }
            }
        } catch {
            event.phase = "failed"; event.reason = (error as? AppFailure)?.message ?? "官方账号无法选择"; journal.record(event)
            if let exhausted { exhausted(event.reason) } else { fail(connection, message: event.reason) }
        }
    }
    func recentRoute(_ id: String) {
        let file = libraryRoot.appendingPathComponent("recent-models.json")
        var values = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) } ?? [:]
        values[id] = Date()
        try? privateWrite(JSONEncoder().encode(values), to: file)
    }


}

