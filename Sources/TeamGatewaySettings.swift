import Foundation

struct TeamGatewaySettings: Codable {
    static let profile = "local-gateway"
    static let port: UInt16 = 17649
    static let baseURL = "http://127.0.0.1:\(port)/v1"
    var enabled = false
    // nil 保留旧版的全部发布；空集合明确不发布。
    var modelIDs: Set<String>? = nil
    var aliases: [TeamGatewayAlias]? = nil

    func exposes(_ id: String) -> Bool { modelIDs?.contains(id) ?? true }

    static func models(_ root: URL, juapiOnly: Bool = false) -> [TeamGatewayModel] {
        let providers = juapiOnly ? [.juapi] : TeamAPIProvider.providers(root)
        return providers.flatMap { provider in
            let isStepPlan = provider.stepPlan(root)
            let name = isStepPlan ? "Step Plan" : provider.displayName(root)
            let chat = Set(provider.entries(root).map(\.id))
            return provider.directory(root).sorted { $0.id < $1.id }.map { entry in
                TeamGatewayModel(id: provider.route(entry.id), entry: entry, provider: provider, channel: name,
                                 interfaces: Self.interfaces(provider, entry), codexSelectable: chat.contains(entry.id),
                                 displayName: entry.displayNameOverride ?? (isStepPlan ? "Step Plan·" + (entry.name ?? entry.id) : entry.name ?? entry.id))
            }
        }
    }

    static func translatesResponses(_ provider: TeamAPIProvider, _ entry: TeamAPIModelDirectory.Entry) -> Bool {
        provider.usesChat(entry) && provider.interfaces(entry).contains(.chat) &&
            conversationalModel(entry.id) && !(provider == .juapi && entry.family == "deepseek-v4-pro")
    }

    static func translatesMessages(_ provider: TeamAPIProvider, _ entry: TeamAPIModelDirectory.Entry) -> Bool {
        let native = provider.interfaces(entry)
        return native.contains(.chat) && !native.contains(.messages) && conversationalModel(entry.id)
    }

    private static func interfaces(_ provider: TeamAPIProvider, _ entry: TeamAPIModelDirectory.Entry) -> [TeamAPIInterface] {
        var result = provider.interfaces(entry)
        if !result.contains(.responses), translatesResponses(provider, entry) { result.append(.responses) }
        if translatesMessages(provider, entry) { result.append(.messages) }
        return result
    }

    func activeAliases(_ models: [TeamGatewayModel]) -> [(TeamGatewayAlias, [TeamGatewayModel], [TeamAPIInterface])] {
        let exposed = models.filter { exposes($0.id) }
        return (aliases ?? []).compactMap { alias in
            let nodes = alias.models.compactMap { id in exposed.first { $0.id == id } }
            guard let first = nodes.first else { return nil }
            let interfaces = first.interfaces.filter { kind in
                [.chat, .responses, .messages].contains(kind) && nodes.allSatisfy { $0.interfaces.contains(kind) }
            }
            return interfaces.isEmpty ? nil : (alias, nodes, interfaces)
        }
    }

    mutating func setAlias(_ alias: TeamGatewayAlias, models: [TeamGatewayModel]) throws {
        guard alias.name.range(of: #"^[a-z0-9][a-z0-9-]{0,47}$"#, options: .regularExpression) != nil,
              (1...3).contains(alias.models.count), Set(alias.models).count == alias.models.count,
              alias.models.allSatisfy({ id in exposes(id) && models.contains { $0.id == id } }) else {
            throw AppFailure(message: "请填写小写字母、数字或连字符组成的别名，再选 1–3 个不同的已发布模型。")
        }
        aliases = (aliases ?? []).filter { $0.name != alias.name } + [alias]
        guard activeAliases(models).contains(where: { $0.0.name == alias.name }) else {
            throw AppFailure(message: "主模型与备用模型至少需要一个共同的对话接口。")
        }
    }

    static func keyFile(_ root: URL) -> URL { root.appendingPathComponent("local-gateway-key") }
    static func read(_ root: URL) -> Self {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("local-gateway.json")) else { return Self() }
        return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }
    func save(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent("local-gateway.json"))
    }
    static func credential(_ root: URL) throws -> String {
        let key = try String(contentsOf: keyFile(root), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.hasPrefix("team-local-"), key.count >= 48 else { throw AppFailure(message: "本机网关密钥不可读。") }
        return key
    }
    static func prepareKey(_ root: URL) throws {
        let file = keyFile(root)
        if FileManager.default.fileExists(atPath: file.path) { _ = try credential(root); return }
        let key = "team-local-" + UUID().uuidString.lowercased() + UUID().uuidString.lowercased()
        try privateWrite(Data(key.utf8), to: file)
    }
}

struct TeamGatewayAlias: Codable, Identifiable, Equatable {
    var name: String
    var models: [String]
    var id: String { "route/" + name }
}

func gatewayEffort(_ payload: [String: Any]) -> String? {
    let value = (payload["reasoning"] as? [String: Any])?["effort"] as? String ?? payload["reasoning_effort"] as? String
    return value.flatMap { $0.range(of: #"^[a-z][a-z0-9_-]{0,23}$"#, options: .regularExpression) != nil ? $0 : nil }
}

struct TeamGatewayModel: Identifiable {
    let id: String
    let entry: TeamAPIModelDirectory.Entry
    let provider: TeamAPIProvider
    let channel: String
    let interfaces: [TeamAPIInterface]
    let codexSelectable: Bool
    let displayName: String

    var reasoningLevels: [String] {
        // 目录已声明可用档位时才发布。保留供应商的顺序。
        var seen = Set<String>()
        return (entry.efforts ?? []).filter {
            $0.range(of: #"^[a-z][a-z0-9_-]{0,23}$"#, options: .regularExpression) != nil && seen.insert($0).inserted
        }
    }

    var reasoningDefault: String? { entry.defaultEffort.flatMap { reasoningLevels.contains($0) ? $0 : nil } }
    var translatesResponses: Bool { TeamGatewaySettings.translatesResponses(provider, entry) }
}
