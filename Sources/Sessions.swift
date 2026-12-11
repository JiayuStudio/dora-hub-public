import Foundation
import CryptoKit

struct ActiveSession: Codable {
    var accountID: String?
    var apiID: String?
    var officialRouting: Bool?
    var officialOnly: Bool?
    var profileID: String? { apiID ?? (officialOnly == true ? officialMultiProfile : (officialRouting == true ? "official-routing" : nil)) }
}

struct RemovedAccount {
    var account: SavedAccount
    var credential: Data
    var index: Int
}

struct SectionReplacement: Codable {
    var id: String
    var localReplicaID: String
}

func uniqueStrings(_ values: [String]) -> [String] {
    var seen = Set<String>()
    return values.filter { seen.insert($0).inserted }
}

// Account renderers may assign different UI IDs to the same local server section.
// Never identify sections by their label: equal names can be intentional.
func normalizedSectionLayout(_ layout: [String: Any], replacements: [String: SectionReplacement] = [:]) -> (layout: [String: Any], aliases: [String: String]) {
    var sections: [[String: Any]] = [], aliases: [String: String] = [:]
    for var section in layout["sections"] as? [[String: Any]] ?? [] {
        guard let originalID = section["id"] as? String else { continue }
        if let replacement = replacements[originalID] {
            section["id"] = replacement.id
            var hosts = section["hostSectionIds"] as? [String: String] ?? [:]
            hosts["local"] = replacement.localReplicaID; section["hostSectionIds"] = hosts
        }
        let id = section["id"] as! String
        let hosts = section["hostSectionIds"] as? [String: String] ?? [:]
        if let index = sections.firstIndex(where: { existing in
            if existing["id"] as? String == id { return true }
            let other = existing["hostSectionIds"] as? [String: String] ?? [:]
            return hosts["local"] != nil && hosts["local"] == other["local"] && hosts.allSatisfy { other[$0.key] == nil || other[$0.key] == $0.value }
        }) {
            let canonical = sections[index]["id"] as! String
            aliases[originalID] = canonical; aliases[id] = canonical
            sections[index]["itemKeys"] = uniqueStrings((sections[index]["itemKeys"] as? [String] ?? []) + (section["itemKeys"] as? [String] ?? []))
            sections[index]["hostSectionIds"] = (sections[index]["hostSectionIds"] as? [String: String] ?? [:]).merging(hosts) { first, _ in first }
            let pending = section["pendingDeletionHostIdsByItemKey"] as? [String: [String]] ?? [:]
            if !pending.isEmpty { sections[index]["pendingDeletionHostIdsByItemKey"] = (sections[index]["pendingDeletionHostIdsByItemKey"] as? [String: [String]] ?? [:]).merging(pending) { uniqueStrings($0 + $1) } }
        } else { aliases[originalID] = id; aliases[id] = id; sections.append(section) }
    }
    var result = layout
    result["sections"] = sections
    let ids = Set(sections.compactMap { $0["id"] as? String })
    for key in ["collapsedSectionIds", "appServerLegacySectionIds"] {
        if let values = layout[key] as? [String] {
            result[key] = uniqueStrings(values.map { aliases[$0] ?? $0 }).filter { ids.contains($0) }
        }
    }
    result["sectionOrder"] = uniqueStrings((layout["sectionOrder"] as? [String] ?? []).compactMap { value in
        guard value.hasPrefix("custom:") else { return value }
        let id = String(value.dropFirst(7)), canonical = aliases[id] ?? id
        return ids.contains(canonical) ? "custom:" + canonical : nil
    })
    return (result, aliases)
}

// This is the desktop's renderer owner key, not the launcher's saved-login ID.
func rendererOwner(_ data: Data) throws -> String {
    let info = try accountInfo(data)
    let object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    let tokens = object["tokens"] as! [String: Any]
    let claims = jwtClaims(tokens["access_token"] as! String)
    guard let user = (claims["https://api.openai.com/auth"] as? [String: Any])?["chatgpt_user_id"] as? String, !user.isEmpty else {
        throw AppFailure(message: "登录信息缺少官方工作区身份，请重新添加该账号。尚未切换。")
    }
    let principal = try JSONSerialization.data(withJSONObject: [user, info.workspace], options: [.withoutEscapingSlashes])
    return SHA256.hash(data: principal).map { String(format: "%02x", $0) }.joined()
}

