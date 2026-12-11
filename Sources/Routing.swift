import Foundation

struct ModelRoute: Codable {
    var providerID: String
    var model: String
}

func routeModelID(_ providerID: String, _ model: String) -> String {
    "api/" + providerID + "/" + model
}

func officialRoute(_ value: String) throws -> (account: String, model: String)? {
    guard value.hasPrefix("official/") else { return nil }
    let parts = value.split(separator: "/", maxSplits: 2).map(String.init)
    guard parts.count == 3, !parts[1].isEmpty, !parts[2].isEmpty, parts[2] != "codex-auto-review" else { throw AppFailure(message: "官方模型选择无效，请重新选择。") }
    return (parts[1], parts[2])
}



let officialMultiProfile = "official-multi"
let officialAutoPrefix = "official/auto/"
func isOfficialAutoRoute(_ id: String) -> Bool { id.hasPrefix(officialAutoPrefix) }

func knownOfficialModels(_ root: URL, account: String) -> [String]? {
    let snapshot = officialCatalog(root.appendingPathComponent("official-catalogs/" + account))
    if !snapshot.isEmpty { return snapshot.compactMap { $0["slug"] as? String } }
    return (try? Data(contentsOf: root.appendingPathComponent("official-models/" + account + ".json")))
        .flatMap { try? JSONDecoder().decode([String].self, from: $0) }
}

func teamNativeModels(_ home: URL, root: URL) -> [[String: Any]] {
    var rows = teamSharedOfficialModels(home, root: root)
    var known = Set(rows.compactMap { $0["slug"] as? String })
    for owner in teamAccounts(root) {
        for row in officialCatalog(root.appendingPathComponent("official-catalogs/" + owner.id)) {
            if let slug = row["slug"] as? String, known.insert(slug).inserted { rows.append(row) }
        }
    }
    return rows
}

private func teamSharedOfficialModels(_ home: URL, root: URL) -> [[String: Any]] {
    let native = officialCatalog(home, excludingTeamCache: true)
    if !native.isEmpty { return native }
    let saved = officialCatalog(TeamLiveModelCatalog.nativeFallback(root))
    return saved.isEmpty ? officialCatalog(home) : saved
}

func mainOfficialModels(_ home: URL, root: URL, account: String?) -> [[String: Any]] {
    let known = account.flatMap { knownOfficialModels(root, account: $0) }
    let accountHome = account.map { root.appendingPathComponent("official-catalogs/" + $0) }
    let individual = accountHome.map { officialCatalog($0) } ?? []
    let source = individual.isEmpty ? teamSharedOfficialModels(home, root: root) : individual
    return source.filter { model in
        guard let id = model["slug"] as? String else { return false }
        return id == "codex-auto-review" || known?.contains(id) != false
    }
}

func isVisibleTeamModel(_ model: [String: Any]) -> Bool {
    guard model["visibility"] as? String != "hide",
          let id = model["slug"] as? String, !id.isEmpty, id != "codex-auto-review" else { return false }
    if id.hasPrefix("gpt-"), let major = Int(id.dropFirst(4).prefix(while: \.isNumber)) {
        return major >= 6
    }
    // New official naming families are accepted from Codex's catalog without a release-specific allowlist.
    return true
}


func teamRegisteredAccounts(_ root: URL) -> [SavedAccount] {
    (try? Data(contentsOf: root.appendingPathComponent("switcher/accounts.json")))
        .flatMap { try? JSONDecoder().decode([SavedAccount].self, from: $0) } ?? []
}

func teamAccounts(_ root: URL) -> [SavedAccount] {
    OfficialRoutingSettings.read(root).ordered(teamRegisteredAccounts(root))
}

func teamPrimaryAccountID(_ root: URL) -> String? {
    let file = root.appendingPathComponent("switcher/active.json")
    guard let data = try? Data(contentsOf: file),
          let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    return value["accountID"] as? String
}

func teamPlanLabel(_ account: SavedAccount, planType: String?, primaryAccount: String? = nil) -> String {
    if account.id == primaryAccount { return "主账号" }
    let plan = account.name.components(separatedBy: "·").first?.lowercased() ?? ""
    if plan.contains("pro") && (plan.contains("200") || plan.contains("20x")) { return "Pro20x" }
    if plan.contains("pro") && (plan.contains("100") || plan.contains("10x") || plan.contains("5x")) { return "Pro10x" }
    let label = planType?.lowercased() ?? plan
    if label == "prolite" { return "Pro10x" }
    if label.contains("plus") { return "Plus" }
    if label.contains("pro") { return "Pro" }
    if label == "team" || label == "business" { return "Business" }
    if label == "enterprise" { return "Enterprise" }
    if label == "free" { return "Free" }
    return compactAccountName(account.name)
}

