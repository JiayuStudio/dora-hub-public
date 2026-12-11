import Foundation

let modelQueueRoute = "rotation/priority"
let smartModelRoute = "routing/smart"
let visionModelRoute = "assist/vision"
let openAIAutoRoute = "routing/openai-auto"
func routePrice(_ route: String, library: ProviderLibrary?, policy: BridgePolicy, root: URL) -> ModelPrice? {
    if let price = policy.priceOverrides[route] { return price }
    if route.hasPrefix("official/") { return ModelPrice(inputCNY: 0, outputCNY: 0, source: "优先使用已有官方额度 · 消耗限额") }
    let parts = route.split(separator: "/", maxSplits: 2).map(String.init)
    guard parts.count == 3, let provider = library?.providers.first(where: { $0.id == parts[1] }) else { return nil }
    if provider.subscription == true { return ModelPrice(inputCNY: 0, outputCNY: 0, source: "优先使用已有订阅 · 消耗套餐额度") }
    let verified = Date(timeIntervalSince1970: 1794096000)
    if URL(string: provider.connection.baseURL)?.host == "api.deepseek.com", Date().timeIntervalSince(verified) < 30 * 86400,
       ["deepseek-flash", "deepseek-v4-pro"].contains(parts[2]) {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let weekday = calendar.component(.weekday, from: Date()), hour = calendar.component(.hour, from: Date())
        let peak = (2...6).contains(weekday) && ((9..<12).contains(hour) || (14..<18).contains(hour))
        let scale = peak ? 2.0 : 1.0, flash = parts[2] == "deepseek-flash"
        return ModelPrice(inputCNY: (flash ? 1 : 4.5) * scale, outputCNY: (flash ? 4 : 13.5) * scale,
            source: peak ? "官方时段价上界 · 未计缓存/节假日折扣" : "官方空闲时段价 · 未计缓存", at: verified)
    }
    if let price = provider.prices?[parts[2]], Date().timeIntervalSince(price.at) < 30 * 86400 { return price }
    // Use actual billed samples, including the user's real recharge conversion.
    let file = LibraryStore(root: root).paths(provider.id).root.appendingPathComponent("costs.json")
    if provider.isJuAPI, let data = try? Data(contentsOf: file), let ledger = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let samples = ledger["efficiency"] as? [String: [String: Any]], let sample = samples[parts[2]],
       let credits = sample["credits"] as? Double, let tokens = sample["tokens"] as? Double, tokens > 0,
       let at = ledger["updatedAt"] as? Double, Date().timeIntervalSinceReferenceDate - at < 30 * 86400 {
        let rate = credits * 480 / 15000 / tokens * 1_000_000
        return ModelPrice(inputCNY: rate, outputCNY: rate, source: "近期开票样本 · ¥480/15000", at: Date(timeIntervalSinceReferenceDate: at))
    }
    return nil
}

struct SmartRoutingSettings: Codable {
    var hideLegacy: Bool? = nil
    var visibleOverrides: [String: Bool]? = nil
    var visionAssistance = true
    var visionFirst = "zhipu"
    var visionOverrides: [String: Bool] = [:]
    static func read(_ root: URL) throws -> Self {
        let file = root.appendingPathComponent("smart-routing.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        guard ["zhipu", "official", "priority"].contains(value.visionFirst) else {
            throw AppFailure(message: "模型设置无法读取，请在模型面板重新保存。")
        }
        return value
    }
    func save(_ root: URL) throws { try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent("smart-routing.json")) }
}

// Capability comes from the official catalog or a verified vendor model, not a
// generic model-name suffix. User overrides cover newly added compatible models.
func nativeVision(_ route: String, library: ProviderLibrary?, catalog: [[String: Any]], settings: SmartRoutingSettings) -> Bool? {
    if let value = settings.visionOverrides[route] { return value }
    let parts = route.split(separator: "/", maxSplits: 2).map(String.init)
    guard parts.count == 3 else { return nil }
    let model = parts[2]
    if parts[0] == "official" { return (catalog.first { $0["slug"] as? String == model }?["input_modalities"] as? [String]).map { $0.contains("image") } }
    guard let provider = library?.providers.first(where: { $0.id == parts[1] }) else { return nil }
    let capabilities = provider.capabilities?[model]
    if let probe = capabilities?.bridgeProbes == nil ? capabilities?.probes["image"] : capabilities?.bridgeProbes?["image"] {
        if probe.passed { return true }
        if ["unsupported", "failed", "blocked"].contains(probe.status) { return false }
    }
    switch URL(string: provider.connection.baseURL)?.host {
    case "api.deepseek.com":
        if model == "deepseek-flash" { return true }
        if ["deepseek-v4-pro", "deepseek-chat", "deepseek-reasoner"].contains(model) { return false }
    case "open.bigmodel.cn":
        if ["glm-5.3-flash", "glm-5.3-flashx", "glm-5.3-flashx-legal", "glm-4.6v", "glm-4.6v-flash", "glm-4.6v-flashx", "glm-4.5v"].contains(model) { return true }
        if ["glm-5.3", "glm-5.2", "glm-5.1", "glm-5-turbo", "glm-4.7"].contains(model) { return false }
    case "api.openai.com":
        return (catalog.first { $0["slug"] as? String == model }?["input_modalities"] as? [String]).map { $0.contains("image") }
    default: break
    }
    return nil
}

