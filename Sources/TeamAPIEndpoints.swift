import Foundation
import CryptoKit

struct TeamAPIEndpoint: Codable, Hashable, Identifiable {
    var id = UUID()
    var base: String

    static func normalize(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }), !trimmed.contains("\\"),
              var parts = URLComponents(string: trimmed), let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              !parts.percentEncodedPath.contains("%"),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              parts.scheme?.lowercased() == "https" || (parts.scheme?.lowercased() == "http" &&
                  ["127.0.0.1", "localhost", "[::1]", "::1"].contains(host)) else {
            throw AppFailure(message: "请输入 HTTPS 基础地址；本机回环支持 HTTP。地址不能含账号、查询参数或片段。")
        }
        guard !isRetiredOpenAIAPIHost(host) else {
            throw AppFailure(message: "OpenAI API 渠道已移除。ChatGPT 订阅请通过官方账号选择。")
        }
        parts.scheme = parts.scheme?.lowercased(); parts.host = host
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        guard let url = parts.url else { throw AppFailure(message: "API 基础地址无效。") }
        return url.absoluteString
    }

    func keyFile(_ provider: TeamAPIProvider, _ root: URL) -> URL {
        if !provider.origin.isEmpty && base == provider.origin { return provider.paths(root).secret }
        let digest = SHA256.hash(data: Data(base.utf8)).map { String(format: "%02x", $0) }.joined()
        return provider.paths(root).root.appendingPathComponent("endpoint-" + digest + ".key")
    }
}

struct TeamAPIChannel: Codable, Equatable {
    var name: String
    var endpoints: [TeamAPIEndpoint]
    var active: UUID
    var manualModels: [String] = []
    var responses = false
    var anthropic: Bool? = nil
    var primary: TeamAPIEndpoint? { endpoints.first }
    var selected: TeamAPIEndpoint? { endpoints.first { $0.id == active } }

    static let filename = "api-channels.json"
    static func read(_ root: URL) throws -> [String: Self] {
        let url = root.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: Self].self, from: Data(contentsOf: url))
    }

    func validated() throws -> Self {
        var value = self
        value.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.name.isEmpty, value.name.count <= 40, !value.name.contains(where: \.isNewline),
              !endpoints.isEmpty, endpoints.count <= 16, selected != nil,
              Set(endpoints.map(\.id)).count == endpoints.count else {
            throw AppFailure(message: "请填写渠道名称并选择要使用的地址，最多支持 16 个地址。")
        }
        value.endpoints = try endpoints.map { var endpoint = $0; endpoint.base = try TeamAPIEndpoint.normalize(endpoint.base); return endpoint }
        guard Set(value.endpoints.map(\.base)).count == endpoints.count else {
            throw AppFailure(message: "同一渠道的地址不能重复。")
        }
        guard manualModels.count <= 128, manualModels.allSatisfy({ Self.validModel($0) }) else {
            throw AppFailure(message: "模型 ID 只能包含字母、数字及 _. : / -，每行一个。")
        }
        value.manualModels = Array(Set(manualModels)).sorted()
        return value
    }

    static func validModel(_ id: String) -> Bool {
        id.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.:/-]{0,191}$"#, options: .regularExpression) != nil
    }

    func save(_ root: URL, provider: TeamAPIProvider, keys: [UUID: String]) throws {
        let value = try validated()
        var channels = try Self.read(root)
        let cleanKeys = keys.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard cleanKeys.values.allSatisfy({ !$0.contains(where: { $0.isWhitespace || $0.isNewline }) }) else {
            throw AppFailure(message: "API Key 须为单行且不能含空格。")
        }
        if let endpoint = value.selected, cleanKeys[endpoint.id, default: ""].isEmpty,
           !FileManager.default.isReadableFile(atPath: endpoint.keyFile(provider, root).path) {
            throw AppFailure(message: "请填写当前地址的 API Key。地址变更后须单独填写。")
        }
        let paths = provider.paths(root)
        try paths.prepare()
        for endpoint in value.endpoints {
            if let key = cleanKeys[endpoint.id], !key.isEmpty {
                let file = endpoint.keyFile(provider, root)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
                try privateWrite(Data(key.utf8), to: file)
            }
        }
        channels[provider.id] = value
        try privateWrite(JSONEncoder().encode(channels), to: root.appendingPathComponent(Self.filename))
    }
}

