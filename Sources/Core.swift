import Foundation
import AppKit
import CryptoKit

struct Connection: Codable, Equatable {
    var kind = "custom"
    var baseURL = ""
    var model = "gpt-6.1-sol"
    var transport: String? = nil
}

struct Provider: Codable, Identifiable {
    var id: String
    var name: String
    var connection: Connection
    var models: [String] = []
    var note = "连接尚未验证。"
    var modelsURL: String?
    var checkAt: Date? = nil
    var checkResult: String? = nil
    var subscription: Bool? = nil
    var endpointTypes: [String: [String]]? = nil
    var serviceEndpoints: [String: ServiceEndpoint]? = nil
    var catalogAt: Date? = nil
    var customModels: [String: String]? = nil
    var prices: [String: ModelPrice]? = nil
    var modelLimits: [String: ModelLimits]? = nil
    var singleThreadModels: [String]? = nil
    var capabilities: [String: ModelCapabilities]? = nil
    var isJuAPI: Bool { ["www.juapi.net", "juapi.net"].contains(URL(string: connection.baseURL)?.host ?? "") }
    func transport(_ model: String) -> String {
        if isZhipu && subscription == true { return "chat_completions" }
        guard connection.transport == "auto" else { return connection.transport ?? "responses" }
        let kinds = (endpointTypes?[model] ?? []).map { $0 == "0" && isJuAPI ? "anthropic" : $0 }
        if model.hasPrefix("claude-"), kinds.contains("anthropic") { return "anthropic" }
        if model.hasPrefix("gemini-"), kinds.contains("openai") { return "chat_completions" }
        if kinds.contains("openai-response") { return "responses" }
        if kinds.contains("openai") { return "chat_completions" }
        if kinds.contains("anthropic") { return "anthropic" }
        return "unsupported"
    }
    func chatModel(_ model: String) -> Bool {
        !model.isEmpty && conversationalModel(model) && (connection.transport != "auto" || transport(model) != "unsupported")
    }
    var isZhipu: Bool { URL(string: connection.baseURL)?.host == "open.bigmodel.cn" }
    var isMiniMax: Bool { ["api.minimax.cn", "api.minimaxi.com", "api.minimax.io"].contains(URL(string: connection.baseURL)?.host ?? "") }
    var isDirectService: Bool { URL(string: connection.baseURL)?.host == "api.deepseek.com" || ((isMiniMax || isZhipu) && subscription == true) }
    var inferenceBaseURL: String {
        isZhipu && subscription == true ? "https://open.bigmodel.cn/api/coding/paas/v4" : connection.baseURL
    }
    var billingLabel: String { subscription == true ? "订阅" : "API" }
    var consoleURL: URL? {
        if isZhipu { return URL(string: "https://bigmodel.cn/coding-plan/personal/overview") }
        if isMiniMax { return URL(string: "https://platform.minimax.cn/console/plan") }
        if URL(string: connection.baseURL)?.host == "api.ktcoding.cn" { return URL(string: "https://ktcoding.cn/quota.html") }
        return isDirectService ? URL(string: "https://platform.deepseek.com/usage") : nil
    }
    var serviceCatalog: Provider {
        if endpointTypes != nil {
            guard isJuAPI else { return self }
            var value = self
            value.endpointTypes = endpointTypes!.mapValues { Array(Set($0.map { $0 == "0" ? "anthropic" : $0 })).sorted() }
            if value.serviceEndpoints?["anthropic"] == nil { if value.serviceEndpoints == nil { value.serviceEndpoints = [:] }; value.serviceEndpoints!["anthropic"] = ServiceEndpoint(path: "/v1/messages", method: "POST") }
            return value
        }
        var value = self
        let path = URL(string: inferenceBaseURL)?.path ?? ""
        var kinds: [String: [String]] = [:], endpoints: [String: ServiceEndpoint] = [:]
        for model in Set(models + [connection.model]).filter(chatModel) {
            let transport = transport(model)
            let kind = transport == "anthropic" ? "anthropic" : transport == "chat_completions" ? "openai" : "openai-response"
            kinds[model] = [kind]
            endpoints[kind] = ServiceEndpoint(path: path + (kind == "anthropic" ? "/messages" : kind == "openai" ? "/chat/completions" : "/responses"), method: "POST")
        }
        if isZhipu && subscription == true && kinds["glm-5.3-flash"] != nil {
            let extras = ["coding-search": "/api/mcp/web_search_prime/mcp", "coding-reader": "/api/mcp/web_reader/mcp", "coding-zread": "/api/mcp/zread/mcp", "coding-vision": "/api/paas/v4/chat/completions"]
            for (kind, path) in extras { endpoints[kind] = ServiceEndpoint(path: path, method: "POST") }
            kinds["glm-5.3-flash", default: []] += extras.keys.sorted()
        }
        if URL(string: connection.baseURL)?.host == "api.deepseek.com" {
            let extras = ["deepseek-search": "/v1/tools/search", "deepseek-fetch": "/v1/tools/fetch"]
            for (kind, path) in extras { endpoints[kind] = ServiceEndpoint(path: path, method: "POST") }
            kinds[connection.model, default: []] += extras.keys.sorted()
        }
        value.models = kinds.keys.sorted(); value.endpointTypes = kinds; value.serviceEndpoints = endpoints; return value
    }

}

