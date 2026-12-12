import Foundation
import CryptoKit

struct JuAPIErrorDiagnostic: Codable, Equatable {
    let code: String?
    let param: String?
    let requestID: String?
}

struct RouteEvent: Codable, Identifiable, Equatable {
    var id = UUID().uuidString
    var at = Date()
    var requestedModel: String
    var model: String
    var provider: String
    var destination: String
    var operation: String
    var phase: String
    var reason: String
    var http: Int?
    var tokens: TokenUsage?
    var accountID: String?
    var accountName: String?
    var automaticAccount: Bool?
    var role: String?
    var parentID: String?
    var visionSource: String?
    var taskID: String?
    var taskLabel: String? = nil
    var estimatedOutputTokens: Double? = nil
    var reasoningEffort: String? = nil
    var providerID: String? = nil
    var turnID: String? = nil
    var billing: String? = nil
    var openedAt: Date? = nil
    var startedAt: Date? = nil
    var juapiDiagnostic: JuAPIErrorDiagnostic? = nil

    var shortTask: String {
        if model == "codex-auto-review" || operation.contains("审核") { return "审核" }
        if role == "vision" || operation.contains("视觉") { return "识图" }
        if operation.contains("搜索") { return "搜索" }
        if operation.contains("网页") { return "读网页" }
        if operation.contains("仓库") { return "读仓库" }
        if operation.contains("图片") { return "绘图" }
        if operation.contains("视频") { return "视频" }
        if operation.contains("压缩") { return "压缩" }
        return taskLabel ?? (role == "subtask" ? "子任务" : "对话")
    }
}

func shortTaskLabel(_ body: [String: Any]) -> String {
    let text = String(latestTaskText(body).prefix(4096)).lowercased()
    let groups: [(String, [String])] = [
        ("搜索", ["搜索", "查资料", "联网查询", "search the web"]),
        ("修复", ["修好", "修复", "报错", "debug", "fix bug"]),
        ("编程", ["开发", "代码", "编译", "接口", "code", "implement"]),
        ("写作", ["写作", "文案", "润色", "撰写", "文章", "write a"]),
        ("分析", ["分析", "对比", "统计", "判断", "analy", "compare"]),
        ("翻译", ["翻译", "translate"])
    ]
    return groups.first { group in group.1.contains { text.contains($0) } }?.0 ?? "对话"
}

// Keep the successful channel across tool continuations of the same user turn.
// Only hashes and route IDs are kept; a new user input or explicit model choice releases it.
final class TurnRoutes: @unchecked Sendable {
    private let lock = NSLock()
    private var choices: [String: (String, String)] = [:]
    private func identity(_ conversation: String?, _ body: [String: Any], _ requested: String) -> (String, String)? {
        guard let conversation else { return nil }
        guard requested != "codex-auto-review", requested != visionModelRoute else { return nil }
        let key = SHA256.hash(data: Data((conversation + "\n" + requested).utf8)).map { String(format: "%02x", $0) }.joined()
        let data: Data
        if let turn = (body["client_metadata"] as? [String: Any])?["turn_id"] as? String, !turn.isEmpty { data = Data(turn.utf8) }
        else {
            let items = body["input"] as? [[String: Any]] ?? []
            let latest = items.last { $0["role"] as? String == "user" }
            let user: [String: Any] = ["content": latest?["content"] ?? body["input"] as? String ?? ""]
            guard let encoded = try? JSONSerialization.data(withJSONObject: user, options: [.sortedKeys]) else { return nil }
            data = encoded
        }
        let turn = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (key, turn)
    }
    func route(_ conversation: String?, body: [String: Any], requested: String) -> String? {
        guard let (key, turn) = identity(conversation, body, requested) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let value = choices[key], value.0 == turn else { choices.removeValue(forKey: key); return nil }
        return value.1
    }
    func hold(_ route: String, conversation: String?, body: [String: Any], requested: String) {
        guard let (key, turn) = identity(conversation, body, requested) else { return }
        lock.lock(); defer { lock.unlock() }
        choices[key] = (turn, route)
    }
    func finish(_ conversation: String?, body: [String: Any], requested: String) {
        guard let (key, turn) = identity(conversation, body, requested) else { return }
        lock.lock(); defer { lock.unlock() }
        if choices[key]?.0 == turn { choices.removeValue(forKey: key) }
    }
}

struct RouteSnapshot: Codable, Equatable {
    var version = "0.6.4"
    var teamVersion: String?
    var teamBuild: String?
    var updatedAt = Date()
    var gatewayID = UUID().uuidString
    var bridgePID: Int32? = ProcessInfo.processInfo.processIdentifier
    var port: Int = 0
    var profile: String = ""
    var events: [RouteEvent] = []
    var retryAfter: Date?
}