// Local model edits live separately from credentials and refreshed vendor caches.
struct TeamAPIModelEdits: Codable {
    var added: Set<String> = []
    var hidden: Set<String> = []
    var names: [String: String] = [:]

    static let filename = "api-model-edits.json"

    static func read(_ root: URL) throws -> [String: Self] {
        let url = root.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try JSONDecoder().decode([String: Self].self, from: Data(contentsOf: url))
    }

    static func update(_ root: URL, provider: TeamAPIProvider, id: String,
                       name: String? = nil, add: Bool = false, remove: Bool = false) throws {
        guard TeamAPIChannel.validModel(id) else {
            throw AppFailure(message: "请输入服务商提供的模型 ID。")
        }
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard name.count <= 80, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AppFailure(message: "显示名请使用不超过 80 个字符的单行文字。")
        }
        var all = try read(root)
        var edits = all[provider.id] ?? Self()
        if remove {
            edits.added.remove(id)
            edits.hidden.insert(id)
            edits.names.removeValue(forKey: id)
        } else {
            if add {
                edits.hidden.remove(id)
                edits.added.insert(id)
            }
            if name.isEmpty { edits.names.removeValue(forKey: id) }
            else { edits.names[id] = name }
        }
        all[provider.id] = edits
        try privateWrite(JSONEncoder().encode(all), to: root.appendingPathComponent(filename))
    }

    func apply(to entries: [TeamAPIModelDirectory.Entry], additions: [TeamAPIModelDirectory.Entry]) -> [TeamAPIModelDirectory.Entry] {
        var seen = Set<String>()
        return (entries + additions).compactMap { entry in
            guard !hidden.contains(entry.id), seen.insert(entry.id).inserted else { return nil }
            var result = entry
            if let name = names[entry.id] { result.displayNameOverride = name }
            return result
        }
    }
}

extension TeamAPIProvider {
    static func providers(_ root: URL) -> [Self] {
        let custom = (try? TeamAPIChannel.read(root))?.keys.sorted().compactMap { id in
            Self(rawValue: id).flatMap { $0.isCustom ? $0 : nil }
        } ?? []
        return allCases + custom
    }

    func channel(_ root: URL) -> TeamAPIChannel? {
        if let stored = (try? TeamAPIChannel.read(root))?[id] { return try? stored.validated() }
        guard !origin.isEmpty else { return nil }
        let endpoint = TeamAPIEndpoint(base: origin)
        return TeamAPIChannel(name: label, endpoints: [endpoint], active: endpoint.id,
                              manualModels: self == .cehwa ? ["DeepSeek-V4-Pro"] : [])
    }

    func displayName(_ root: URL) -> String { isCustom ? channel(root)?.name ?? label : label }

    func activeEndpoint(_ root: URL) throws -> TeamAPIEndpoint {
        // 损坏的配置不能回退到旧地址，以免送错密钥或请求。
        _ = try TeamAPIChannel.read(root)
        guard let endpoint = channel(root)?.selected else { throw AppFailure(message: "请先配置渠道地址。") }
        return endpoint
    }