struct ServiceEndpoint: Codable { var path: String; var method: String }

struct NetworkPolicy: Codable {
    var strategy = "subscription"
    var providerID: String? = nil
    var searchModel: String? = nil
    static func read(_ root: URL) -> Self {
        (try? Data(contentsOf: root.appendingPathComponent("network-policy.json"))).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }
    func save(_ root: URL) throws { try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent("network-policy.json")) }
}

struct CapabilityProbe: Codable {
    var status: String
    var at: Date
    var detail: String
    var http: Int?
    var protocolName: String?
    enum CodingKeys: String, CodingKey { case status, at, detail, http; case protocolName = "protocol" }
    var passed: Bool { status == "passed" }
    var label: String {
        switch status {
        case "passed": return "实测支持"
        case "unsupported": return "接口不支持"
        case "blocked": return "通道不可用"
        case "failed": return "实测未通过"
        case "declared": return "接口声明"
        default: return "未测试"
        }
    }
}
struct ModelCapabilities: Codable {
    var probes: [String: CapabilityProbe] = [:]
    var bridgeProbes: [String: CapabilityProbe]? = nil
    var label: String {
        [("image", "图"), ("multi_image", "多图"), ("audio", "音"), ("video", "视频"), ("file", "文件"), ("tools", "工具")].map { key, title in
            let probe = bridgeProbes?[key] ?? probes[key]
            return title + (probe?.passed == true ? "✓" : probes[key]?.passed == true && bridgeProbes?[key] != nil ? "↗" : probe?.status == "unsupported" ? "×" : probe?.status == "failed" ? "!" : probe?.status == "blocked" ? "暂停" : "?")
        }.joined(separator: " ")
    }
    var detail: String {
        [("text", "对话"), ("image", "图片"), ("multi_image", "多图"), ("audio", "音频"), ("video", "视频"), ("file", "文件"), ("tools", "工具调用")].map { key, title in
            guard let probe = probes[key] else { return title + "：未测试" }
            let compatible = bridgeProbes?[key]
            return title + "：" + probe.label + " · " + (probe.protocolName ?? "") + " · " + probe.detail + (compatible.map { "；桥协议：" + $0.label + " · " + ($0.protocolName ?? "") } ?? "；桥协议未复核")
        }.joined(separator: "\n")
    }
}

struct ModelLimits: Codable {
    var context: Int?
    var output: Int?
    var source: String
    var at = Date()
    var label: String {
        func number(_ n: Int?) -> String { n.map { $0 >= 1000000 ? String(format: "%.2fM", Double($0) / 1000000) : String(format: "%.0fK", Double($0) / 1000) } ?? "未提供" }
        return "上下文 " + number(context) + " · 输出 " + number(output)
    }
}

