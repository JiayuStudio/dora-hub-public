import Foundation
import CryptoKit

struct TeamModelOrder: Codable, Equatable {
    static let filename = "model-order.json"
    var pinned: [String] = []

    static func read(_ root: URL) throws -> Self {
        let file = root.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    func save(_ root: URL) throws {
        guard Set(pinned).count == pinned.count else { throw AppFailure(message: "模型顺序包含重复项。") }
        try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent(Self.filename))
    }
}

struct TeamCatalogModel: Decodable, Identifiable {
    let id: String
    let name: String
    let visibility: String
    private var fixedAccountLabel: String?
    private var fixedAccountNumber: Int?

    enum CodingKeys: String, CodingKey {
        case id = "slug", name = "display_name", visibility
    }

    var source: String {
        if let fixedAccountLabel { return fixedAccountLabel }
        if isOfficialAutoRoute(id) { return "官方 Auto" }
        if ReviewModelProfile.isRoute(id) { return "SIGNAL 审核" }
        if id.hasPrefix(SignalLocalCatalog.prefix) { return "本机离线" }
        if id.hasPrefix("official/") { return "固定账号" }
        if id.hasPrefix("api/") { return "API 渠道" }
        return "主账号"
    }

    var pinName: String {
        guard fixedAccountLabel != nil, let separator = name.firstIndex(of: "·") else { return name }
        return String(name[name.index(after: separator)...])
    }

    func matchesPinSearch(_ query: String) -> Bool {
        let terms = query.split { !$0.isLetter && !$0.isNumber }
        let text = [pinName, id, source, fixedAccountLabel == nil ? "" : "固定账号"].joined(separator: " ")
        let accountTag = fixedAccountNumber.map { "pro" + String($0) }
        return terms.allSatisfy { term in
            let folded = term.lowercased()
            let number = folded.dropFirst(3)
            if folded.hasPrefix("pro"), !number.isEmpty, number.allSatisfy(\.isNumber) {
                return accountTag == folded
            }
            return text.localizedCaseInsensitiveContains(String(term))
        }
    }

    static func visible(in root: URL) throws -> [Self] {
        try read(in: root).filter { $0.visibility == "list" }
    }

    static func pinOptions(in root: URL) throws -> [Self] {
        let models = try read(in: root)
        let visibleIDs = Set(models.filter { $0.visibility == "list" }.map(\.id))
        let primary = teamPrimaryAccountID(root)
        let accounts = teamRegisteredAccounts(root).enumerated().map { index, account in
            (account.id, (index: index, label: teamFixedAccountLabel(account, index: index, primaryAccount: primary),
                          pro: teamPlanLabel(account, planType: nil).lowercased().hasPrefix("pro")))
        }
        let labels = Dictionary(accounts, uniquingKeysWith: { first, _ in first })
        return models.compactMap { model in
            var option = model
            if !isOfficialAutoRoute(model.id), let route = try? officialRoute(model.id),
               let account = labels[route.account] {
                // 旧目录已保留主账号固定线路，与可见的原生模型对应。
                guard model.visibility == "list" ||
                    (model.visibility == "hide" && visibleIDs.contains(route.model)) else { return nil }
                option.fixedAccountLabel = account.label
                option.fixedAccountNumber = account.pro ? account.index + 1 : nil
                return option
            }
            return model.visibility == "list" ? model : nil
        }
    }

    private static func read(in root: URL) throws -> [Self] {
        struct Catalog: Decodable { let models: [TeamCatalogModel] }
        let file = LibraryStore(root: root).paths(officialMultiProfile).catalog
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: file)).models
    }
}

enum TeamLiveModelCatalog {
    static let cacheNames = ["models_cache.json", "models_cache.codex_work_desktop.json"]
    private static let prefix = "\"team-models-"

    static func tag(_ data: Data) -> String {
        prefix + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
    }

    static func isTeamCache(_ object: [String: Any]) -> Bool {
        (object["etag"] as? String)?.hasPrefix(prefix) == true
    }

