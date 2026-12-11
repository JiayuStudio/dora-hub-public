import Foundation

struct TeamJuAPISettings: Codable {
    static let qualifiedModels = ["gpt-6.1-sol", "gpt-6-astra", "gpt-6.1-terra", "gpt-6-luna"]
    static let imageModels: Set<String> = ["gpt-6.1-sol", "gpt-6-astra", "gpt-6.1-terra"]
    static let origin = TeamAPIProvider.juapi.origin
    static let providerID = TeamAPIProvider.juapi.rawValue

    var enabled = false
    var approvedModels: [String] = []
    var autoDiscoverModels: Bool? = nil
    var allConversationModels: Bool? = nil
    var dedicatedNetworkKey: Bool? = nil
    var paidFallback = false
    var rechargeUnits: Double = 15_000
    var rechargeYuan: Double = 480

    var visibleModels: [String] {
        enabled ? Array(Set(approvedModels)).sorted() : []
    }

    var yuanPerUnit: Double {
        rechargeUnits > 0 && rechargeUnits.isFinite && rechargeYuan > 0 && rechargeYuan.isFinite ? rechargeYuan / rechargeUnits : 0.032
    }

    static func read(_ root: URL) -> Self {
        (try? Data(contentsOf: root.appendingPathComponent("juapi-settings.json")))
            .flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    func save(_ root: URL) throws {
        try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent("juapi-settings.json"))
    }

    static func route(_ model: String) -> String { routeModelID(providerID, model) }

    static func model(for route: String) -> String? {
        let prefix = routeModelID(providerID, "")
        guard route.hasPrefix(prefix) else { return nil }
        let model = String(route.dropFirst(prefix.count))
        return model.isEmpty || model.contains(where: { $0.isWhitespace || $0.isNewline }) ? nil : model
    }

    static func paths(_ root: URL) -> AppPaths {
        LibraryStore(root: root).paths(providerID)
    }
    static func networkPaths(_ root: URL) -> AppPaths { LibraryStore(root: root).paths("juapi-network") }
    static func networkCatalog(_ root: URL) -> URL { root.appendingPathComponent("juapi-network-models.json") }

    static var provider: Provider {
        Provider(id: providerID, name: "JuAPI", connection: Connection(baseURL: origin))
    }
}


func apiVideoPart(_ part: [String: Any]) -> Bool {
    let type = part["type"] as? String
    if type == "input_video" || type == "video_url" { return true }
    return type == "input_file" && (part["filename"] as? String ?? "").lowercased().hasSuffix(".mp4")
}

// Responses 视频或内联 MP4 转成阶跃 Chat Completions 的视频内容。
func apiVideoURL(_ part: [String: Any]) -> String? {
    let field = part["video_url"]
    let raw = field as? String ?? (field as? [String: String])?["url"] ?? part["file_data"] as? String
    guard let raw else { return nil }
    if let url = URL(string: raw), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil { return raw }
    let prefix = "data:video/mp4;base64,"
    if raw.hasPrefix(prefix) { return raw }
    if part["type"] as? String == "input_file", !raw.isEmpty,
       raw.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [43, 47, 61].contains($0) }) {
        return prefix + raw
    }
    return nil
}

func validateAPIInput(_ items: [[String: Any]], provider: TeamAPIProvider, model: TeamAPIModelDirectory.Entry) throws {
    for item in items {
        let parts = [item] + (item["content"] as? [[String: Any]] ?? []) + (item["output"] as? [[String: Any]] ?? [])
        for part in parts {
            let kind = part["type"] as? String ?? ""
            if apiVideoPart(part), model.inputs?.contains("video") == true {
                guard (part["file_id"] == nil || part["file_id"] is NSNull), apiVideoURL(part) != nil else {
                    throw AppFailure(message: "请使用可直接访问的 HTTPS 视频链接，或重新附加内联 MP4。")
                }
                continue
            }
            guard ["input_image", "input_file", "input_audio", "input_video", "image_url", "image"].contains(kind) else { continue }
            guard part["file_id"] == nil else {
                throw AppFailure(message: "附件属于原服务，请在当前线路重新附加本机文件。")
            }
            if ["input_audio", "input_video"].contains(kind) ||
                (["input_image", "image_url", "image"].contains(kind) && !provider.supportsImages(model)) ||
                (kind == "input_file" && provider != .juapi) {
                throw AppFailure(message: "所选 \(provider.label) 模型未开放这种附件。请改用支持该附件的线路。")
            }
        }
    }
}