// Vendor API specifications checked 2026-11-09. Channel metadata overrides them.
// Official account catalogs are never changed by these API-only definitions.
func vendorModelLimits(_ id: String) -> ModelLimits? {
    let model = id.lowercased().replacingOccurrences(of: "-fast", with: "")
    let openai = ["gpt-5.5", "gpt-5.6", "gpt-5.6-luna", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-6-astra", "gpt-6-luna", "gpt-6-sol", "gpt-6.1-sol", "gpt-6.1-terra"]
    if openai.contains(model) { return ModelLimits(context: 1050000, output: 128000, source: "https://developers.openai.com/api/docs/models/" + model) }
    if ["deepseek-flash", "deepseek-v4-pro"].contains(model) { return ModelLimits(context: 1048576, output: 393216, source: "https://api-docs.deepseek.com/quick_start/pricing/") }
    if ["glm-5.2", "glm-5.3", "glm-5.3-flash"].contains(model) { return ModelLimits(context: 1048576, output: 131072, source: "https://docs.bigmodel.cn/cn/guide/models/" + (model == "glm-5.3-flash" ? "vlm/" : "text/") + model) }
    let claude = ["claude-fable-5", "claude-fable-5-1", "claude-opus-4-6", "claude-opus-4-7", "claude-opus-4-8", "claude-opus-5", "claude-opus-5-5", "claude-sonnet-4-6", "claude-sonnet-5", "claude-sonnet-5-5", "claude-haiku-5-5"]
    if claude.contains(model) { return ModelLimits(context: 1000000, output: 128000, source: "https://github.com/anthropics/skills/blob/main/skills/claude-api/shared/models.md") }
    if model == "claude-haiku-4-5-20251001" { return ModelLimits(context: 200000, output: 64000, source: "https://github.com/anthropics/skills/blob/main/skills/claude-api/shared/models.md") }
    if ["gemini-3.1-pro-preview", "gemini-3.6-flash", "gemini-3.7-flash", "gemini-3.8-flash", "gemini-3.8-flash-high", "gemini-4-argon"].contains(model) {
        let base = model == "gemini-3.8-flash-high" ? "gemini-3.8-flash" : model
        return ModelLimits(context: 1048576, output: 65536, source: "https://aistudio.google.com/docs/models/" + base)
    }
    if ["qwen3.8-flash", "qwen3.8-max", "qwen3.8-max-0902"].contains(model) { return ModelLimits(context: 1000000, output: 131072, source: "https://help.aliyun.cn/zh/model-studio/" + (model == "qwen3.8-flash" ? "qwen3-8-flash" : "qwen3-8-max")) }
    if ["qwen3.8-27b", "qwen3.8-27b-2"].contains(model) { return ModelLimits(context: 524288, output: nil, source: "https://ktcoding.cn/quota.html") }
    if model == "kimi-k3" { return ModelLimits(context: 1048576, output: 1048576, source: "https://www.kimi.com/help/kimi-api/api-troubleshooting") }
    // K3.1 vendor confirms 1M context; a channel output limit is not published.
    if ["kimi-k3.1-pro", "kimi-k3.1-pro-highspeed"].contains(model) { return ModelLimits(context: 1048576, output: nil, source: "https://www.moonshot.cn/") }
    return nil
}

extension Provider {
    func limits(_ model: String) -> ModelLimits? {
        let declared = modelLimits?[model], vendor = vendorModelLimits(model)
        guard declared != nil || vendor != nil else { return nil }
        return ModelLimits(context: declared?.context ?? vendor?.context, output: declared?.output ?? vendor?.output,
            source: declared?.source ?? vendor?.source ?? "")
    }
}

struct ModelPrice: Codable {
    var inputCNY: Double
    var outputCNY: Double
    var source: String
    var at = Date()
    var estimate: Double { inputCNY * 0.75 + outputCNY * 0.25 }
}

enum BridgeModule: String, CaseIterable, Identifiable {
    case official, api, vision, services, network, quotas, usage, animation, floating, catalogSync
    var id: String { rawValue }
    var title: String {
        switch self {
        case .official: return "官方路由"; case .api: return "API 路由"
        case .vision: return "视觉辅助"; case .services: return "接口工具与技能"; case .network: return "联网工具"
        case .quotas: return "额度刷新"; case .usage: return "用量面板"; case .animation: return "传输动画"; case .floating: return "悬浮窗"; case .catalogSync: return "目录自动同步"
        }
    }
}

struct BridgePolicy: Codable {
    var modules: [String: String] = [:]
    var priceOverrides: [String: ModelPrice] = [:]
    func enabled(_ module: BridgeModule) -> Bool { (modules[module.rawValue] ?? "enabled") == "enabled" }
    static func read(_ root: URL) throws -> Self {
        let path = root.appendingPathComponent("bridge-policy.json")
        guard FileManager.default.fileExists(atPath: path.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: path))
    }
    func save(_ root: URL) throws { try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent("bridge-policy.json")) }
    func allows(_ route: String, library: ProviderLibrary?) -> Bool {
        enabled(route.hasPrefix("official/") ? .official : .api)
    }

}