func teamAccountLabel(_ account: SavedAccount, index: Int, planType: String?, primaryAccount: String? = nil) -> String {
    if account.id == primaryAccount { return "主账号" }
    return "\(index + 1)·" + teamPlanLabel(account, planType: planType)
}

func teamFixedAccountLabel(_ account: SavedAccount, index: Int, primaryAccount: String? = nil) -> String {
    if account.id == primaryAccount { return "主账号" }
    let plan = teamPlanLabel(account, planType: nil)
    return plan.lowercased().hasPrefix("pro")
        ? "Pro\(index + 1) · " + plan
        : teamAccountLabel(account, index: index, planType: nil)
}

func teamShortModelName(_ base: [String: Any], slug: String) -> String {
    let name = base["display_name"] as? String ?? slug
    if name.lowercased().hasPrefix("gpt-") {
        return String(name.dropFirst(4)).split(separator: "-").map { part in
            part.first.map { $0.uppercased() + part.dropFirst() } ?? ""
        }.joined(separator: " ")
    }
    return name
}

func makeOfficialMultiCatalog(_ home: URL, root: URL, account: String?) throws -> Data {
    let accounts = teamAccounts(root)
    let native = teamNativeModels(home, root: root)
    let main = mainOfficialModels(home, root: root, account: account)
    let routing = OfficialRoutingSettings.read(root)
    let excluded = routing.excluded
    let primary = main.filter(isVisibleTeamModel)
    let pinned = try TeamModelOrder.read(root).pinned
    let pinnedRoutes = Set(pinned)
    var fixedEntries = primary, autoEntries = [[String: Any]](), hiddenEntries = [[String: Any]]()
    func presentation(_ model: inout [String: Any]) {
        model["available_access_programs"] = nil; model["availability_nux"] = nil; model["upgrade"] = nil
    }
    for owner in accounts {
        let file = root.appendingPathComponent("quota-" + owner.identity + ".json")
        let quota = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(OfficialQuotaSnapshot.self, from: $0) }
        let badge = teamPlanLabel(owner, planType: quota?.limits.planType, primaryAccount: account)
        for base in mainOfficialModels(home, root: root, account: owner.id) {
            guard let slug = base["slug"] as? String, isVisibleTeamModel(base) else { continue }
            var model = base
            let route = "official/" + owner.id + "/" + slug
            model["slug"] = route
            let name = base["display_name"] as? String ?? slug
            presentation(&model)
            if owner.id == account && !pinnedRoutes.contains(route) {
                model["display_name"] = name
                model["visibility"] = "hide"
                hiddenEntries.append(model)
            } else {
                model["display_name"] = badge + "·" + name
                model["description"] = "固定使用这个官方账号。"
                fixedEntries.append(model)
            }
        }
    }
    let autos = accounts.filter { !excluded.contains($0.id) }
    let eligible = Set(autos.flatMap { mainOfficialModels(home, root: root, account: $0.id).compactMap { $0["slug"] as? String } })
    let mainSlugs = Set(main.compactMap { $0["slug"] as? String })
    for base in native {
        guard let slug = base["slug"] as? String else { continue }
        let visible = isVisibleTeamModel(base)
        if mainSlugs.contains(slug), !visible {
            var original = base
            original["visibility"] = "hide"
            hiddenEntries.append(original)
        }
        // Earlier Auto and fixed IDs stay resolvable when continuing old chats.
        if slug != "codex-auto-review", base["visibility"] as? String != "hide", eligible.contains(slug) || mainSlugs.contains(slug) {
            var auto = base
            auto["slug"] = officialAutoPrefix + slug
            auto["display_name"] = "Auto · " + (base["display_name"] as? String ?? slug)
            auto["description"] = "用同一个模型，按官方账号顺序轮换。"
            presentation(&auto)
            if routing.enabled && visible && eligible.contains(slug) { autoEntries.append(auto) }
            else { auto["visibility"] = "hide"; hiddenEntries.append(auto) }
        }
    }
    let template = native.first(where: isVisibleTeamModel)
    let bySlug = Dictionary(native.compactMap { row in (row["slug"] as? String).map { ($0, row) } },
                            uniquingKeysWith: { first, _ in first })
    let selection = TeamAPIModelSelection.read(root)
    let apiProviders = TeamAPIProvider.providers(root)
    let apiEntries = apiProviders.flatMap { provider in
        provider.entries(root).map { entry -> [String: Any] in
            let exact = bySlug[entry.id]
            let chat = provider.usesChat(entry)
            let stepPlan = provider.stepPlan(root)
            let connection = Connection(kind: "custom", baseURL: (try? provider.activeEndpoint(root))?.base ?? provider.origin, model: entry.id,
                                        transport: chat ? "chat_completions" : "responses")
            var model = apiModelDefinition(connection, exact: exact, template: template)
            model["slug"] = provider.route(entry.id)
            let channelLabel = stepPlan ? "Step Plan" : provider == .juapi ? "Juapi" : provider.displayName(root)
            model["display_name"] = entry.displayNameOverride ?? (channelLabel + "·" +
                (stepPlan ? entry.name ?? entry.id : exact?["display_name"] as? String ?? entry.name ?? entry.id))
            model["input_modalities"] = provider.supportsImages(entry) ? ["text", "image"] : ["text"]
            let directM4 = provider.directMiniMaxM4(entry, root: root)
            if stepPlan || directM4 { model["supports_image_detail_original"] = false }
            model["use_responses_lite"] = false
            model["prefer_websockets"] = false
            model["tool_mode"] = NSNull()
            model["supports_search_tool"] = chat
            model["supports_experimental_context"] = false
            model["experimental_supported_tools"] = []
            model["supports_reasoning_summary_parameter"] = false
            model["default_reasoning_summary"] = "none"
            // 外部渠道使用请求级 reasoning.effort，不声明原生 configuration_update 支持。
            model["supports_reasoning_effort_updates"] = false
            model["comp_hash"] = nil
            model["supported_in_api"] = true
            model["description"] = "固定使用 \(provider.displayName(root))。"
            if let context = entry.context, context > 0 {
                model["context_window"] = context
                model["max_context_window"] = context
                model["auto_compact_token_limit"] = nil
            }
            if let efforts = entry.efforts, !efforts.isEmpty {
                let supported = efforts.filter { ["minimal", "low", "medium", "high", "xhigh", "max"].contains($0) }
                let levels = stepPlan || directM4 ? supported : ["none"] + supported
                model["supported_reasoning_levels"] = levels.map { ["effort": $0, "description": $0] }
                model["default_reasoning_level"] = entry.defaultEffort.flatMap { levels.contains($0) ? $0 : nil } ?? levels[0]
            } else if provider == .nowcoding || (exact == nil && chat) {
                model["supported_reasoning_levels"] = [["effort": "none", "description": "使用渠道默认设置"]]
                model["default_reasoning_level"] = "none"
            }
            presentation(&model)
            if !selection.shows(entry.id, for: provider) { model["visibility"] = "hide" }
            return model
        }
    }
    let stepProviders = apiProviders.filter { $0.stepPlan(root) }
    let stepProvider = stepProviders.count == 1 ? stepProviders.first : nil
    let workCatalog = apiEntries + fixedEntries + hiddenEntries
    let reviewEntries = ReviewModelProfile.all(root).map {
        $0.catalogEntry(template: template, primaryAccount: account, available: workCatalog, stepProvider: stepProvider)
    }
    let localEntries = SignalLocalCatalog.entries(root: root, template: template)
    let listed = fixedEntries + reviewEntries + localEntries + apiEntries + autoEntries
    let visibleByID = Dictionary(listed.filter { $0["visibility"] as? String == "list" }.compactMap { row in
        (row["slug"] as? String).map { ($0, row) }
    }, uniquingKeysWith: { first, _ in first })
    // Codex 从目录首项推定默认模型。主账号首项固定在置顶项前，排序不会切换请求线路。
    let defaultEntry = primary.first
    let defaultID = defaultEntry?["slug"] as? String
    let first = (defaultEntry.map { [$0] } ?? []) + pinned.filter { $0 != defaultID }.compactMap { visibleByID[$0] }
    let pinnedIDs = Set(first.compactMap { $0["slug"] as? String })
    var entries = first + listed.filter { row in
        guard let id = row["slug"] as? String else { return true }
        return !pinnedIDs.contains(id)
    } + hiddenEntries
    for i in entries.indices { entries[i]["priority"] = i }
    return try JSONSerialization.data(withJSONObject: ["models": entries], options: [.sortedKeys])
}