    static func invalidatePrevious(_ home: URL, current: String?) throws {
        for name in cacheNames {
            let file = home.appendingPathComponent(name)
            guard let before = try? Data(contentsOf: file),
                  var cache = try? JSONSerialization.jsonObject(with: before) as? [String: Any],
                  isTeamCache(cache), cache["etag"] as? String != current,
                  cache["fetched_at"] as? String != "2000-01-01T00:00:00Z" else { continue }
            cache["fetched_at"] = "2000-01-01T00:00:00Z"
            let expired = try JSONSerialization.data(withJSONObject: cache)
            if (try? Data(contentsOf: file)) == before { try privateWrite(expired, to: file) }
        }
    }

    static func nativeFallback(_ root: URL) -> URL {
        root.appendingPathComponent("official-catalog-fallback", isDirectory: true)
    }

    static func rememberOfficial(_ home: URL, root: URL) throws {
        let models = officialCatalog(home, excludingTeamCache: true)
        guard !models.isEmpty else { return }
        let folder = nativeFallback(root)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let data = try JSONSerialization.data(withJSONObject: ["models": models], options: [.sortedKeys])
        try privateWrite(data, to: folder.appendingPathComponent(cacheNames[0]))
    }
}

struct TeamAPIModelSelection: Codable {
    static let filename = "api-model-selection.json"
    private var modelsByProvider: [String: Set<String>] = [:]

    func models(for provider: TeamAPIProvider) -> Set<String>? { modelsByProvider[provider.id] }

    mutating func setModels(_ models: Set<String>?, for provider: TeamAPIProvider) {
        modelsByProvider[provider.id] = models
    }

    func shows(_ model: String, for provider: TeamAPIProvider) -> Bool {
        models(for: provider)?.contains(model) ?? true
    }

    static func read(_ root: URL) -> Self {
        let file = root.appendingPathComponent(filename)
        return (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }

    func save(_ root: URL) throws {
        try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent(Self.filename))
    }
}

struct TeamModelCatalogState: Codable, Equatable {
    var at: Date?
    var changedAt: Date?
    var officialCount = 0
    var juapiCount = 0
    var apiCounts: [String: Int]?
    var issues: [String] = []

    static func read(_ root: URL) -> Self {
        (try? Data(contentsOf: root.appendingPathComponent("model-sync-state.json")))
            .flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }
}