struct ProviderLibrary: Codable {
    var selectedID: String
    var providers: [Provider]
}

struct LibraryStore {
    let root: URL
    init(root: URL = AppPaths().root) { self.root = root }
    var file: URL { root.appendingPathComponent("providers.json") }
    func paths(_ id: String) -> AppPaths {
        // Preserve an existing 0.1.0 workspace during migration.
        AppPaths(root: id == "legacy" ? root : root.appendingPathComponent("profiles/\(id)", isDirectory: true))
    }
    func load() throws -> ProviderLibrary {
        if FileManager.default.fileExists(atPath: file.path) {
            let library = try JSONDecoder().decode(ProviderLibrary.self, from: Data(contentsOf: file))
            guard !library.providers.isEmpty,
                  Set(library.providers.map(\.id)).count == library.providers.count,
                  library.providers.contains(where: { $0.id == library.selectedID }),
                  library.providers.allSatisfy({ $0.id.range(of: "^[a-zA-Z0-9_-]+$", options: .regularExpression) != nil }) else {
                throw AppFailure(message: "服务列表格式无效。现有配置和密钥已保留。")
            }
            return library
        }
        let oldPaths = AppPaths(root: root)
        if let data = try? Data(contentsOf: oldPaths.connection), let old = try? JSONDecoder().decode(Connection.self, from: data) {
            if let available = try? validated(old) {
                return ProviderLibrary(selectedID: "legacy", providers: [Provider(id: "legacy", name: "原有连接", connection: available)])
            }
        }
        return ProviderLibrary(selectedID: "", providers: [])
    }
    func save(_ library: ProviderLibrary) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try privateWrite(JSONEncoder().encode(library), to: file)
    }
}

struct AppFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct AppPaths {
    let root: URL
    init(root: URL? = nil) {
        self.root = root ?? PublicEdition.library
    }
    var engine: URL { root.appendingPathComponent("engine", isDirectory: true) }
    var desktop: URL { root.appendingPathComponent("desktop", isDirectory: true) }
    var running: URL { root.appendingPathComponent("running.json") }
    var connection: URL { root.appendingPathComponent("connection.json") }
    var secret: URL { root.appendingPathComponent("api-key") }
    var marker: URL { root.appendingPathComponent("runtime-source.json") }
    var catalog: URL { engine.appendingPathComponent("model-catalog.json") }
    var bridgeToken: URL { root.appendingPathComponent("bridge-token") }
    func prepare() throws {
        for dir in [root, engine, desktop] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
    }
}