func makeRoutingCatalog(library: ProviderLibrary, selected: Provider?, sharedHome: URL, root: URL) throws -> Data {
    let cached = officialCatalog(sharedHome)
    let queue = try ModelQueue.read(root)
    let smart = try SmartRoutingSettings.read(root)
    let candidates = try routingCandidates(library: library, root: root, sharedHome: sharedHome)
    let assistants = visionOrder(candidates, library: library, catalog: cached, settings: smart)
    let recent = (try? JSONDecoder().decode([String: Date].self, from: Data(contentsOf: root.appendingPathComponent("recent-models.json")))) ?? [:]
    var definitions: [[String: Any]] = []
    let accounts = (try? Data(contentsOf: root.appendingPathComponent("switcher/accounts.json"))).flatMap { try? JSONDecoder().decode([SavedAccount].self, from: $0) } ?? []
    let currentIdentity = (try? Data(contentsOf: sharedHome.appendingPathComponent("auth.json"))).flatMap { try? accountInfo($0).identity }
    let currentAccount = accounts.first { $0.identity == currentIdentity }
    for entry in accounts.map({ ($0.id, $0.name) }) {
        let available = (try? Data(contentsOf: root.appendingPathComponent("official-models/\(entry.0).json"))).flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        for base in cached where base["visibility"] as? String != "hide" {
            guard let id = base["slug"] as? String, id != "codex-auto-review", available == nil || available!.contains(id) else { continue }
            var model = base
            model["slug"] = entry.0 == currentAccount?.id ? id : "official/\(entry.0)/\(id)"
            let label = entry.0 == "auto" ? "官方轮换" : (entry.0 == currentAccount?.id ? "主账号" : compactAccountName(entry.1))
            model["display_name"] = label + "·" + id
            model["description"] = entry.0 == "auto" ? "消耗官方订阅额度；达到限额时按账号优先顺序自动轮换，恢复后优先使用靠前账号。" : "固定使用 \(label) 的官方订阅额度，不自动换账号。模型可用性以该账号实际权限为准。"
            model["available_access_programs"] = nil; model["availability_nux"] = nil; model["upgrade"] = nil
            definitions.append(model)
        }
    }
    for provider in library.providers {
        let ids = Set(provider.models.filter(provider.chatModel) + [provider.connection.model])
        for id in ids.sorted() {
            var connection = provider.connection; connection.model = id
            let generated = try JSONSerialization.jsonObject(with: modelCatalog(connection, template: cached.first { $0["visibility"] as? String != "hide" })) as! [String: Any]
            var model = (generated["models"] as! [[String: Any]])[0]
            if let limits = provider.limits(id), let context = limits.context {
                model["context_window"] = context; model["max_context_window"] = context
                model.removeValue(forKey: "auto_compact_token_limit")
            }
            if !id.hasPrefix("gpt-") {
                model["tool_mode"] = NSNull(); model["use_responses_lite"] = false
                model["supports_search_tool"] = false; model["supports_experimental_context"] = false
                model["supports_reasoning_summary_parameter"] = false
                model["default_reasoning_summary"] = "none"
            }
            model["slug"] = routeModelID(provider.id, id)
            model["display_name"] = "\(compactProviderName(provider.name))·\(id)"
            model["description"] = "固定使用 \(provider.name) \(provider.billingLabel)。模型：\(id)。失败不会切换其他模型。"
            if provider.connection.transport == "chat_completions" { model["description"] = (model["description"] as? String ?? "") + " 支持本机工具；不提供 OpenAI 原生联网工具。" }
            if let limits = provider.limits(id) { model["description"] = (model["description"] as? String ?? "") + " " + limits.label + (provider.modelLimits?[id] == nil ? "（模型官方规格；渠道未声明上限）" : "（渠道声明）") }
            if let capability = provider.capabilities?[id] { model["description"] = (model["description"] as? String ?? "") + " " + capability.label + "。" }
            model["visibility"] = "list"
            model["include_skills_usage_instructions"] = true
            let capability = nativeVision(routeModelID(provider.id, id), library: library, catalog: cached, settings: smart)
            if smart.visionAssistance && !assistants.isEmpty && capability != true {
                model["input_modalities"] = ["text", "image"]
                model["description"] = (model["description"] as? String ?? "") + " 图片由视觉辅助模型解读后交回本模型。"
            } else if let capability { model["input_modalities"] = capability ? ["text", "image"] : ["text"] }
            model["available_access_programs"] = nil; model["availability_nux"] = nil; model["upgrade"] = nil
            definitions.append(model)
        }
    }
    func canonical(_ id: String) -> String {
        id.hasPrefix("api/") || id.hasPrefix("official/") ? id : "official/" + (currentAccount?.id ?? "current") + "/" + id
    }
    let pinned = queue.choices.map(\.id)
    definitions.sort {
        let a = $0["slug"] as! String, b = $1["slug"] as! String
        let ca = canonical(a), cb = canonical(b)
        let pa = pinned.firstIndex(of: ca) ?? Int.max, pb = pinned.firstIndex(of: cb) ?? Int.max
        if pa != pb { return pa < pb }
        let ra = modelSortGroup(ca), rb = modelSortGroup(cb)
        if ra != rb { return ra < rb }
        if ra == 0 {
            let automaticA = ca.hasPrefix("official/auto/"), automaticB = cb.hasPrefix("official/auto/")
            if automaticA != automaticB { return !automaticA }
            let astraA = ca.localizedCaseInsensitiveContains("astra"), astraB = cb.localizedCaseInsensitiveContains("astra")
            if astraA != astraB { return astraA }
        }
        let recentA = recent[ca] ?? recent[a] ?? .distantPast, recentB = recent[cb] ?? recent[b] ?? .distantPast
        if recentA != recentB { return recentA > recentB }
        return ($0["display_name"] as! String).localizedStandardCompare($1["display_name"] as! String) == .orderedAscending
    }
    if var automatic = cached.first(where: { $0["visibility"] as? String != "hide" }) ?? definitions.first {
        // A routing alias may select a non-OpenAI API. Advertise the shared
        // client tool protocol so that failover never inherits hosted tool_search.
        automatic["tool_mode"] = NSNull(); automatic["use_responses_lite"] = false
        automatic["supports_search_tool"] = false; automatic["supports_experimental_context"] = false
        automatic["supports_reasoning_summary_parameter"] = false
        automatic["default_reasoning_summary"] = "none"
        automatic["description"] = "按分组顺序轮换。恢复后从下轮开始优先使用。"
        automatic["visibility"] = "list"
        automatic["available_access_programs"] = nil; automatic["availability_nux"] = nil; automatic["upgrade"] = nil
        automatic["comp_hash"] = nil
        let groups = try RotationGroups.read(root).groups
        definitions.insert(contentsOf: groups.map { group in
            var entry = automatic
            entry["slug"] = group.id; entry["display_name"] = group.name
            return entry
        }, at: 0)
    }
    for i in definitions.indices { definitions[i]["priority"] = i }
    if smart.hideLegacy != false {
        for i in definitions.indices {
            guard let id = definitions[i]["slug"] as? String, !isRotationRoute(id) else { continue }
            let canonicalID = canonical(id)
            if let visible = smart.visibleOverrides?[canonicalID] { definitions[i]["visibility"] = visible ? "list" : "hide"; continue }
            let parts = canonicalID.split(separator: "/", maxSplits: 2).map(String.init)
            guard parts.count == 3 else { continue }
            let siblings = parts[0] == "api" ? library.providers.first { $0.id == parts[1] }?.models ?? [] : cached.compactMap { $0["slug"] as? String }
            if legacyModel(parts[2], among: siblings) { definitions[i]["visibility"] = "hide" }
        }
    }
    // Preserve existing official chat model selections exactly.
    for base in cached where base["slug"] as? String != "codex-auto-review" {
        let id = base["slug"] as? String ?? ""
        if !definitions.contains(where: { $0["slug"] as? String == id }) {
            var alias = base; alias["visibility"] = "hide"
            alias["display_name"] = "当前官方·" + id; definitions.append(alias)
        }
        if let currentAccount {
            var alias = base; alias["visibility"] = "hide"; alias["slug"] = "official/" + currentAccount.id + "/" + id
            alias["display_name"] = "主账号·" + id; definitions.append(alias)
        }
    }
    if var review = cached.first(where: { $0["slug"] as? String == "codex-auto-review" }) {
        review["visibility"] = "hide"; definitions.append(review)
    }
    return try JSONSerialization.data(withJSONObject: ["models": definitions])
}

func resolveRoute(_ requested: String, library: ProviderLibrary, fallback: Provider) throws -> (Provider, String) {
    if requested.hasPrefix("api/") {
        let parts = requested.split(separator: "/", maxSplits: 2).map(String.init)
        guard parts.count == 3, let provider = library.providers.first(where: { $0.id == parts[1] }),
              provider.models.contains(parts[2]) || provider.connection.model == parts[2] else {
            throw AppFailure(message: "所选 API 模型已不存在，请在对话模型列表重新选择。")
        }
        return (provider, parts[2])
    }
    return (fallback, fallback.connection.model)
}