func managedRoutePort(_ root: URL) -> Int? {
    let config = root.appendingPathComponent("switcher/last-api-config.toml")
    return (try? String(contentsOf: config, encoding: .utf8)).flatMap(localGateway).flatMap { URL(string: $0)?.port }
}

func teamRouteStatusFile(_ root: URL, port: Int) -> URL {
    root.appendingPathComponent("route-status-\(port).json")
}

// Atomic writers replace the inode even if two updates have the same size.
struct RouteFileStamp: Equatable {
    let inode: UInt64
    let date: Date
    let size: UInt64

    init?(_ file: URL) {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let date = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber else { return nil }
        self.inode = inode.uint64Value
        self.date = date
        self.size = size.uint64Value
    }
}

// Multiple panels sample the same journal. Cache only successful decodes, keyed by absolute path.
private final class RouteSnapshotCache: @unchecked Sendable {
    static let shared = RouteSnapshotCache()
    private let lock = NSLock()
    private var entries: [URL: (RouteFileStamp, RouteSnapshot)] = [:]

    func read(_ file: URL) -> RouteSnapshot? {
        guard let stamp = RouteFileStamp(file) else { return nil }
        lock.lock()
        let cached = entries[file]
        lock.unlock()
        if let cached, cached.0 == stamp { return cached.1 }
        guard let data = try? Data(contentsOf: file),
              let value = try? JSONDecoder().decode(RouteSnapshot.self, from: data) else { return nil }
        if stamp == RouteFileStamp(file) {
            lock.lock()
            if entries.count >= 8 && entries[file] == nil { entries.removeAll(keepingCapacity: true) }
            entries[file] = (stamp, value)
            lock.unlock()
        }
        return value
    }
}

func readTeamRouteSnapshot(_ root: URL, port: Int, profile: String = officialMultiProfile) -> RouteSnapshot? {
    let files = [teamRouteStatusFile(root, port: port), root.appendingPathComponent("route-status.json")]
    return files.compactMap { RouteSnapshotCache.shared.read($0) }
        .filter { $0.port == port && $0.profile == profile }
        .max { $0.updatedAt < $1.updatedAt }
}

// Only request metadata and token counts are persisted. No prompts, output or credentials.
final class RouteJournal: @unchecked Sendable {
    private let root: URL
    private var file: URL?
    let lock = NSLock()
    var snapshot = RouteSnapshot()
    private var outputLease = Date.distantPast
    private var liveOutputs: [String: TeamOutputActivity] = [:]

    var hasActiveRequests: Bool {
        lock.lock(); defer { lock.unlock() }
        return snapshot.events.contains { $0.phase == "connecting" || $0.phase == "streaming" }
    }

    func observeOutput(now: Date = Date()) -> [TeamOutputActivity] {
        lock.lock(); defer { lock.unlock() }
        if now >= outputLease { liveOutputs.removeAll() }
        outputLease = now.addingTimeInterval(3)
        return liveOutputs.values.sorted { $0.at < $1.at }
    }

    func stopObservingOutput() {
        lock.lock(); defer { lock.unlock() }
        outputLease = .distantPast
        liveOutputs.removeAll()
    }