@discardableResult
func run(_ executable: String, _ arguments: [String]) throws -> String {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = arguments
    p.standardOutput = pipe
    p.standardError = pipe
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else {
        throw AppFailure(message: "操作未完成（\(URL(fileURLWithPath: executable).lastPathComponent)，退出码 \(p.terminationStatus)）。现有版本已保留。")
    }
    return String(data: data, encoding: .utf8) ?? ""
}

func privateWrite(_ data: Data, to url: URL) throws {
    try data.write(to: url, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
}

func isRetiredOpenAIAPIHost(_ host: String) -> Bool {
    host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == "api.openai.com"
}

func validated(_ input: Connection) throws -> Connection {
    var c = input
    c.model = c.model.trimmingCharacters(in: .whitespacesAndNewlines)
    c.baseURL = c.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    while c.baseURL.hasSuffix("/") { c.baseURL.removeLast() }
    guard ["openai", "custom"].contains(c.kind), !c.model.isEmpty,
          [nil, "auto", "responses", "chat_completions", "anthropic"].contains(c.transport),
          !c.model.contains(where: { $0.isNewline }) else {
        throw AppFailure(message: "请填写服务类型和模型 ID。")
    }
    guard let url = URLComponents(string: c.baseURL), let host = url.host,
          url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
          url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "localhost", "::1"].contains(host)) else {
        throw AppFailure(message: "API 地址须为 HTTPS；本机服务可使用 HTTP。请填写渠道提供的基础地址。")
    }
    guard !isRetiredOpenAIAPIHost(host), c.kind != "openai" || host == "api.ktcoding.cn" else {
        throw AppFailure(message: "OpenAI API 渠道已移除。ChatGPT 订阅请通过官方账号选择。")
    }
    c.kind = "custom"
    return c
}

func tomlString(_ value: String) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    let data = try! encoder.encode(value)
    return String(data: data, encoding: .utf8)!
}

func configuration(_ c: Connection, existing: String = "", catalogPath: String? = nil) -> String {
    let start = "# BEGIN CODEX_API_MANAGED"
    let end = "# END CODEX_API_MANAGED"
    var rest = existing
    while let a = rest.range(of: start), let b = rest.range(of: end, range: a.upperBound..<rest.endIndex) {
        rest.removeSubrange(a.lowerBound..<b.upperBound)
    }
    let settings = """
    \(start)
    model = \(tomlString(c.model))
    model_provider = \(tomlString(c.kind == "openai" ? "openai" : "codex_api"))
    cli_auth_credentials_store = "file"
    forced_login_method = "api"
    web_search = "disabled"
    \(catalogPath.map { "model_catalog_json = \(tomlString($0))" } ?? "")
    \(end)

    """
    let provider = c.kind == "custom" ? """

    \(start)
    [model_providers.codex_api]
    name = "Codex API"
    base_url = \(tomlString(c.baseURL))
    wire_api = "responses"
    env_key = "CODEX_API_PROVIDER_KEY"
    requires_openai_auth = false
    supports_websockets = false
    \(end)
    """ : ""
    return settings + rest.trimmingCharacters(in: .whitespacesAndNewlines) + "\n" + provider + "\n"
}