func requestImages(_ body: [String: Any]) -> [[String: Any]] {
    let items = body["input"] as? [[String: Any]] ?? []
    return items.flatMap { item -> [[String: Any]] in
        ["content", "output"].flatMap { item[$0] as? [[String: Any]] ?? [] }
    }.filter { $0["type"] as? String == "input_image" }
}

func latestRawUserText(_ body: [String: Any]) -> String {
    if let text = body["input"] as? String { return text }
    let latest = (body["input"] as? [[String: Any]] ?? []).last { $0["role"] as? String == "user" }
    return latest?["content"] as? String ?? (latest?["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
}

func latestTaskText(_ body: [String: Any]) -> String {
    if let text = body["input"] as? String { return text }
    let text = latestRawUserText(body)
    if let marker = text.range(of: "## My request:", options: .backwards) { return String(text[marker.upperBound...]) }
    return text
}

func routingCandidates(library: ProviderLibrary?, root: URL, sharedHome: URL) throws -> [String] {
    let catalog = officialCatalog(sharedHome)
    let accounts = (try? Data(contentsOf: root.appendingPathComponent("switcher/accounts.json"))).flatMap { try? JSONDecoder().decode([SavedAccount].self, from: $0) } ?? []
    let accountSettings = OfficialRoutingSettings.read(root)
    let currentIdentity = (try? Data(contentsOf: sharedHome.appendingPathComponent("auth.json"))).flatMap { try? accountInfo($0).identity }
    var routes: [String] = []
    for account in accountSettings.ordered(accounts) where !accountSettings.excluded.contains(account.id) && (accountSettings.enabled || account.identity == currentIdentity) {
        let available = (try? Data(contentsOf: root.appendingPathComponent("official-models/\(account.id).json"))).flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        for item in catalog where item["visibility"] as? String != "hide" {
            if let model = item["slug"] as? String, model != "codex-auto-review", available == nil || available!.contains(model) {
                routes.append("official/" + account.id + "/" + model)
            }
        }
    }
    for provider in library?.providers ?? [] {
        for model in Set(provider.models + [provider.connection.model]).filter(provider.chatModel).sorted() {
            routes.append(routeModelID(provider.id, model))
        }
    }
    let pins = try ModelQueue.read(root).choices.map(\.id)
    return pins.filter(routes.contains) + routes.filter { !pins.contains($0) }
}

func visionOrder(_ candidates: [String], library: ProviderLibrary?, catalog: [[String: Any]], settings: SmartRoutingSettings) -> [String] {
    let eligible = candidates.filter { route in
        let parts = route.split(separator: "/", maxSplits: 2).map(String.init)
        if parts.count == 3, parts[0] == "api", let provider = library?.providers.first(where: { $0.id == parts[1] }), legacyModel(parts[2], among: provider.models) { return false }
        return nativeVision(route, library: library, catalog: catalog, settings: settings) == true
    }
    func score(_ route: String) -> Int {
        if settings.visionFirst == "priority" { return 0 }
        if settings.visionFirst == "official" { return route.hasPrefix("official/") ? 0 : 1 }
        let id = route.split(separator: "/", maxSplits: 2).dropFirst().first.map(String.init)
        return library?.providers.first(where: { $0.id == id })?.isZhipu == true ? 0 : route.hasPrefix("official/") ? 1 : 2
    }
    return eligible.enumerated().sorted { score($0.element) == score($1.element) ? $0.offset < $1.offset : score($0.element) < score($1.element) }.map(\.element)
}

// One ordered set drives both pinning and the explicitly selected rotation route.
struct ModelQueue: Codable {
    var choices: [FallbackChoice] = []
    var valid: Bool {
        Set(choices.map(\.id)).count == choices.count && choices.allSatisfy { item in
            let parts = item.id.split(separator: "/", maxSplits: 2)
            return parts.count == 3 && ["api", "official"].contains(String(parts[0])) &&
                parts[2] != "codex-auto-review"
        }
    }
    static func readLegacy(_ root: URL) throws -> Self {
        let file = root.appendingPathComponent("model-queue.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        guard value.valid else { throw AppFailure(message: "旧模型顺序无法读取。") }
        return value
    }
    static func read(_ root: URL) throws -> Self {
        let groups = try RotationGroups.read(root).groups
        return (groups.first { $0.id == modelQueueRoute } ?? groups.first)?.queue ?? Self()
    }
    mutating func place(_ item: FallbackChoice, before target: String? = nil) {
        guard item.id != target else { return }
        choices.removeAll { $0.id == item.id }
        choices.insert(item, at: target.flatMap { id in choices.firstIndex { $0.id == id } } ?? choices.count)
    }
}

func isRotationRoute(_ id: String) -> Bool { id.hasPrefix("rotation/") }
func isRetiredRoute(_ id: String) -> Bool { id == smartModelRoute || id == openAIAutoRoute }

struct RotationGroup: Codable, Identifiable {
    var id: String
    var name: String
    var queue = ModelQueue()
}

struct RotationGroups: Codable {
    var groups = [RotationGroup(id: modelQueueRoute, name: "默认轮换")]

    static func read(_ root: URL) throws -> Self {
        let file = root.appendingPathComponent("rotation-groups.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            return Self(groups: [RotationGroup(id: modelQueueRoute, name: "默认轮换", queue: try ModelQueue.readLegacy(root))])
        }
        let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        guard !value.groups.isEmpty, Set(value.groups.map(\.id)).count == value.groups.count,
              value.groups.allSatisfy({ isRotationRoute($0.id) && !$0.name.isEmpty && $0.queue.valid }) else {
            throw AppFailure(message: "轮换分组配置无法读取。")
        }
        return value
    }

    func save(_ root: URL) throws {
        try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent("rotation-groups.json"))
    }
}

func compactAccountName(_ name: String) -> String {
    let trimmed = name.replacingOccurrences(of: "官方", with: "").trimmingCharacters(in: .whitespaces)
    let parts = trimmed.components(separatedBy: "·").map { $0.trimmingCharacters(in: .whitespaces) }
    if let plan = parts.first(where: { $0.lowercased().contains("pro") || $0.lowercased().contains("plus") }),
       let alias = parts.last, alias != plan {
        let label: String
        if plan.contains("200") || plan.lowercased().contains("20x") { label = "Pro20x" }
        else if plan.contains("100") || plan.lowercased().contains("10x") || plan.lowercased().contains("5x") { label = "Pro10x" }
        else if plan.lowercased().contains("plus") { label = "Plus" }
        else { label = "Pro" }
        return String(alias.prefix(2)) + "-" + label
    }
    return trimmed
}

func compactProviderName(_ name: String) -> String {
    let first = name.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? name
    if first.localizedCaseInsensitiveContains("juapi") { return "juapi" }
    return first
}

func modelSortGroup(_ route: String) -> Int {
    if route.hasPrefix("official/") { return 0 }
    let model = route.split(separator: "/", maxSplits: 2).last.map(String.init)?.lowercased() ?? route.lowercased()
    if model.contains("astra") { return 1 }
    if model.contains("deepseek") { return 2 }
    if model.contains("minimax") { return 3 }
    return 4
}

struct ModelOption: Identifiable {
    var id: String
    var name: String
    var source: String
    var sourceName: String
    var model: String
    var hidden = false
    var choice: FallbackChoice { FallbackChoice(id: id, name: name) }
    func matches(_ query: String, source filter: String) -> Bool {
        guard filter.isEmpty || source == filter || (filter == "official" && source.hasPrefix("official/")) else { return false }
        let text = name + " " + sourceName + " " + model
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedCaseInsensitiveContains(String($0)) }
    }
}

// Hide only known superseded families when a direct replacement is present.
// Unknown model names and specialised services stay visible; user choices override.
func legacyModel(_ model: String, among ids: [String]) -> Bool {
    let m = model.lowercased(), pool = ids.map { $0.lowercased() }
    if m.hasPrefix("gpt-") && !m.contains("image") {
        if pool.contains(where: { $0.hasPrefix("gpt-6") }) && (m.hasPrefix("gpt-3") || m.hasPrefix("gpt-4") || m.hasPrefix("gpt-5")) { return true }
        if m.hasPrefix("gpt-6-sol"), pool.contains(where: { $0.hasPrefix("gpt-6.1-sol") && $0.hasSuffix("-fast") == m.hasSuffix("-fast") }) { return true }
    }
    for family in ["opus", "sonnet", "haiku", "fable"] {
        if m.hasPrefix("claude-" + family + "-"), let major = m.dropFirst(("claude-" + family + "-").count).first?.wholeNumberValue {
            if pool.contains(where: { $0.hasPrefix("claude-" + family + "-") && ($0.dropFirst(("claude-" + family + "-").count).first?.wholeNumberValue ?? 0) > major }) { return true }
            if m.contains("-5"), !m.contains("-5-5"), pool.contains("claude-" + family + "-5-5") { return true }
        }
    }
    if m == "claude-fable-5", pool.contains("claude-fable-5-1") { return true }
    if m == "kimi-k3", pool.contains(where: { $0.hasPrefix("kimi-k3.1-pro") }) { return true }
    if m.hasPrefix("glm-5.2"), pool.contains("glm-5.3") { return true }
    if m.hasPrefix("gemini-3."), m.contains("flash"), !m.contains("image"), !m.contains("lite") {
        if let minor = Int(m.split(separator: "-")[1].split(separator: ".").last ?? ""),
           pool.contains(where: { $0.hasPrefix("gemini-3.") && $0.contains("flash") && !$0.contains("image") && (Int($0.split(separator: "-")[1].split(separator: ".").last ?? "") ?? 0) > minor }) { return true }
    }
    return false
}