    func output(_ delta: String, eventID: String, threadID: String?, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        guard now < outputLease else { liveOutputs.removeAll(); return }
        var value = liveOutputs[eventID] ?? TeamOutputActivity(id: eventID, threadID: threadID, text: "", at: now, live: true)
        value.bytesReceived = (value.bytesReceived ?? value.text.utf8.count) + delta.utf8.count
        value.text = String((value.text + delta).suffix(8192))
        value.at = now
        liveOutputs[eventID] = value
        if liveOutputs.count > 16, let oldest = liveOutputs.values.min(by: { $0.at < $1.at }) { liveOutputs.removeValue(forKey: oldest.id) }
    }
    init(root: URL, profile: String, teamVersion: String? = nil, teamBuild: String? = nil) {
        self.root = root
        snapshot.profile = profile
        snapshot.teamBuild = teamBuild
        snapshot.teamVersion = teamVersion
        if profile == officialMultiProfile, let port = managedRoutePort(root), let previous = readTeamRouteSnapshot(root, port: port) {
            snapshot.events = Array(previous.events.filter {
                ["completed", "failed", "interrupted"].contains($0.phase) && Date().timeIntervalSince($0.at) < 7 * 86400
            }.suffix(100))
        }
    }
    func bind(port: Int, statusRoot: URL? = nil) {
        update { state in
            file = statusRoot?.appendingPathComponent("route-status.json") ?? teamRouteStatusFile(root, port: port)
            state.port = port
        }
    }
    func update(_ work: (inout RouteSnapshot) -> Void) {
        lock.lock(); defer { lock.unlock() }
        work(&snapshot); snapshot.updatedAt = Date()
        if Date() >= outputLease { liveOutputs.removeAll() }
        // The history budget never evicts live tasks. The launcher relies on this to defer upgrades.
        while snapshot.events.count > 100 {
            let finished = snapshot.events.indices.filter {
                let phase = snapshot.events[$0].phase
                return phase != "connecting" && phase != "streaming"
            }
            guard let oldest = finished.min(by: { snapshot.events[$0].at < snapshot.events[$1].at }) else { break }
            snapshot.events.remove(at: oldest)
        }
        if let file, let data = try? JSONEncoder().encode(snapshot) { try? privateWrite(data, to: file) }
    }
    func record(_ event: RouteEvent) {
        var event = event; event.at = Date()
        update { state in
            if liveOutputs[event.id] != nil { liveOutputs[event.id]?.live = ["connecting", "streaming"].contains(event.phase) }
            if let i = state.events.firstIndex(where: { $0.id == event.id }) {
                event.openedAt = state.events[i].openedAt ?? state.events[i].at
                event.startedAt = state.events[i].startedAt ?? (event.phase == "streaming" ? event.at : nil)
                state.events[i] = event
            } else {
                event.openedAt = event.at
                if event.phase == "streaming" { event.startedAt = event.at }
                state.events.append(event)
            }
        }
    }
    func knownReviewGenerator(_ conversation: String, turn: String) -> [String: String]? {
        lock.lock(); defer { lock.unlock() }
        let parents = snapshot.events.filter {
            $0.taskID?.lowercased() == conversation.lowercased() && $0.turnID != turn &&
            ($0.phase == "completed" || $0.phase == "interrupted") &&
            ["official", "api", "local"].contains($0.destination) && $0.operation != "官方安全审核" &&
            !$0.operation.contains("压缩") && $0.role != "vision" &&
            TeamAPIChannel.validModel($0.model)
        }
        guard let previous = parents.max(by: { $0.at < $1.at }) else { return nil }
        if previous.destination == "official" { return ["provider": "codex", "model": previous.model] }
        if previous.destination == "local" { return ["provider": "gguf", "model": previous.model] }
        if let id = previous.providerID, let provider = TeamAPIProvider(rawValue: id) {
            return ["provider": provider.stepPlan(root) ? "step-plan" : id, "model": previous.model]
        }
        return nil
    }

    // 同回合或显式父任务才能绑定普通续接。专用工具还可识别正在运行的原会话。
    func relatedOfficialAccount(conversation: String?, turn: String?, parent: String?, activeSince: Date?) -> String? {
        func matches(_ event: RouteEvent, _ id: String?) -> Bool {
            guard let id, !id.isEmpty else { return false }
            return event.taskID?.caseInsensitiveCompare(id) == .orderedSame
        }
        lock.lock(); defer { lock.unlock() }
        let requests = snapshot.events.filter {
            $0.destination == "official" && $0.accountID != nil && $0.accountID != "current" &&
                $0.operation == "模型请求" &&
                $0.role != "vision"
        }
        if let turn, !turn.isEmpty {
            let sameTurn = requests.filter { matches($0, conversation) && $0.turnID == turn }
            if let account = sameTurn.last(where: { $0.requestedModel.hasPrefix("official/") })?.accountID ??
                sameTurn.last?.accountID { return account }
        }
        if let parent, parent.caseInsensitiveCompare(conversation ?? "") != .orderedSame {
            let linked = requests.filter { matches($0, parent) }
            if let account = linked.last?.accountID { return account }
        }
        guard let activeSince else { return nil }
        let active = Set(requests.filter {
            matches($0, conversation) && ["connecting", "streaming"].contains($0.phase) &&
                $0.at >= activeSince
        }.compactMap(\.accountID))
        return active.count == 1 ? active.first : nil
    }