// The desktop and CLI use different cache names. Prefer the freshest valid server
// snapshot, preserving the official model schema, tool mode and instructions.
func officialCatalog(_ sharedHome: URL, excludingTeamCache: Bool = false) -> [[String: Any]] {
    let fm = FileManager.default
    let dates = ISO8601DateFormatter()
    dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    var newest = Date.distantPast
    var selected: [[String: Any]] = []
    for name in TeamLiveModelCatalog.cacheNames {
        let file = sharedHome.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !excludingTeamCache || !TeamLiveModelCatalog.isTeamCache(object) else { continue }
        let rows = (object["models"] as? [[String: Any]] ?? []).filter {
            guard let id = $0["slug"] as? String else { return false }
            return !id.hasPrefix("api/") && !id.hasPrefix("official/") && !id.hasPrefix("rotation/") &&
                !["routing/smart", "routing/openai-auto", "assist/vision"].contains(id)
        }
        guard !rows.isEmpty else { continue }
        let modified = (try? fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast
        let fetched = (object["fetched_at"] as? String).flatMap { dates.date(from: $0) ?? ISO8601DateFormatter().date(from: $0) } ?? modified
        if fetched > newest { newest = fetched; selected = rows }
    }
    return selected
}

func modelCatalog(_ c: Connection, template: [String: Any]? = nil) throws -> Data {
    let home = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
        ?? PublicEdition.codex
    let cached = officialCatalog(home)
    let exact = cached.first { $0["slug"] as? String == c.model }
    let model = apiModelDefinition(c, exact: exact, template: template ?? cached.first { $0["visibility"] as? String != "hide" })
    return try JSONSerialization.data(withJSONObject: ["models": [model]])
}

func apiModelDefinition(_ c: Connection, exact: [String: Any]?, template: [String: Any]?) -> [String: Any] {
    // Codex owns instructions, tool policy and input capabilities. Unknown provider
    // context limits are left unspecified rather than inventing a 32K ceiling.
    var model: [String: Any] = exact ?? template ?? [
        "shell_type": "shell_command", "visibility": "list", "supported_in_api": true, "priority": 0,
        "base_instructions": "You are a coding assistant. Use the supplied tools when needed.",
        "supports_reasoning_summaries": true, "default_reasoning_summary": "none", "support_verbosity": false,
        "truncation_policy": ["mode": "tokens", "limit": 10000],
        "supports_parallel_tool_calls": true, "experimental_supported_tools": [],
        "prefer_websockets": false, "apply_patch_tool_type": "freeform", "web_search_tool_type": "text",
        "supports_image_detail_original": true, "use_responses_lite": false,
        "input_modalities": ["text", "image"], "effective_context_window_percent": 95
    ]
    if exact == nil {
        for key in ["context_window", "max_context_window", "auto_compact_token_limit", "comp_hash"] { model.removeValue(forKey: key) }
        // Do not clamp an effort selected by Codex or the user at the transport.
        model["supported_reasoning_levels"] = ["none", "minimal", "low", "medium", "high", "xhigh", "max"].map { ["effort": $0, "description": $0] }
    }
    if URL(string: c.baseURL)?.host == "api.deepseek.com", ["deepseek-flash", "deepseek-v4-pro"].contains(c.model) {
        // Verified vendor Codex catalog; preserve Codex's instructions and review policy.
        model["tool_mode"] = NSNull(); model["use_responses_lite"] = false
        model["context_window"] = 1048576; model["max_context_window"] = 1048576
        model["supports_search_tool"] = false
        model["supports_experimental_context"] = false
        model["supports_reasoning_summary_parameter"] = false
        model["default_reasoning_summary"] = "none"
        model["default_reasoning_level"] = "high"
        model["supported_reasoning_levels"] = ["low", "high", "max"].map { ["effort": $0, "description": $0] }
        model["input_modalities"] = c.model == "deepseek-flash" ? ["text", "image"] : ["text"]
        model["supports_image_detail_original"] = c.model == "deepseek-flash"
    }
    if URL(string: c.baseURL)?.host == "open.bigmodel.cn", ["glm-5.3", "glm-5.3-flash"].contains(c.model) {
        model["tool_mode"] = NSNull(); model["use_responses_lite"] = false
        model["context_window"] = 1048576; model["max_context_window"] = 1048576
        model["supports_search_tool"] = false
        model["supports_experimental_context"] = false
        model["supports_reasoning_summary_parameter"] = false
        model["default_reasoning_summary"] = "none"
        model["default_reasoning_level"] = "high"
        model["supported_reasoning_levels"] = ["low", "high", "max"].map { ["effort": $0, "description": $0] }
        model["input_modalities"] = c.model == "glm-5.3-flash" ? ["text", "image"] : ["text"]
        model["supports_image_detail_original"] = false
    }
    if let limits = vendorModelLimits(c.model), let context = limits.context {
        model["context_window"] = context; model["max_context_window"] = context
        model.removeValue(forKey: "auto_compact_token_limit")
    }
    model["slug"] = c.model; model["display_name"] = c.model
    model["description"] = "当前 API 服务的模型；供应商实际能力以服务返回为准。"
    model["visibility"] = "list"
    for key in ["available_access_programs", "availability_nux", "upgrade"] { model.removeValue(forKey: key) }
    return model
}

func saveConnection(_ input: Connection, key: String, paths: AppPaths) throws {
    let c = try validated(input)
    guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !key.contains(where: { $0.isNewline }) else {
        throw AppFailure(message: "请在本机输入 API Key，或导入包含密钥的 JSON 配置。")
    }
    try paths.prepare()
    try privateWrite(JSONEncoder().encode(c), to: paths.connection)
    try privateWrite(Data(key.utf8), to: paths.secret)
    try privateWrite(modelCatalog(c), to: paths.catalog)
}

func importedProviders(_ data: Data) throws -> [(String, Connection, String?)] {
    let object = try JSONSerialization.jsonObject(with: data)
    let items: [Any]
    if let list = object as? [Any] { items = list }
    else if let envelope = object as? [String: Any], let list = envelope["providers"] as? [Any] { items = list }
    else { items = [object] }
    guard !items.isEmpty else { throw AppFailure(message: "导入列表为空。") }
    return try items.map { item in
        let raw = try JSONSerialization.data(withJSONObject: item)
        let (connection, key) = try importedConnection(raw)
        let name = (item as? [String: Any])?["name"] as? String ?? URL(string: connection.baseURL)?.host ?? "API"
        return (name, connection, key)
    }
}

func importedConnection(_ data: Data) throws -> (Connection, String?) {
    guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw AppFailure(message: "配置必须是 JSON 对象。")
    }
    let base = (object["base_url"] ?? object["baseURL"] ?? object["OPENAI_BASE_URL"]) as? String ?? ""
    let model = object["model"] as? String ?? "gpt-6.1-sol"
    let kind = object["kind"] as? String ?? (base.hasPrefix("https://api.openai.com/") ? "openai" : "custom")
    let key = (object["api_key"] ?? object["apiKey"] ?? object["OPENAI_API_KEY"]) as? String
    return (try validated(Connection(kind: kind, baseURL: base, model: model, transport: object["transport"] as? String)), key)
}