actor TeamModelCatalogSync {
    static let interval: TimeInterval = 24 * 60 * 60
    private var lastRemote: Date?
    private var busy = false
    private var localStamp = ""
    private var state = TeamModelCatalogState()

    // Fast metadata-only check. A changed local catalog does not shorten the remote 24h interval.
    func needsRefresh(root: URL, home: URL, account: String?) -> Bool {
        guard !busy, (try? BridgePolicy.read(root).enabled(.catalogSync)) != false else { return false }
        let previous = TeamModelCatalogState.read(root)
        return remoteDue(previous) || localStamp != fingerprint(root: root, home: home, account: account)
    }

    private func remoteDue(_ previous: TeamModelCatalogState) -> Bool {
        let elapsed = Date().timeIntervalSince(max(lastRemote ?? .distantPast, previous.at ?? .distantPast))
        return elapsed >= Self.interval || elapsed < -300
    }

    func refresh(root: URL, home: URL, account: String?, force: Bool = false,
                 provider: TeamAPIProvider? = nil, localOnly: Bool = false) async -> TeamModelCatalogState {
        if busy { return TeamModelCatalogState.read(root) }
        guard localOnly || (try? BridgePolicy.read(root).enabled(.catalogSync)) != false else { return TeamModelCatalogState.read(root) }
        busy = true
        defer { busy = false }
        // Keep the pending result local across suspension. A review publication may run in between.
        var pending = TeamModelCatalogState.read(root)
        var didQuery = false
        if !localOnly, let provider {
            didQuery = true
            pending.issues.removeAll { $0.hasPrefix(provider.displayName(root) + " ") }
            if let issue = await Self.refreshProvider(provider, root: root, manually: true) { pending.issues.append(issue) }
        } else if !localOnly && (force || remoteDue(pending)) {
            lastRemote = Date()
            didQuery = true
            pending.issues = []
            let pool = OfficialAccountPool(root: root, authFile: home.appendingPathComponent("auth.json"))
            for owner in teamAccounts(root) {
                do {
                    guard let choice = try pool.choices(target: owner.id).first else { continue }
                    try await SavedOfficialAccountReader.shared.refreshModels(choice, root: root, sharedHome: home)
                } catch { pending.issues.append(teamPlanLabel(owner, planType: nil, primaryAccount: account) + " 目录暂不可读") }
            }
            let issues = await withTaskGroup(of: String?.self, returning: [String].self) { group in
                for channel in TeamAPIProvider.providers(root) {
                    group.addTask { await Self.refreshProvider(channel, root: root) }
                }
                var issues: [String] = []
                for await issue in group { if let issue { issues.append(issue) } }
                return issues.sorted()
            }
            pending.issues += issues
            pending.at = Date()
        }
        guard localOnly || (try? BridgePolicy.read(root).enabled(.catalogSync)) != false else { return TeamModelCatalogState.read(root) }
        state = TeamModelCatalogState.read(root)
        if didQuery {
            state.issues = pending.issues
            if provider == nil { state.at = pending.at }
        }
        do {
            if force || didQuery || localOnly || fingerprint(root: root, home: home, account: account) != localStamp {
                state.issues.removeAll { $0 == "目录尚未应用，上次目录已保留" || $0 == "Codex 的本机目录缓存暂未刷新" }
                try publish(root: root, home: home, account: account)
                try privateWrite(JSONEncoder().encode(state), to: root.appendingPathComponent("model-sync-state.json"))
                localStamp = fingerprint(root: root, home: home, account: account)
            }
        } catch {
            localStamp = ""
            state.issues.append("目录尚未应用，上次目录已保留")
        }
        return state
    }

    func publishReview(root: URL, home: URL, account: String?, revision: String, route: String = ReviewModelProfile.modelID) throws {
        guard try ReviewModelProfile.read(root, id: route)?.revision == revision else {
            throw AppFailure(message: "审核模型已被其他窗口更新。请重新载入。")
        }
        state = TeamModelCatalogState.read(root)
        state.issues.removeAll { $0 == "Codex 的本机目录缓存暂未刷新" }
        try publish(root: root, home: home, account: account)
        let catalog = LibraryStore(root: root).paths(officialMultiProfile).catalog
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any]
        guard (object?["models"] as? [[String: Any]])?.contains(where: {
            $0["slug"] as? String == route && $0["signal_profile_revision"] as? String == revision
        }) == true, !state.issues.contains("Codex 的本机目录缓存暂未刷新") else {
            throw AppFailure(message: "审核配置已保存，Codex 目录刷新待重试。")
        }
        localStamp = fingerprint(root: root, home: home, account: account)
        try privateWrite(JSONEncoder().encode(state), to: root.appendingPathComponent("model-sync-state.json"))
    }

    private static func refreshProvider(_ provider: TeamAPIProvider, root: URL, manually: Bool = false) async -> String? {
        guard manually || !provider.manualSyncOnly else { return nil }
        if provider == .juapi {
            let settings = TeamJuAPISettings.read(root)
            guard settings.enabled, manually || settings.autoDiscoverModels != false else { return nil }
        }
        guard provider.configured(root) else { return nil }
        do {
            let endpoint = try provider.credential(root)
            let key = endpoint.key
            guard let url = URL(string: endpoint.base + "/models") else { return provider.displayName(root) + " 地址无效" }
            let response = try await ServiceHTTP.request(url, token: key)
            guard (200..<300).contains(response.code) else { return provider.displayName(root) + " 目录 HTTP \(response.code)" }
            var directory = try TeamAPIModelDirectory.parse(response.object)
            let current = try provider.credential(root)
            guard current.base == endpoint.base, current.key == key else { return nil }
            directory.base = try provider.activeEndpoint(root).base
            try privateWrite(JSONEncoder().encode(directory), to: provider.catalogFile(root))
            if provider == .juapi, directory.base == provider.origin, TeamJuAPISettings.read(root).dedicatedNetworkKey == true {
                let secret = TeamJuAPISettings.networkPaths(root).secret
                let target = TeamJuAPISettings.networkCatalog(root)
                guard let token = try? String(contentsOf: secret, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                      !token.isEmpty else { return "JuAPI 联网专用密钥未配置" }
                let network = try await ServiceHTTP.request(url, token: token)
                guard (200..<300).contains(network.code) else { return "JuAPI 联网目录 HTTP \(network.code)" }
                let entries = try TeamAPIModelDirectory.parse(network.object)
                guard (try? provider.activeEndpoint(root).base) == provider.origin,
                      (try? String(contentsOf: secret, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) == token
                else { return nil }
                try privateWrite(JSONEncoder().encode(entries), to: target)
                if !entries.models.contains(where: { ["deepseek-search", "deepseek-fetch"].contains($0.id) }) {
                    return "JuAPI 联网专用密钥目录未开放 DeepSeek 联网"
                }
            }
            return nil
        } catch { return provider.displayName(root) + " 目录暂不可读" }
    }

    private func publish(root: URL, home: URL, account: String?) throws {
        let identity = (try? Data(contentsOf: home.appendingPathComponent("auth.json")))
            .flatMap { try? accountInfo($0).identity }
        let primary = identity.flatMap { owner in teamAccounts(root).first { $0.identity == owner }?.id } ?? account
        var settings = TeamJuAPISettings.read(root)
        if settings.enabled, settings.autoDiscoverModels != false,
           TeamAPIModelDirectory.read(root, provider: .juapi) != nil {
            let models = TeamAPIProvider.juapi.entries(root).map(\.id).sorted()
            if settings.approvedModels != models {
                settings.approvedModels = models
                try settings.save(root)
            }
        }
        let paths = LibraryStore(root: root).paths(officialMultiProfile)
        try paths.prepare()
        let official = mainOfficialModels(home, root: root, account: primary).filter(isVisibleTeamModel)
        guard managedRoutePort(root) == nil || !official.isEmpty else {
            throw AppFailure(message: "未读到主账号模型。")
        }
        let data = try makeOfficialMultiCatalog(home, root: root, account: primary)
        if (try? Data(contentsOf: paths.catalog)) != data {
            try privateWrite(data, to: paths.catalog)
            state.changedAt = Date()
        }
        do { try TeamLiveModelCatalog.invalidatePrevious(home, current: TeamLiveModelCatalog.tag(data)) }
        catch { state.issues.append("Codex 的本机目录缓存暂未刷新") }
        state.officialCount = official.count
        let selection = TeamAPIModelSelection.read(root)
        let counts = TeamAPIProvider.providers(root).map { provider in
            (provider.id, provider.entries(root).filter { selection.shows($0.id, for: provider) }.count)
        }
        state.apiCounts = Dictionary(uniqueKeysWithValues: counts)
        state.juapiCount = state.apiCounts?[TeamAPIProvider.juapi.id] ?? 0
    }

    private func fingerprint(root: URL, home: URL, account: String?) -> String {
        var files = (TeamLiveModelCatalog.cacheNames + ["auth.json"]).map { home.appendingPathComponent($0) }
        files.append(LibraryStore(root: root).paths(officialMultiProfile).catalog)
        files += ReviewModelProfile.files(root)
        files += ["juapi-settings.json", "switcher/accounts.json", "official-routing.json", TeamAPIModelSelection.filename, TeamAPIModelEdits.filename, TeamAPIChannel.filename, TeamModelOrder.filename]
            .map { root.appendingPathComponent($0) }
        files += TeamAPIProvider.providers(root).flatMap { [$0.catalogFile(root), (try? $0.activeEndpoint(root))?.keyFile($0, root) ?? $0.paths(root).secret] }
        files.append(TeamJuAPISettings.networkCatalog(root))
        for owner in teamAccounts(root) {
            files += [root.appendingPathComponent("official-models/" + owner.id + ".json"),
                      root.appendingPathComponent("official-catalogs/" + owner.id + "/models_cache.json")]
        }
        return (account ?? "") + files.map { file in
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return file.path + String(values?.contentModificationDate?.timeIntervalSince1970 ?? 0) + ":" + String(values?.fileSize ?? 0)
        }.joined(separator: "|")
    }
}