    func lastOfficialAccount(_ conversation: String?, turn: String?) -> String? {
        guard let conversation else { return nil }
        lock.lock(); defer { lock.unlock() }
        let requests = snapshot.events.filter {
            $0.taskID?.caseInsensitiveCompare(conversation) == .orderedSame && $0.destination == "official" &&
                $0.accountID != nil && $0.role != "official-tool" && $0.operation != "官方安全审核" &&
                ($0.phase == "completed" || $0.phase == "interrupted")
        }
        if let turn, let account = requests.last(where: { $0.turnID == turn })?.accountID { return account }
        return requests.last?.accountID
    }
    func lastInferenceUsedExternalAPI(_ conversation: String?) -> Bool {
        guard let conversation else { return false }
        lock.lock(); defer { lock.unlock() }
        return snapshot.events.filter {
            $0.taskID?.caseInsensitiveCompare(conversation) == .orderedSame && ["official", "api"].contains($0.destination) &&
            ($0.phase == "completed" || $0.phase == "interrupted") &&
            !["官方安全审核", "上下文压缩"].contains($0.operation) && !["official-tool", "vision"].contains($0.role ?? "")
        }.max { $0.at < $1.at }?.destination == "api"
    }

    func assistantSource(_ parentID: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let event = snapshot.events.last(where: { $0.parentID == parentID && $0.role == "vision" && $0.phase == "completed" }) else { return nil }
        return compactProviderName(event.accountName ?? event.provider) + "·" + event.model
    }
}

// Recovery is checked by the next real request, without extra paid probe calls.
final class AutomaticRouting: @unchecked Sendable {
    let lock = NSLock()
    let file: URL?
    var failures: [String: AccountCooldown]
    init(root: URL? = nil) {
        file = root?.appendingPathComponent("model-route-status.json")
        failures = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: AccountCooldown].self, from: $0) } ?? [:]
    }
    func fallbackReason(_ key: String, now: Date = Date()) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let failure = failures[key], now < failure.until else { return nil }
        return failure.reason + "；重试时间 " + failure.until.formatted(date: .omitted, time: .standard)
    }
    func failed(_ key: String, reason: String, retryAt: Date? = nil, now: Date = Date(), probeCanRecover: Bool = false) -> Date {
        lock.lock(); defer { lock.unlock() }
        let retry = retryAt.map { max($0, now.addingTimeInterval(1)) } ?? now.addingTimeInterval(30)
        failures[key] = AccountCooldown(until: retry, reason: reason, probeCanRecover: probeCanRecover ? true : nil)
        if let file { try? privateWrite(JSONEncoder().encode(failures), to: file) }
        return retry
    }
    func deferRecovery(_ key: String, interval: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        guard failures[key]?.probeCanRecover == true else { return }
        failures[key]?.until = Date().addingTimeInterval(interval)
        if let file { try? privateWrite(JSONEncoder().encode(failures), to: file) }
    }
    func recoveredIfUnrestricted(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        guard failures[key]?.probeCanRecover == true else { return }
        failures.removeValue(forKey: key)
        if let file { try? privateWrite(JSONEncoder().encode(failures), to: file) }
    }
    func recovered(_ key: String) {
        lock.lock(); defer { lock.unlock() }
        if failures.removeValue(forKey: key) != nil, let file { try? privateWrite(JSONEncoder().encode(failures), to: file) }
    }
}

struct OfficialCredentials {
    var access: String
    var account: String
    static func read(_ file: URL?) throws -> OfficialCredentials {
        guard let file else { throw AppFailure(message: "未找到官方登录，请重新登录。") }
        return try read(Data(contentsOf: file))
    }
    static func read(_ data: Data) throws -> OfficialCredentials {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["auth_mode"] as? String == "chatgpt", let tokens = obj["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String, !access.isEmpty,
              let account = tokens["account_id"] as? String, !account.isEmpty else {
            throw AppFailure(message: "官方登录不可用，无法自动兜底；请在官方应用重新登录。")
        }
        return OfficialCredentials(access: access, account: account)
    }
}

func bridgeLibraryRoot(_ paths: AppPaths) -> URL {
    paths.root.deletingLastPathComponent().lastPathComponent == "profiles"
        ? paths.root.deletingLastPathComponent().deletingLastPathComponent() : paths.root
}

func requestParent(_ body: [String: Any], headers: [String: String]) -> String? {
    let metadata = body["client_metadata"] as? [String: Any] ?? [:]
    return headers["x-codex-parent-thread-id"] ?? metadata["parent_thread_id"] as? String ?? metadata["parent_id"] as? String
}

func requestConversation(_ body: [String: Any], headers: [String: String]) -> String? {
    let metadata = body["client_metadata"] as? [String: Any] ?? [:]
    return headers["thread-id"] ?? headers["x-codex-conversation-id"] ?? metadata["thread_id"] as? String
        ?? headers["session-id"] ?? headers["session_id"] ?? metadata["session_id"] as? String
        ?? headers["conversation-id"] ?? headers["conversation_id"]
}


func requestTurn(_ body: [String: Any], headers: [String: String]) -> String? {
    headers["x-codex-turn-id"] ?? (body["client_metadata"] as? [String: Any])?["turn_id"] as? String
}