func sourceApp() throws -> URL {
    for path in ["/Applications/ChatGPT.app", "/Applications/Codex.app"] {
        let url = URL(fileURLWithPath: path)
        if Bundle(url: url)?.bundleIdentifier == "com.openai.codex" { return url }
    }
    throw AppFailure(message: "未找到官方 Codex / ChatGPT 应用。请先将官方版安装到应用程序目录。")
}

func version(_ app: URL) -> String {
    let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
    return "\(info?["CFBundleShortVersionString"] ?? "未知") (\(info?["CFBundleVersion"] ?? "未知"))"
}

func sourceIdentity(_ app: URL) throws -> [String: String] {
    let plist = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
    let hash = SHA256.hash(data: plist).map { String(format: "%02x", $0) }.joined()
    return ["version": version(app), "info_sha256": hash, "adapter": "5-official-profile"]
}

func localGateway(_ text: String) -> String? {
    let pattern = #"(?m)^\s*openai_base_url\s*=\s*["'](http://127\.0\.0\.1:[0-9]+/v1)["']"#
    guard let regex = try? NSRegularExpression(pattern: pattern),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let range = Range(match.range(at: 1), in: text) else { return nil }
    return String(text[range])
}

// 只读取 argv。进程环境可能含登录信息，不能输出或用于识别窗口。
func desktopArguments(of app: NSRunningApplication) -> [String]? {
    var mib = [CTL_KERN, KERN_PROCARGS2, app.processIdentifier]
    var size = 0
    guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 4 else { return nil }
    var data = [UInt8](repeating: 0, count: size)
    let result = data.withUnsafeMutableBytes { bytes in
        sysctl(&mib, u_int(mib.count), bytes.baseAddress, &size, nil, 0)
    }
    guard result == 0, size > 4 else { return nil }
    let count = data.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
    guard count > 0, let pathEnd = data[4..<size].firstIndex(of: 0) else { return nil }
    var cursor = pathEnd + 1
    while cursor < size && data[cursor] == 0 { cursor += 1 }
    var arguments: [String] = []
    for _ in 0..<count {
        guard cursor < size, let end = data[cursor..<size].firstIndex(of: 0) else { return nil }
        arguments.append(String(decoding: data[cursor..<end], as: UTF8.self))
        cursor = end + 1
    }
    return arguments
}