let connectionKeys: Set<String> = ["model", "model_provider", "model_catalog_json", "openai_base_url", "model_reasoning_effort", "web_search"]
let switchStart = "# BEGIN CODEX_API_SWITCHER"
let switchEnd = "# END CODEX_API_SWITCHER"

// Only the connectivity keys owned by the launcher are changed. Other settings stay intact.
func configParts(_ text: String) -> (rest: String, root: [String], compression: String?) {
    var section = "", rest: [String] = [], root: [String] = [], compression: String?
    for line in text.components(separatedBy: "\n") {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t == switchStart || t == switchEnd { continue }
        if t.hasPrefix("[") { section = t.trimmingCharacters(in: CharacterSet(charactersIn: "[] \"'")) }
        let key = t.split(separator: "=", maxSplits: 1).first.map(String.init)?.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) ?? ""
        if section.isEmpty && connectionKeys.contains(key) { root.append(line); continue }
        if (section == "features" && key == "enable_request_compression") || (section.isEmpty && key == "features.enable_request_compression") {
            compression = line; continue
        }
        rest.append(line)
    }
    return (rest.joined(separator: "\n"), root, compression)
}

func withCompression(_ text: String, value: String?) -> String {
    guard let value else { return text }
    let setting = "enable_request_compression = " + value.trimmingCharacters(in: .whitespaces)
    var lines = text.components(separatedBy: "\n")
    if let i = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[features]" }) {
        lines.insert(setting, at: i + 1)
        return lines.joined(separator: "\n")
    }
    return text + "\n[features]\n" + setting + "\n"
}

func officialConfig(current: String, baseline: String, lastAPI: String?) -> String {
    if let lastAPI, current == lastAPI { return baseline }
    let saved = configParts(baseline), present = configParts(current)
    let managed = lastAPI.map(configParts)
    func entries(_ lines: [String]) -> [String: String] {
        Dictionary(lines.compactMap { line in
            let pair = line.split(separator: "=", maxSplits: 1)
            return pair.count == 2 ? (pair[0].trimmingCharacters(in: .whitespaces), line) : nil
        }, uniquingKeysWith: { _, last in last })
    }
    let previous = entries(saved.root), actual = entries(present.root), injected = entries(managed?.root ?? [])
    let lines = Set(previous.keys).union(actual.keys).sorted().compactMap { key -> String? in
        if injected[key] == nil { return actual[key] ?? previous[key] }
        if let live = actual[key], live != injected[key], injected[key] != nil { return live }
        return previous[key]
    }
    let compression = (present.compression != managed?.compression ? present.compression : saved.compression)?.split(separator: "=", maxSplits: 1).last.map(String.init)
    return withCompression(lines.joined(separator: "\n") + "\n" + present.rest, value: compression)
}

func apiConfig(base: String, model: String, url: String, catalog: URL?, official: Bool = false, withoutLogin: Bool = false) -> String {
    let options = configParts(base).root.filter {
        let key = $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
        return ["model_reasoning_effort", "web_search"].contains(key)
    }.joined(separator: "\n")
    let header = """
    \(switchStart)
    model = \(tomlString(model))
    model_provider = \(tomlString(withoutLogin ? "api_bridge" : "openai"))
    openai_base_url = \(tomlString(url))
    \(catalog.map { "model_catalog_json = " + tomlString($0.path) } ?? "")
    \(options)
    \(switchEnd)
    """
    let parts = configParts(base)
    let provider = withoutLogin ? """
    [model_providers.api_bridge]
    name = "API Bridge"
    base_url = \(tomlString(url))
    wire_api = "responses"
    requires_openai_auth = false
    env_key = "API_BRIDGE_TOKEN"
    """ : ""
    return header + "\n" + provider + "\n" + withCompression(parts.rest, value: parts.compression?.split(separator: "=", maxSplits: 1).last.map(String.init))
}