    func credential(_ root: URL, network: Bool = false) throws -> (base: String, key: String, file: URL) {
        let endpoint = try activeEndpoint(root)
        let file = network && self == .juapi && endpoint.base == origin
            ? TeamJuAPISettings.networkPaths(root).secret : endpoint.keyFile(self, root)
        guard let key = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty, !key.contains(where: { $0.isNewline || $0.isWhitespace }) else {
            throw AppFailure(message: "请在 Team 配置该地址单独使用的 API Key。")
        }
        let allowsTestOrigin = endpoint.base == origin || (isCustom && endpoint.base == Self.stepPlanOrigin)
        let base = (allowsTestOrigin ? testOriginOverride : nil) ?? endpoint.base
        return (base, key, file)
    }

    static let stepPlanOrigin = "https://api.stepfun.com/step_plan/v1"

    func stepPlan(_ root: URL) -> Bool {
        isCustom && (try? activeEndpoint(root).base) == Self.stepPlanOrigin
    }

    static let arkOrigin = "https://ark.cn-beijing.volces.com/api/v3"

    func arkVideo(_ root: URL) -> Bool {
        isCustom && (try? activeEndpoint(root).base) == Self.arkOrigin
    }

    func manualEntries(_ root: URL) -> [TeamAPIModelDirectory.Entry] {
        guard let settings = channel(root) else { return [] }
        return settings.manualModels.map { manualEntry($0, settings: settings, root: root) }
    }

    func editedDirectory(_ entries: [TeamAPIModelDirectory.Entry], root: URL) -> [TeamAPIModelDirectory.Entry] {
        guard let edits = (try? TeamAPIModelEdits.read(root))?[id] else { return entries }
        let additions = channel(root).map { settings in
            edits.added.sorted().map { manualEntry($0, settings: settings, root: root) }
        } ?? []
        return edits.apply(to: entries, additions: additions)
    }

    private func manualEntry(_ id: String, settings: TeamAPIChannel, root: URL) -> TeamAPIModelDirectory.Entry {
        let transport = settings.selected?.base == Self.stepPlanOrigin ? "openai" : providerProtocol(settings)
        var entry = TeamAPIModelDirectory.Entry(id: id, endpoints: [transport])
        if directMiniMaxM4(entry, root: root) {
            entry.inputs = ["text", "image"]
            entry.efforts = ["low", "medium", "high", "xhigh", "max"]
            entry.defaultEffort = "max"
            entry.context = 1_000_000
        } else if self == .cehwa, !settings.responses, id == "DeepSeek-V4-Pro" {
            entry.efforts = ["none", "low", "high", "max"]
            entry.defaultEffort = "high"
        }
        return entry
    }

    private func providerProtocol(_ settings: TeamAPIChannel) -> String {
        if isCustom, settings.anthropic == true { return "anthropic" }
        return settings.responses ? "openai-response" : "openai"
    }

    var manualSyncOnly: Bool { self == .cehwa || isCustom }
}

// 原生 Codex 会在断流后重连。保留短时提交指纹，避免再次扣减按次套餐。
final class TeamCountedSubmissions: @unchecked Sendable {
    private let lock = NSLock()
    private var submissions: [String: (nonce: UUID, until: Date)] = [:]

    func begin(conversation: String, turn: String?, model: String, operation: String,
               input: Any) throws -> (String, UUID) {
        let identity: [String: Any] = ["conversation": conversation.lowercased(), "model": model,
            "operation": operation, "turn": turn as Any? ?? NSNull(), "input": turn == nil ? input : NSNull()]
        let data = try JSONSerialization.data(withJSONObject: identity, options: [.sortedKeys])
        let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        submissions = submissions.filter { $0.value.until > now }
        guard submissions[key] == nil else {
            throw AppFailure(message: "词花的这次请求已提交。为避免重复计次，请在对话中发起新一轮。")
        }
        let nonce = UUID()
        submissions[key] = (nonce, now.addingTimeInterval(30 * 60))
        return (key, nonce)
    }

    func completed(_ ticket: (String, UUID)?) {
        guard let (key, nonce) = ticket else { return }
        lock.lock(); defer { lock.unlock() }
        if submissions[key]?.nonce == nonce { submissions.removeValue(forKey: key) }
    }
}