struct TeamAPIProvider: RawRepresentable, Hashable, Identifiable, CaseIterable {
    let rawValue: String
    private init(builtin: String) { rawValue = builtin }
    static let juapi = Self(builtin: "juapi"), deepseek = Self(builtin: "deepseek")
    static let nowcoding = Self(builtin: "nowcoding")
    static let cehwa = Self(builtin: "cehwa")
    static let allCases: [Self] = [.juapi, .deepseek, .nowcoding, .cehwa]
    init?(rawValue: String) {
        guard Self.allCases.contains(where: { $0.rawValue == rawValue }) ||
              rawValue.range(of: #"^custom-[a-f0-9-]{36}$"#, options: .regularExpression) != nil else { return nil }
        self.rawValue = rawValue
    }
    static func custom() -> Self { Self(builtin: "custom-" + UUID().uuidString.lowercased()) }
    var isCustom: Bool { rawValue.hasPrefix("custom-") }

    var id: String { rawValue }
    var label: String {
        switch self {
        case .juapi: return "JuAPI"
        case .deepseek: return "DeepSeek"
        case .nowcoding: return "NowCoding"
        case .cehwa: return "CEHWA·词花"
        default: return "自定义渠道"
        }
    }
    var origin: String {
        switch self {
        case .juapi: return "https://www.juapi.net/v1"
        case .deepseek: return "https://api.deepseek.com"
        case .nowcoding: return "https://api.nowcoding.cn/v1"
        case .cehwa: return "https://router.cehwa.com/v1"
        default: return ""
        }
    }
    var quotaURL: URL? {
        self == .nowcoding ? URL(string: "https://ktcoding.cn/quota.html") : nil
    }
    // 测试线路只接受明确开启的本机回环服务。
    var testOriginOverride: String? {
        let environment = ProcessInfo.processInfo.environment
        if environment["CODEX_API_TEST_HOME"] != nil,
           let value = environment["TEAM_" + rawValue.uppercased().replacingOccurrences(of: "-", with: "_") + "_TEST_ORIGIN"],
           let url = URLComponents(string: value), url.scheme == "http", url.host == "127.0.0.1",
           url.port != nil, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil { return value }
        return nil
    }
    func paths(_ root: URL) -> AppPaths { LibraryStore(root: root).paths(rawValue) }
    func catalogFile(_ root: URL) -> URL { root.appendingPathComponent(rawValue + "-models.json") }
    func route(_ model: String) -> String { routeModelID(rawValue, model) }
    func configured(_ root: URL) -> Bool {
        (try? credential(root)) != nil
    }

    func accepts(_ entry: TeamAPIModelDirectory.Entry) -> Bool {
        switch self {
        case .juapi:
            let id = entry.family
            let openAI = id.hasPrefix("gpt-") || id.hasPrefix("chatgpt-") || id.hasPrefix("codex-") ||
                id.range(of: #"^o[0-9]+(?:$|[-.])"#, options: .regularExpression) != nil ||
                entry.owner?.lowercased() == "openai"
            return openAI && conversationalModel(id) &&
                !["realtime", "instruct", "search-api", "search-preview"].contains(where: id.contains) &&
                (entry.endpoints.isEmpty || entry.endpoints.contains("openai") || entry.endpoints.contains("openai-response"))
        case .deepseek:
            return entry.family.hasPrefix("deepseek-") && conversationalModel(entry.id)
        case .nowcoding:
            return ["qwen3.8-27b", "qwen3.8-27b-2"].contains(entry.id)
        default: return conversationalModel(entry.id) && !interfaces(entry).isEmpty
        }
    }

    func directory(_ root: URL) -> [TeamAPIModelDirectory.Entry] {
        guard configured(root), !arkVideo(root), self != .juapi || TeamJuAPISettings.read(root).enabled else { return [] }
        return editedDirectory(uneditedDirectory(root), root: root)
    }

    private func uneditedDirectory(_ root: URL) -> [TeamAPIModelDirectory.Entry] {
        if stepPlan(root) {
            // 阶跃 Chat Completion API 明确列出五档推理强度。
            return [.init(id: "step-5", endpoints: ["openai"], name: "Step 5", context: 1_000_000,
                          output: 64_000, inputs: ["text", "image", "video"],
                          efforts: ["low", "medium", "high", "xhigh", "max"], defaultEffort: "medium")]
        }
        if self == .juapi {
            let settings = TeamJuAPISettings.read(root)
            guard settings.enabled else { return [] }
            let primary = TeamAPIModelDirectory.read(root, provider: self)?.models ??
                ((try? activeEndpoint(root).base) == origin ? settings.visibleModels.map { .init(id: $0, endpoints: ["openai-response"]) } : [])
            if settings.dedicatedNetworkKey == true, (try? activeEndpoint(root).base) == origin {
                let names: Set<String> = ["deepseek-search", "deepseek-fetch"]
                let rows = (try? Data(contentsOf: TeamJuAPISettings.networkCatalog(root)))
                    .flatMap { try? JSONDecoder().decode(TeamAPIModelDirectory.self, from: $0) }?.models ?? []
                return primary.filter { !names.contains($0.id) } + rows.filter { names.contains($0.id) }
            }
            return primary
        }
        let manual = manualEntries(root)
        let discovered = self == .cehwa ? [] : (TeamAPIModelDirectory.read(root, provider: self)?.models.filter(accepts) ?? [])
        let ids = Set(manual.map(\.id))
        return manual + discovered.filter { !ids.contains($0.id) }
    }

    func entries(_ root: URL, juapiSettings: TeamJuAPISettings? = nil) -> [TeamAPIModelDirectory.Entry] {
        let directory = TeamAPIModelDirectory.read(root, provider: self)
        if self != .juapi {
            return self.directory(root).filter { !Set(interfaces($0)).isDisjoint(with: [.chat, .responses]) }
        }
        let settings = juapiSettings ?? TeamJuAPISettings.read(root)
        guard settings.enabled, configured(root) else { return [] }
        if let directory {
            let allowed = directory.models.filter { entry in
                let conversational = conversationalModel(entry.id) &&
                    !["realtime", "instruct", "search-api", "search-preview"].contains(where: entry.family.contains) &&
                    !Set(interfaces(entry)).isDisjoint(with: [.chat, .responses])
                return ((settings.allConversationModels == true && conversational) || accepts(entry)) &&
                    (settings.allConversationModels == true || settings.autoDiscoverModels != false ||
                     settings.approvedModels.contains(entry.id))
            }
            // Explicit additions may opt into an unselected vendor model. Reuse its actual capabilities.
            let known = Dictionary(directory.models.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return editedDirectory(allowed, root: root).map { entry in
                guard var verified = known[entry.id] else { return entry }
                verified.displayNameOverride = entry.displayNameOverride
                return verified
            }.filter { !Set(interfaces($0)).isDisjoint(with: [.chat, .responses]) }
        }
        let fallback = (try? activeEndpoint(root).base) == origin
            ? settings.visibleModels.map { TeamAPIModelDirectory.Entry(id: $0, endpoints: ["openai-response"]) }.filter(accepts) : []
        return editedDirectory(fallback, root: root).filter { !Set(interfaces($0)).isDisjoint(with: [.chat, .responses]) }
    }

    func usesChat(_ model: TeamAPIModelDirectory.Entry) -> Bool {
        switch self {
        case .juapi, .cehwa: return !model.endpoints.contains("openai-response")
        case .deepseek, .nowcoding: return true
        default: return !model.endpoints.contains("openai-response")
        }
    }

    func directMiniMaxM4(_ model: TeamAPIModelDirectory.Entry, root: URL) -> Bool {
        guard model.family == "minimax-m4", let endpoint = try? activeEndpoint(root),
              let host = URL(string: endpoint.base)?.host else { return false }
        return ["api.minimax.cn", "api.minimaxi.com", "api.minimax.io"].contains(host)
    }

    func supportsImages(_ model: TeamAPIModelDirectory.Entry) -> Bool {
        // M4 官方多模态能力。明确声明仅文本的中转渠道优先。
        if model.family.split(separator: "/").last == "minimax-m4" {
            return model.inputs?.contains("image") ?? true
        }
        switch self {
        case .juapi: return model.inputs?.contains("image") == true || TeamJuAPISettings.imageModels.contains(model.id) ||
            ["gpt-6.2-sol", "gpt-6.2-astra"].contains(model.id)
        case .deepseek: return model.inputs?.contains("image") == true
        case .nowcoding:
            return model.inputs?.contains("image") ?? (model.id == "qwen3.8-27b")
        default: return model.inputs?.contains("image") == true
        }
    }
}

// JuAPI 的搜索和媒体接口以供应商文档为准。目录的 openai 标签也用于图片和审核模型。
enum TeamAPIInterface: String, CaseIterable {
    case chat, responses, messages, gemini, image, imageEdit, video, videoStatus, search, fetch
    case embedding, rerank, speech, transcription, translation, moderation

    var path: String {
        switch self {
        case .chat: return "/v1/chat/completions"
        case .responses: return "/v1/responses"
        case .messages: return "/v1/messages"
        case .gemini: return "/v1beta/models/{model}:generateContent"
        case .image: return "/v1/images/generations"
        case .imageEdit: return "/v1/images/edits"
        case .video, .videoStatus: return "/v1/video/generations"
        case .search: return "/v1/tools/search"
        case .fetch: return "/v1/tools/fetch"
        case .embedding: return "/v1/embeddings"
        case .rerank: return "/v1/rerank"
        case .speech: return "/v1/audio/speech"
        case .transcription: return "/v1/audio/transcriptions"
        case .translation: return "/v1/audio/translations"
        case .moderation: return "/v1/moderations"
        }
    }
}

extension TeamAPIProvider {
    func interfaces(_ entry: TeamAPIModelDirectory.Entry) -> [TeamAPIInterface] {
        if self == .deepseek || self == .nowcoding { return [.chat, .responses] }
        if isCustom, entry.endpoints == ["anthropic"] { return [.messages] }
        if self == .cehwa || isCustom { return usesChat(entry) ? [.chat, .responses] : [.responses] }
        let family = entry.family, types = Set(entry.endpoints)
        if family == "deepseek-search" { return [.search] }
        if family == "deepseek-fetch" { return [.fetch] }
        if types.contains("openai-video") { return [.video, .videoStatus] }
        if family.contains("seedream") { return [.image] }
        if family.contains("nano-banana") { return [.image, .imageEdit, .gemini] }
        if family.contains("qwen-image-edit") { return [.imageEdit] }
        if family.hasPrefix("gpt-image") || family.hasPrefix("dall-e") { return [.image, .imageEdit] }
        if types.contains("generate") || types.contains("edit") {
            return (types.contains("generate") ? [.image] : []) + (types.contains("edit") ? [.imageEdit] : [])
        }
        let byType: [(String, TeamAPIInterface)] = [
            ("openai-response", .responses), ("anthropic", .messages), ("gemini", .gemini),
            ("image-generation", .image), ("image-edit", .imageEdit), ("embeddings", .embedding),
            ("jina-rerank", .rerank), ("rerank", .rerank), ("audio-speech", .speech),
            ("audio-transcriptions", .transcription), ("audio-translations", .translation), ("moderation", .moderation)
        ]
        var available = TeamAPIInterface.allCases.filter { kind in byType.contains { $0.1 == kind && types.contains($0.0) } }
        if (conversationalModel(entry.id) || family == "codex-auto-review") && (types.isEmpty || types.contains("openai")) {
            available.insert(.chat, at: 0)
        }
        if family == "deepseek-v4-pro", !available.contains(.responses) { available.append(.responses) }
        return available
    }
}

struct TeamAPIModelDirectory: Codable {
    struct Entry: Codable {
        let id: String
        let endpoints: [String]
        var owner: String?
        var name: String?
        var context: Int?
        var output: Int?
        var inputs: [String]?
        var efforts: [String]?
        var defaultEffort: String?
        var displayNameOverride: String? = nil
        var family: String {
            let lower = id.lowercased()
            return lower.hasPrefix("ft:") ? lower.split(separator: ":", maxSplits: 2).dropFirst().first.map(String.init) ?? lower : lower
        }
    }
    var at = Date()
    var base: String? = nil
    var models: [Entry]
    static func read(_ root: URL, provider: TeamAPIProvider) -> Self? {
        guard let value = (try? Data(contentsOf: provider.catalogFile(root)))
            .flatMap({ try? JSONDecoder().decode(Self.self, from: $0) }),
              let base = (try? provider.activeEndpoint(root))?.base,
              (value.base ?? provider.origin) == base else { return nil }
        return value
    }
    static func parse(_ object: [String: Any]) throws -> Self {
        guard let rows = object["data"] as? [[String: Any]] else {
            throw AppFailure(message: "模型目录暂不可读，上次目录已保留。")
        }
        var seen = Set<String>()
        let entries = rows.compactMap { row -> Entry? in
            guard let id = row["id"] as? String, id.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.:/-]{0,191}$"#, options: .regularExpression) != nil,
                  seen.insert(id).inserted else { return nil }
            let effort = row["effort"] as? [String: Any]
            return Entry(id: id, endpoints: row["supported_endpoint_types"] as? [String] ?? [],
                         owner: row["owned_by"] as? String, name: row["name"] as? String,
                         context: row["context_window"] as? Int ?? row["context_length"] as? Int,
                         output: row["max_output_tokens"] as? Int, inputs: row["input_modalities"] as? [String],
                         efforts: effort?["supported_levels"] as? [String], defaultEffort: effort?["default_level"] as? String)
        }
        guard rows.isEmpty || !entries.isEmpty else { throw AppFailure(message: "模型目录没有有效条目。") }
        return Self(models: entries)
    }
}