final class SessionStore {
    let root: URL
    let sharedHome: URL
    let library: LibraryStore
    var accounts: [SavedAccount] = []
    var active = ActiveSession()
    var removedIdentities: Set<String> = []
    var removedAccount: RemovedAccount?
    var auth: URL { sharedHome.appendingPathComponent("auth.json") }
    var config: URL { sharedHome.appendingPathComponent("config.toml") }
    var globalState: URL { sharedHome.appendingPathComponent(".codex-global-state.json") }
    var baseline: URL { root.appendingPathComponent("official-config.toml") }
    var lastAPI: URL { root.appendingPathComponent("last-api-config.toml") }
    init(root: URL = AppPaths().root.appendingPathComponent("switcher"), sharedHome: URL? = nil, library: LibraryStore = LibraryStore()) {
        self.root = root
        self.sharedHome = sharedHome ?? PublicEdition.codex
        self.library = library
    }
    func prepare() throws {
        for folder in [root, root.appendingPathComponent("accounts"), root.appendingPathComponent("rollback")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if let data = try? Data(contentsOf: root.appendingPathComponent("accounts.json")) { accounts = try JSONDecoder().decode([SavedAccount].self, from: data) }
        if let data = try? Data(contentsOf: root.appendingPathComponent("active.json")) { active = try JSONDecoder().decode(ActiveSession.self, from: data) }
        if let data = try? Data(contentsOf: root.appendingPathComponent("removed-identities.json")) { removedIdentities = try JSONDecoder().decode(Set<String>.self, from: data) }
        let text = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        if !FileManager.default.fileExists(atPath: baseline.path) { try privateWrite(Data(text.utf8), to: baseline) }
        if let data = try? Data(contentsOf: auth), let info = try? accountInfo(data) {
            active.accountID = removedIdentities.contains(info.identity) ? nil : try saveAccount(data, name: "当前官方账号").id
        }
        let bridgeID = active.profileID ?? "official-routing"
        if localGateway(text) == nil && runtimeIsRunning(library.paths(bridgeID)) == nil { active.apiID = nil; active.officialRouting = nil; active.officialOnly = nil }
        try persist()
    }
    func authFile(_ id: String) -> URL { root.appendingPathComponent("accounts/" + id + ".json") }
    @discardableResult func saveAccount(_ data: Data, name: String) throws -> SavedAccount {
        let info = try accountInfo(data)
        let existing = accounts.first { $0.identity == info.identity }
        let account = existing ?? SavedAccount(id: UUID().uuidString.lowercased(), name: name, identity: info.identity)
        try privateWrite(data, to: authFile(account.id))
        if existing == nil { accounts.append(account) }
        removedIdentities.remove(info.identity)
        if removedAccount?.account.identity == info.identity { removedAccount = nil }
        try persist()
        return account
    }
    func persist() throws {
        try privateWrite(JSONEncoder().encode(accounts), to: root.appendingPathComponent("accounts.json"))
        try privateWrite(JSONEncoder().encode(active), to: root.appendingPathComponent("active.json"))
        try privateWrite(JSONEncoder().encode(removedIdentities), to: root.appendingPathComponent("removed-identities.json"))
    }
    func captureCurrent(explicitSave: Bool = false) throws {
        if let data = try? Data(contentsOf: auth), let info = try? accountInfo(data) {
            active.accountID = !explicitSave && removedIdentities.contains(info.identity) ? nil : try saveAccount(data, name: "官方账号 \(accounts.count + 1)").id
        }
        let current = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        if active.apiID == nil && !current.contains(switchStart) { try privateWrite(Data(current.utf8), to: baseline) }
        try persist()
    }
    func removeAccount(_ id: String) throws {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { throw AppFailure(message: "账号已不在列表中。") }
        let account = accounts[index], credential = try Data(contentsOf: authFile(id))
        let previousActive = active
        accounts.remove(at: index); removedIdentities.insert(account.identity)
        if active.accountID == id { active.accountID = nil }
        do {
            try persist()
            try FileManager.default.removeItem(at: authFile(id))
            // Undo data is held in memory only, and released when the launcher quits.
            removedAccount = RemovedAccount(account: account, credential: credential, index: index)
        } catch {
            accounts.insert(account, at: index); active = previousActive; removedIdentities.remove(account.identity)
            try? persist(); throw error
        }
    }
    func undoRemoveAccount() throws {
        guard let removed = removedAccount else { return }
        try privateWrite(removed.credential, to: authFile(removed.account.id))
        accounts.insert(removed.account, at: min(removed.index, accounts.count))
        removedIdentities.remove(removed.account.identity)
        if let data = try? Data(contentsOf: auth), (try? accountInfo(data).identity) == removed.account.identity { active.accountID = removed.account.id }
        try persist(); removedAccount = nil
    }
    func restoredConfig() throws -> String {
        let current = (try? String(contentsOf: config, encoding: .utf8)) ?? ""
        guard current.contains(switchStart) else { return current }
        return officialConfig(current: current, baseline: try String(contentsOf: baseline, encoding: .utf8), lastAPI: try? String(contentsOf: lastAPI, encoding: .utf8))
    }
    func restorePureOfficial() throws {
        let restored = try restoredConfig()
        try checkpoint()
        do {
            if (try? String(contentsOf: config, encoding: .utf8)) != restored { try privateWrite(Data(restored.utf8), to: config) }
            if FileManager.default.fileExists(atPath: lastAPI.path) { try FileManager.default.removeItem(at: lastAPI) }
            active.apiID = nil; active.officialRouting = nil; active.officialOnly = nil; try persist()
        } catch { try rollback(); throw error }
    }
    func checkpoint() throws {
        var present: [String] = []
        for (name, file) in checkpointFiles {
            if let data = try? Data(contentsOf: file) {
                try privateWrite(data, to: root.appendingPathComponent("rollback/" + name)); present.append(name)
            }
        }
        try privateWrite(JSONEncoder().encode(present), to: root.appendingPathComponent("rollback/present.json"))
        try privateWrite(JSONEncoder().encode(active), to: root.appendingPathComponent("rollback/active.json"))
    }
    func rollback() throws {
        let present = try JSONDecoder().decode([String].self, from: Data(contentsOf: root.appendingPathComponent("rollback/present.json")))
        for (name, file) in checkpointFiles {
            if present.contains(name) { try privateWrite(Data(contentsOf: root.appendingPathComponent("rollback/" + name)), to: file) }
            else if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
        active = try JSONDecoder().decode(ActiveSession.self, from: Data(contentsOf: root.appendingPathComponent("rollback/active.json")))
        try persist()
    }
    var checkpointFiles: [(String, URL)] {
        [("auth", auth), ("config", config), ("layout", globalState), ("last-api", lastAPI),
         ("sections", root.appendingPathComponent("shared-section-ids.json")), ("projects", root.appendingPathComponent("shared-projects.json")), ("providers", library.file)]
    }
    func sharedLayout(from sourceData: Data, to targetData: Data) throws {
        let source = try accountInfo(sourceData).workspace, target = try accountInfo(targetData).workspace
        guard sourceData != targetData, FileManager.default.fileExists(atPath: globalState.path) else { return }
        guard var global = try JSONSerialization.jsonObject(with: Data(contentsOf: globalState)) as? [String: Any] else {
            throw AppFailure(message: "官方布局文件格式无法识别，未修改原文件。")
        }
        let atomKey = "electron-persisted-atom-state", scopeKey = "electron-account-renderer-state-v1"
        let replacements = (try? Data(contentsOf: root.appendingPathComponent("section-replacements.json"))).flatMap {
            try? JSONDecoder().decode([String: SectionReplacement].self, from: $0)
        } ?? [:]
        // Normalize both active and inactive saved layouts before native startup.
        // This is configuration only; it never deletes a backend section or chat.
        var sectionAliases: [String: String] = [:]
        func normalizeAtoms(_ value: Any?) -> [String: Any] {
            var result = value as? [String: Any] ?? [:]
            if let layouts = result["sidebar-custom-sections-v3"] as? [String: [String: Any]] {
                result["sidebar-custom-sections-v3"] = layouts.mapValues {
                    let normalized = normalizedSectionLayout($0, replacements: replacements)
                    sectionAliases.merge(normalized.aliases.filter { $0.key != $0.value }) { first, _ in first }
                    return normalized.layout
                }
            }
            return result
        }
        global[atomKey] = normalizeAtoms(global[atomKey])
        if var scoped = global[scopeKey] as? [String: Any], var slots = scoped["inactive"] as? [String: [String: Any]] {
            for key in Array(slots.keys) {
                let normalized = normalizeAtoms(slots[key]?["atoms"])
                slots[key]?["atoms"] = normalized
            }
            scoped["inactive"] = slots; global[scopeKey] = scoped
        }
        var atoms = global[atomKey] as? [String: Any] ?? [:]
        var scoped = global[scopeKey] as? [String: Any]
        let sourceOwner = scoped == nil ? source : try rendererOwner(sourceData)
        let targetOwner = scoped == nil ? target : try rendererOwner(targetData)
        guard sourceOwner != targetOwner else { return }
        var inactive = scoped?["inactive"] as? [String: [String: Any]] ?? [:]
        // A normal desktop restart parks the old owner in inactive. Read whichever
        // slot actually owns the source, and prepare the target's next native load.
        let sourceSlot = inactive[sourceOwner] ?? [:]
        let sourceIsCurrent = scoped == nil || scoped?["owner"] as? String == sourceOwner
        let sourceGlobals = sourceIsCurrent ? global : sourceSlot["globals"] as? [String: Any] ?? [:]
        let sourceAtoms = sourceIsCurrent ? atoms : sourceSlot["atoms"] as? [String: Any] ?? [:]
        guard sourceIsCurrent || !sourceSlot.isEmpty else {
            throw AppFailure(message: "尚未找到当前账号的工作区状态。请先打开当前官方账号，待项目加载后再切换。")
        }
        var targetSlot = inactive[targetOwner] ?? [:]
        var targetGlobals = targetSlot["globals"] as? [String: Any] ?? [:]
        var targetAtoms = targetSlot["atoms"] as? [String: Any] ?? [:]
        let projects = sourceGlobals["local-projects"] as? [String: Any] ?? [:]
        let existingProjects = targetGlobals["local-projects"] as? [String: Any] ?? [:]
        let manifestFile = root.appendingPathComponent("shared-projects.json")
        var manifest = (try? Data(contentsOf: manifestFile)).flatMap { try? JSONDecoder().decode([String: [String]].self, from: $0) } ?? [:]
        var sharedProjects = Set(manifest["shared"] ?? Array(projects.keys))
        let excluded = Set(manifest[sourceOwner] ?? [])
        sharedProjects.formUnion(projects.keys.filter { !excluded.contains($0) })
        if manifest[targetOwner] == nil { manifest[targetOwner] = existingProjects.keys.filter { !sharedProjects.contains($0) } }
        manifest["shared"] = Array(sharedProjects).sorted()
        let localProjects = projects.filter { sharedProjects.contains($0.key) }
        targetGlobals["local-projects"] = existingProjects.merging(localProjects) { _, new in new }
        let layouts = sourceAtoms["sidebar-custom-sections-v3"] as? [String: Any] ?? [:]
        var targetLayouts = targetAtoms["sidebar-custom-sections-v3"] as? [String: Any] ?? (scoped == nil ? layouts : [:])
        let layout = layouts[source] as? [String: Any] ?? [:]
        var sections = layout["sections"] as? [[String: Any]] ?? []
        var targetLayout = targetLayouts[target] as? [String: Any] ?? [:]
        var targetAliases = replacements
        for old in targetLayout["sections"] as? [[String: Any]] ?? [] {
            guard let oldID = old["id"] as? String, let replica = (old["hostSectionIds"] as? [String: String])?["local"],
                  let match = sections.first(where: { ($0["hostSectionIds"] as? [String: String])?["local"] == replica }),
                  let sourceID = match["id"] as? String else { continue }
            targetAliases[oldID] = SectionReplacement(id: sourceID, localReplicaID: replica)
        }
        targetLayout = normalizedSectionLayout(targetLayout, replacements: targetAliases).layout
        let oldSections = targetLayout["sections"] as? [[String: Any]] ?? []
        let sharedFile = root.appendingPathComponent("shared-section-ids.json")
        var sharedIDs = (try? JSONDecoder().decode([String].self, from: Data(contentsOf: sharedFile))) ?? sections.compactMap { $0["id"] as? String }
        sharedIDs = uniqueStrings(sharedIDs.map { sectionAliases[$0] ?? replacements[$0]?.id ?? $0 })
        let sharedItem: (String) -> Bool = { key in
            key.hasPrefix("codex:project:") ? sharedProjects.contains(String(key.dropFirst(14))) : key.hasPrefix("codex:")
        }
        for section in sections where (section["itemKeys"] as? [String] ?? []).contains(where: sharedItem) {
            if let id = section["id"] as? String, !sharedIDs.contains(id) { sharedIDs.append(id) }
        }
        sections = sections.filter { sharedIDs.contains($0["id"] as? String ?? "") }
        for i in sections.indices {
            let localItems = (sections[i]["itemKeys"] as? [String] ?? []).filter(sharedItem)
            let old = oldSections.first { $0["id"] as? String == sections[i]["id"] as? String }
            sections[i]["itemKeys"] = uniqueStrings(localItems + (old?["itemKeys"] as? [String] ?? []).filter { !sharedItem($0) })
            var hosts = old?["hostSectionIds"] as? [String: String] ?? [:]
            if let local = (sections[i]["hostSectionIds"] as? [String: String])?["local"] { hosts["local"] = local }
            sections[i]["hostSectionIds"] = hosts
        }
        let sectionIDs = Set(sections.compactMap { $0["id"] as? String })
        var merged = targetLayout
        merged["sections"] = sections + oldSections.filter { !sectionIDs.contains($0["id"] as? String ?? "") }
        let sharedOrder = (layout["sectionOrder"] as? [String] ?? []).filter { !$0.hasPrefix("custom:") || sectionIDs.contains(String($0.dropFirst(7))) }
        merged["sectionOrder"] = sharedOrder + (targetLayout["sectionOrder"] as? [String] ?? []).filter { !sharedOrder.contains($0) }
        merged["collapsedSectionIds"] = uniqueStrings((layout["collapsedSectionIds"] as? [String] ?? []).filter { sectionIDs.contains($0) } + (targetLayout["collapsedSectionIds"] as? [String] ?? []).filter { !sectionIDs.contains($0) })
        if (layout["appServerMigratedHostIds"] as? [String] ?? []).contains("local") {
            merged["appServerMigratedHostIds"] = uniqueStrings((targetLayout["appServerMigratedHostIds"] as? [String] ?? []) + ["local"])
        }
        if let legacy = layout["appServerLegacySectionIds"] as? [String] {
            merged["appServerLegacySectionIds"] = uniqueStrings(legacy.filter { sectionIDs.contains($0) } + (targetLayout["appServerLegacySectionIds"] as? [String] ?? []).filter { !sectionIDs.contains($0) })
        }
        var threadHosts = targetLayout["threadHostIds"] as? [String: String] ?? [:]
        for section in sections {
            for item in section["itemKeys"] as? [String] ?? [] where item.hasPrefix("codex:thread:local:") {
                let id = String(item.dropFirst(19))
                if let host = (layout["threadHostIds"] as? [String: String])?[id], host == "local" { threadHosts[id] = host }
            }
        }
        merged["threadHostIds"] = threadHosts
        merged = normalizedSectionLayout(merged).layout
        targetLayouts[target] = merged
        targetAtoms["sidebar-custom-sections-v3"] = targetLayouts

        // Only local workspace presentation is shared. Cloud state, drafts, remote
        // connections and account-specific settings stay in their original slot.
        let assignments = (sourceGlobals["thread-project-assignments"] as? [String: [String: Any]] ?? [:]).filter {
            $0.value["projectKind"] as? String == "local" && sharedProjects.contains($0.value["projectId"] as? String ?? "")
        }
        var threads = Set(assignments.keys)
        let orders = (sourceGlobals["sidebar-project-thread-orders"] as? [String: [String: Any]] ?? [:]).filter { sharedProjects.contains($0.key) }
        for order in orders.values { threads.formUnion(order["threadIds"] as? [String] ?? []) }
        for key in ["thread-project-assignments", "thread-project-membership-host-ids", "thread-writable-roots", "thread-workspace-root-hints", "sidebar-thread-metadata"] {
            let selected = (sourceGlobals[key] as? [String: Any] ?? [:]).filter { threads.contains($0.key) }
            targetGlobals[key] = (targetGlobals[key] as? [String: Any] ?? [:]).merging(selected) { _, new in new }
        }
        for key in ["sidebar-project-thread-orders", "project-writable-roots", "project-appearances", "project-files"] {
            let selected = (sourceGlobals[key] as? [String: Any] ?? [:]).filter { sharedProjects.contains($0.key) }
            targetGlobals[key] = (targetGlobals[key] as? [String: Any] ?? [:]).merging(selected) { _, new in new }
        }
        for key in ["project-order", "pinned-project-ids", "pinned-thread-ids"] {
            let allowed = key == "pinned-thread-ids" ? threads : sharedProjects
            let selected = (sourceGlobals[key] as? [String] ?? []).filter { allowed.contains($0) }
            let personal = (targetGlobals[key] as? [String] ?? []).filter { !allowed.contains($0) }
            targetGlobals[key] = selected + personal
        }
        for key in ["active-workspace-roots", "electron-saved-workspace-roots", "electron-workspace-root-labels"] {
            if let value = sourceGlobals[key] { targetGlobals[key] = value }
        }
        // The local app-server owns the same project database for both logins.
        // Carry its migration mapping as well, so native startup does not re-import
        // the shared legacy projects or discard their existing thread assignments.
        for key in ["app-server-project-id-by-legacy-project-id-by-host", "app-server-projects-migration-by-host", "app-server-migrated-pinned-thread-ids-by-host"] {
            let sourceHosts = sourceGlobals[key] as? [String: Any] ?? [:]
            let localHost = "local:" + sharedHome.path
            if let local = sourceHosts[localHost] {
                var targetHosts = targetGlobals[key] as? [String: Any] ?? [:]
                targetHosts[localHost] = local; targetGlobals[key] = targetHosts
            }
        }
        if let selection = sourceGlobals["selected-project"] { targetGlobals["selected-project"] = selection }
        if scoped != nil {
            targetSlot["globals"] = targetGlobals; targetSlot["atoms"] = targetAtoms
            inactive[targetOwner] = targetSlot; scoped?["inactive"] = inactive; global[scopeKey] = scoped
        } else {
            // Older official builds use the common global store directly.
            var legacyLayouts = layouts; legacyLayouts[target] = merged
            atoms["sidebar-custom-sections-v3"] = legacyLayouts; global[atomKey] = atoms
        }
        try privateWrite(JSONEncoder().encode(sharedIDs), to: sharedFile)
        try privateWrite(JSONEncoder().encode(manifest), to: manifestFile)
        try privateWrite(JSONSerialization.data(withJSONObject: global, options: [.sortedKeys]), to: globalState)
    }
    // Select account and transport together. One checkpoint covers the whole change.
    func activate(accountID: String?, provider: Provider?, relayURL: String? = nil, managedOfficial: Bool = false,
                  withoutLogin: Bool = false, officialOnly: Bool = false, liveCatalog: Bool = false) throws {
        if let accountID, !accounts.contains(where: { $0.id == accountID }) { throw AppFailure(message: "账号不存在。") }
        try captureCurrent()
        let targetData = withoutLogin ? nil : try Data(contentsOf: accountID.map(authFile) ?? auth)
        if let targetData { _ = try accountInfo(targetData) }
        guard !withoutLogin || provider != nil else { throw AppFailure(message: "免登录启动需要选择 API 服务。") }
        try checkpoint()
        do {
            let base = try restoredConfig()
            if let targetData, let old = try? Data(contentsOf: auth), let oldInfo = try? accountInfo(old), try oldInfo.identity != accountInfo(targetData).identity {
                try sharedLayout(from: old, to: targetData)
            }
            if let targetData { try privateWrite(targetData, to: auth) }
            let text: String
            if let provider {
                guard let relayURL else { throw AppFailure(message: "API 服务尚未就绪。") }
                let paths = library.paths(provider.id)
                var providers = try library.load()
                providers.selectedID = provider.id
                let catalog = try makeRoutingCatalog(library: providers, selected: provider, sharedHome: sharedHome, root: library.root)
                try privateWrite(catalog, to: paths.catalog)
                try library.save(providers)
                let managed = apiConfig(base: base, model: routeModelID(provider.id, provider.connection.model), url: relayURL, catalog: paths.catalog, withoutLogin: withoutLogin)
                try privateWrite(Data(managed.utf8), to: lastAPI)
                text = base
            } else if managedOfficial {
                guard let relayURL else { throw AppFailure(message: "官方账号路由尚未就绪。") }
                let hasCustomCatalog = configParts(base).root.contains {
                    $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) == "model_catalog_json"
                }
                let dynamic = officialOnly && liveCatalog && !hasCustomCatalog
                if dynamic { try TeamLiveModelCatalog.rememberOfficial(sharedHome, root: library.root) }
                let mainID = accountID ?? active.accountID
                let models = officialOnly ? mainOfficialModels(sharedHome, root: library.root, account: mainID).filter(isVisibleTeamModel)
                                          : officialCatalog(sharedHome).filter { $0["visibility"] as? String != "hide" }
                guard let model = (models.first { ($0["slug"] as? String)?.contains("astra") == true } ?? models.first)?["slug"] as? String else { throw AppFailure(message: officialOnly ? "当前未读到该账号可选的 GPT‑6 或更新模型，请先在官方客户端登录并加载模型。" : "尚未读取官方模型目录，请先在官方客户端登录并加载模型。") }
                let paths = library.paths(officialOnly ? officialMultiProfile : "official-routing")
                try paths.prepare()
                let preserved = configParts(base).root.first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("model =") }
                let preferred = preserved?.split(separator: "=", maxSplits: 1).last?.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) ?? model
                let selectedModel = models.contains { $0["slug"] as? String == preferred } ? preferred : model
                let catalog = officialOnly
                    ? try makeOfficialMultiCatalog(sharedHome, root: library.root, account: mainID)
                    : try makeRoutingCatalog(library: library.load(), selected: nil, sharedHome: sharedHome, root: library.root)
                try privateWrite(catalog, to: paths.catalog)
                if dynamic { try TeamLiveModelCatalog.invalidatePrevious(sharedHome, current: nil) }
                let managed = apiConfig(base: base, model: selectedModel, url: relayURL,
                                        catalog: dynamic ? nil : paths.catalog, official: true)
                try privateWrite(Data(managed.utf8), to: lastAPI)
                text = base
            } else { text = base }
            if let targetData { try privateWrite(targetData, to: auth) }; try privateWrite(Data(text.utf8), to: config)
            active = ActiveSession(accountID: accountID ?? active.accountID, apiID: provider?.id, officialRouting: managedOfficial, officialOnly: officialOnly ? true : nil); try persist()
        } catch { try rollback(); throw error }
    }
    func useAccount(_ id: String) throws { try activate(accountID: id, provider: nil) }
    func useAPI(_ provider: Provider, relayURL: String) throws { try activate(accountID: nil, provider: provider, relayURL: relayURL) }
}

// Desktop helper paths must survive replacement of a versioned launcher bundle.
func prepareRuntimeTools(root: URL, source: URL) throws -> URL {
    let destination = root.appendingPathComponent("runtime-tools")
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    for name in ["RuntimeBoot", "APIBridge"] {
        let from = source.appendingPathComponent(name), target = destination.appendingPathComponent(name)
        guard FileManager.default.isExecutableFile(atPath: from.path) else { throw AppFailure(message: "后台启动组件缺失，请重新安装桥。") }
        let data = try Data(contentsOf: from)
        if (try? Data(contentsOf: target)) != data { try privateWrite(data, to: target) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
    }
    let resources = source.deletingLastPathComponent().appendingPathComponent("Resources")
    let review = resources.appendingPathComponent("Review/reviewctl.py")
    if FileManager.default.isReadableFile(atPath: review.path) {
        try privateWrite(Data(review.path.utf8), to: destination.appendingPathComponent("review-client-path"))
    }
    return destination.appendingPathComponent("RuntimeBoot")
}