func runtimeIsRunning(_ paths: AppPaths) -> NSRunningApplication? {
    guard let data = try? Data(contentsOf: paths.running),
          let record = try? JSONDecoder().decode([String: Double].self, from: data),
          let pid = record["pid"], let date = record["launchDate"],
          let app = NSRunningApplication(processIdentifier: pid_t(pid)),
          app.bundleIdentifier == "com.openai.codex", !app.isTerminated,
          desktopArguments(of: app)?.contains("--user-data-dir=" + PublicEdition.desktop.path) == true,
          abs((app.launchDate?.timeIntervalSince1970 ?? 0) - date) < 1 else { return nil }
    return app
}

func syncRuntime(paths: AppPaths) throws -> String {
    try paths.prepare()
    let source = try sourceApp(), identity = try sourceIdentity(source)
    let old = (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: paths.marker))) ?? [:]
    if runtimeIsRunning(paths) != nil && old != identity {
        throw AppFailure(message: "已检测到官方新版。请保存并退出 API 工作窗口，然后重新启动。")
    }
    _ = try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", source.path])
    try privateWrite(JSONEncoder().encode(identity), to: paths.marker)
    return "已与本机官方版一致：\(identity["version"]!)。官方版更新后，下次启动自动使用新版。"
}


struct SavedAccount: Codable, Identifiable {
    var id: String
    var name: String
    var identity: String
}

func jwtClaims(_ token: String) -> [String: Any] {
    let parts = token.split(separator: ".")
    guard parts.count > 1 else { return [:] }
    var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
    guard let data = Data(base64Encoded: payload) else { return [:] }
    return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
}

func accountInfo(_ data: Data) throws -> (workspace: String, identity: String) {
    guard let auth = try JSONSerialization.jsonObject(with: data) as? [String: Any],
          auth["auth_mode"] as? String == "chatgpt",
          let tokens = auth["tokens"] as? [String: Any],
          let workspace = tokens["account_id"] as? String, !workspace.isEmpty,
          let access = tokens["access_token"] as? String, !access.isEmpty,
          let id = tokens["id_token"] as? String else {
        throw AppFailure(message: "没有可保存的官方登录。请先登录官方账号，或通过“添加账号”完成登录。")
    }
    let subject = jwtClaims(id)["sub"] as? String ?? ""
    let digest = SHA256.hash(data: Data((workspace + "|" + subject).utf8)).map { String(format: "%02x", $0) }.joined()
    return (workspace, digest)
}


func conversationalModel(_ model: String) -> Bool {
    let lower = model.lowercased()
    return !["image", "nano-banana", "seedream", "seedance", "video", "tts", "whisper", "embedding", "moderation", "sora", "dall-e", "flux", "stable-diffusion", "music", "recraft", "bria-", "ideogram", "kokoro", "luma", "runway", "veo", "qwen-image", "qwen-edit", "minimax-h", "hailuo", "rerank", "speech", "voice", "audio", "suno", "clip", "bge-", "wan2", "wan-", "codex-auto-review", "deepseek-search", "deepseek-fetch"].contains { lower.contains($0) }
}

