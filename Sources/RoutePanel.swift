// SIGNAL 通过 networkPermitted 控制目录和额度请求。旧入口沿用其网络设置。
import SwiftUI
import AppKit

// Only one worker owns this value per sample. Reuse unchanged ledgers without decoding them again.
private struct RouteUsageCache {
    private var ledgers: [URL: (RouteFileStamp, UsageLedger)] = [:]
    private var modelFiles: [URL: RouteFileStamp] = [:]
    private var names: [[String: String]] = []
    private var sampled = Set<URL>()

    mutating func ledger(_ folder: URL) -> UsageLedger? {
        let file = folder.appendingPathComponent("usage.json")
        guard let stamp = RouteFileStamp(file) else { return nil }
        sampled.insert(file)
        if let old = ledgers[file], old.0 == stamp { return old.1 }
        guard let data = try? Data(contentsOf: file),
              let value = try? JSONDecoder().decode(UsageLedger.self, from: data) else { return nil }
        ledgers[file] = (stamp, value)
        return value
    }

    mutating func catalog(_ home: URL) -> [[String: String]] {
        var current: [URL: RouteFileStamp] = [:]
        for name in TeamLiveModelCatalog.cacheNames {
            let file = home.appendingPathComponent(name)
            current[file] = RouteFileStamp(file)
        }
        if current != modelFiles {
            names = officialCatalog(home).compactMap { row in
                guard let slug = row["slug"] as? String, let name = row["display_name"] as? String else { return nil }
                return ["slug": slug, "display_name": name]
            }
            modelFiles = current
        }
        return names
    }

    mutating func finishSample() {
        ledgers = ledgers.filter { sampled.contains($0.key) }
        sampled.removeAll(keepingCapacity: true)
    }
}

@MainActor final class RouteMonitor: ObservableObject {
    @Published var accounts: [SavedAccount] = []
    @Published var quotas: [String: OfficialQuotaSnapshot] = [:]
    @Published var accountUsage: [String: UsageLedger] = [:]
    @Published var profileUsage: [String: OfficialProfileUsage] = [:]
    @Published var profileErrors: Set<String> = []
    @Published var outputRates: [String: Double] = [:]
    @Published private(set) var minuteUsage: [String: TeamMinuteUsage] = [:]
    @Published var modelTotals: [TeamModelTotal] = []
    @Published var officialModelTotals: [TeamModelTotal] = []
    @Published var juapiModelTotals: [TeamModelTotal] = []
    @Published var receipts: [RouteEvent] = []
    @Published private(set) var bridgeSnapshot: RouteSnapshot?
    @Published private(set) var bridgeConnected = false
    @Published private(set) var modelCatalogState = TeamModelCatalogState.read(AppPaths().root)
    @Published private(set) var modelCatalogRefreshing = false
    @Published var showsModelOrder = false
    private let modelCatalogSync = TeamModelCatalogSync()
    private var lastModelCatalogCheck = Date.distantPast
    private enum CatalogRequest: Equatable {
        case automatic, local, all, channel(TeamAPIProvider)
    }
    private var catalogQueue: [CatalogRequest] = []
    private var catalogTaskActive = false
    @Published var juapiSettings = TeamJuAPISettings.read(AppPaths().root)
    @Published var juapiBalance: BalanceSnapshot?
    @Published var juapiError: String?
    @Published var juapiRefreshing = false
    @Published var apiUsage: [String: UsageLedger] = [:]
    @Published private(set) var apiModelTotals: [String: [TeamModelTotal]] = [:]
    @Published private(set) var apiQuotaChannels: [TeamAPIQuotaChannel] = []
    @Published private(set) var apiQuotaSnapshots: [String: TeamAPIQuotaSnapshot] = [:]
    @Published private(set) var apiQuotaErrors: [String: String] = [:]
    @Published private(set) var refreshingAPIQuotas: Set<String> = []
    var juapiUsage: UsageLedger? { apiUsage[TeamJuAPISettings.providerID] }
    @Published var quotaErrors: [String: String] = [:]
    @Published var refreshingAccount: String?
    @Published var resettingAccounts: Set<String> = []
    @Published var resetMessages: [String: String] = [:]
    @Published var loginAccountID: String?
    @Published var runningAccounts: Set<String> = []
    @Published var lanes: [TeamRouteLane] = []
    @Published var conversationNumbers: [String: String] = [:]
    @Published var conversationTitles: [String: String] = [:]
    @Published var panelPinned = true
    @Published var panelDock = false {
        didSet { if panelDock && !oldValue { lastRead = .distantPast } }
    }
    @Published var dockReadings = TeamDockReadings()
    @Published private(set) var dockProjects: [String] = []
    @Published private(set) var dockProjectPath: String?
    private let dockHistoryReader = TeamDockHistoryReader()
    private var dockSample: TeamDockHistoryReader.Sample?
    @Published var dockFields = Set(TeamDockField.allCases.map(\.rawValue))
    @Published var panelStyle = TeamPanelStyle.compact
    @Published var paneShares: [String: Double]?
    @Published private(set) var hiddenPanes: Set<TeamPane> = [.review]
    @Published var refreshing = false
    let root = AppPaths().root
    let performance = TeamPerformanceMonitor()
    weak var launcher: Launcher?
    private var panel: NSPanel?
    private(set) lazy var westworld = TeamWestworldPresentation(routes: self)
    private lazy var panelGeometry = TeamPanelGeometry(
        file: root.appendingPathComponent("panel-frames.json"),
        legacy: ProcessInfo.processInfo.environment["CODEX_API_TEST_HOME"] == nil
            ? UserDefaults.standard.string(forKey: "NSWindow Frame CodexTeamQuota") : nil,
        write: privateWrite)
    // SIGNAL 的 Offline 仍允许查本地账本。各在线刷新入口共用此开关。
    var networkPermitted = true {
        didSet {
            if networkPermitted != oldValue {
                lastModelCatalogCheck = .distantPast
                if !networkPermitted { catalogQueue.removeAll { $0 != .local } }
            }
        }
    }
    var quotaMenuActive = false
    var menuMinuteActive = false {
        didSet { if menuMinuteActive && !oldValue { lastRead = .distantPast } }
    }

    func menuMinuteUsage(at now: Date) -> (total: Int64?, partial: Bool) {
        let reading = TeamDockProjects().minute(records: dockSample?.recent, project: nil, now: now)
        return (reading.all, reading.allPartial)
    }

    func menuOutputRate(at now: Date) -> Double? {
        if routeFeed.streamingEvents(now: now).isEmpty { return 0 }
        return outputRates.isEmpty ? nil : outputRates.values.reduce(0, +)
    }
    private var timer: Timer?
    private var routeFeed = TeamRouteFeed()
    private var lastRead = Date.distantPast
    private var lastQuota = Date.distantPast
    private var lastProfile = Date.distantPast
    private var lastJuAPI = Date.distantPast
    private var lastAPIQuota = Date.distantPast
    private var readingProfile = false
    private var readingUsage = false
    private var readingRoutes = false
    private var readingTitles = false
    private var usageCache = RouteUsageCache()
    private var minuteRecords: [String: [UsageRecord]] = [:]
    private var performancePopover = false
    private var rates = TeamOutputRates()
    private var numberedIDs = Set<String>()
    private var lastNumberRead = Date.distantPast
    private var legacyQuotaShare: Double?
    private var legacyModelShare: Double?

    init() {
        dockProjectPath = (try? Data(contentsOf: root.appendingPathComponent("panel-project.json")))
            .flatMap { try? JSONDecoder().decode(String.self, from: $0) }
            .flatMap { $0.isEmpty ? nil : $0 }
        if let data = try? Data(contentsOf: root.appendingPathComponent("panel-layout.json")),
           let saved = try? JSONDecoder().decode(PanelPreferences.self, from: data) {
            panelPinned = saved.pinned; panelDock = saved.dock
            legacyQuotaShare = saved.quotaShare; legacyModelShare = saved.modelShare
            paneShares = saved.paneShares
            hiddenPanes = saved.hiddenPanes ?? []
            if saved.reviewPaneConfigured != true { hiddenPanes.insert(.review) }
            panelStyle = saved.style ?? .compact
            if let fields = saved.dockFields { dockFields = fields }
        }
        reloadAPIQuotaChannels()
        if let scope = apiQuotaChannels.first(where: \.isJuAPIWallet)?.scope,
           let data = try? Data(contentsOf: TeamJuAPISettings.paths(root).root.appendingPathComponent("balance.json")),
           let balance = try? JSONDecoder().decode(BalanceSnapshot.self, from: data), balance.updatedAt >= scope.keyModified {
            juapiBalance = balance
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in Task { @MainActor in self?.reload() } }
    }

    func reload() {
        guard let launcher, !readingRoutes else { return }
        readingRoutes = true
        let root = root, auth = launcher.sessions.auth
        Task {
            defer { readingRoutes = false }
            let (order, current, port, reading) = await Task.detached(priority: .utility) {
                let order = OfficialRoutingSettings.read(root)
                let identity = (try? Data(contentsOf: auth)).flatMap { try? accountInfo($0).identity }
                let port = managedRoutePort(root)
                return (order, identity, port, port.flatMap { readTeamRouteSnapshot(root, port: $0) })
            }.value
            guard self.launcher === launcher, launcher.sessions.auth == auth else { return }
            let next = order.ordered(launcher.accounts)
            if !next.elementsEqual(accounts, by: { $0.id == $1.id && $0.name == $1.name && $0.identity == $1.identity }) {
                lastRead = .distantPast
                accounts = next
            }
            let login = accounts.first { $0.identity == current }?.id
            if loginAccountID != login { loginAccountID = login }
            refreshModelCatalog()
            applyRoutes(port: port, reading: reading, shared: launcher.sessions.sharedHome)
        }
    }

    private func applyRoutes(port: Int?, reading: RouteSnapshot?, shared: URL) {
        let now = Date()
        if bridgeSnapshot?.port != port { bridgeSnapshot = nil }
        if let reading, reading.updatedAt >= (bridgeSnapshot?.updatedAt ?? .distantPast),
           reading != bridgeSnapshot { bridgeSnapshot = reading }
        let connected = bridgeSnapshot.map { now.timeIntervalSince($0.updatedAt) < 20 } ?? false
        if connected != bridgeConnected { bridgeConnected = connected }
        let live = routeFeed.update(port: port, reading: reading, now: now)
        let nextLanes = live.sorted {
            $0.running != $1.running ? $0.running : ($0.event.at, $0.id) > ($1.event.at, $1.id)
        }
        if !nextLanes.elementsEqual(lanes, by: { $0.id == $1.id && $0.running == $1.running && $0.event == $1.event }) {
            lanes = nextLanes
        }
        let nextReceipts = routeFeed.receipts.filter { connected || !["connecting", "streaming"].contains($0.phase) }
        if nextReceipts != receipts { receipts = nextReceipts }
        let nextRates = rates.measure(routeFeed.streamingEvents(now: now), now: now)
        if nextRates != outputRates { outputRates = nextRates }
        updateMinuteUsage(now)
        updateDockReadings(now)
        updatePerformance()
        let active = Set(lanes.filter(\.running).compactMap { $0.event.accountID })
        if active != runningAccounts { runningAccounts = active }
        let routeIDs = Set(receipts.flatMap { [$0.taskID, $0.parentID].compactMap { $0 } })
        if routeIDs != numberedIDs {
            numberedIDs = routeIDs
            lastNumberRead = .distantPast
            conversationNumbers = conversationNumbers.filter { routeIDs.contains($0.key) }
            conversationTitles = conversationTitles.filter { routeIDs.contains($0.key) }
        }
        if !readingTitles, !routeIDs.isEmpty, now.timeIntervalSince(lastNumberRead) > 5 {
            readingTitles = true
            lastNumberRead = now
            Task {
                defer { readingTitles = false }
                let result = await Task.detached(priority: .utility) { localConversationSummaries(shared, ids: routeIDs) }.value
                guard numberedIDs == routeIDs, launcher?.sessions.sharedHome == shared else { return }
                let numbers = result.compactMapValues { $0.number.isEmpty ? nil : $0.number }
                let titles = result.mapValues { conversationDisplayTitle($0.title) }
                if conversationNumbers != numbers { conversationNumbers = numbers }
                if conversationTitles != titles { conversationTitles = titles }
            }
        }
        if !readingUsage, Date().timeIntervalSince(lastRead) > 8 {
            lastRead = Date(); readingUsage = true
            reloadAPIQuotaChannels()
            for account in accounts {
                let path = root.appendingPathComponent("quota-\(account.identity).json")
                if let data = try? Data(contentsOf: path), let value = try? JSONDecoder().decode(OfficialQuotaSnapshot.self, from: data),
                   value.identity == account.identity {
                    if let prior = quotas[account.id] {
                        if value.at > prior.at {
                            quotaErrors[account.id] = nil
                            quotas[account.id] = value
                        }
                    } else { quotas[account.id] = value }
                }
                if profileUsage[account.id] == nil,
                   let data = try? Data(contentsOf: OfficialProfileUsage.file(root, identity: account.identity)) {
                    profileUsage[account.id] = try? JSONDecoder().decode(OfficialProfileUsage.self, from: data)
                }
            }
            let root = root, entries = accounts
            let dockVisible = panelDock && panel?.isVisible == true &&
                !dockFields.isDisjoint(with: [TeamDockField.allRate.rawValue, TeamDockField.projectRate.rawValue, TeamDockField.sinceReset.rawValue])
            let readRecent = dockVisible || menuMinuteActive
            let readProject = dockVisible && dockFields.contains(TeamDockField.projectRate.rawValue)
            let readReset = dockVisible && dockFields.contains(TeamDockField.sinceReset.rawValue)
            let resetForHistory = readReset ? dockResetDate : nil
            let history = dockHistoryReader, previousCache = usageCache
            Task {
                defer { readingUsage = false }
                let (selected, models, officialModels, apiModels, apiLedgers, recent, dock, cache) = await Task.detached(priority: .utility) {
                    var cache = previousCache
                    let usage = root.appendingPathComponent("official-usage")
                    let folders = (try? FileManager.default.contentsOfDirectory(at: usage.appendingPathComponent("accounts"),
                        includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                    var ledgers: [String: UsageLedger] = [:]
                    for folder in folders {
                        if let value = cache.ledger(folder) { ledgers[folder.lastPathComponent] = value }
                    }
                    // The shared ledger mirrors account requests. It is only a fallback
                    // for installations that do not have any account ledgers yet.
                    let combined = ledgers.isEmpty || readRecent ? cache.ledger(usage) : nil
                    let source = ledgers.isEmpty ? [combined].compactMap { $0 } : Array(ledgers.values)
                    let selected = ledgers.filter { entry in entries.contains { $0.id == entry.key } }
                    let apiLedgers = Dictionary(uniqueKeysWithValues: TeamAPIProvider.providers(root).compactMap { provider -> (String, UsageLedger)? in
                        guard let ledger = cache.ledger(provider.paths(root).root) else { return nil }
                        return (provider.id, ledger)
                    })
                    let catalog = cache.catalog(shared)
                    let apiModels = apiLedgers.mapValues { TeamModelTotal.merged([$0], catalog: catalog) }
                    let cutoff = Date().addingTimeInterval(-70)
                    var recent = selected.mapValues { $0.records(since: cutoff) }
                    for (id, ledger) in apiLedgers { recent[id] = ledger.records(since: cutoff) }
                    var dock: TeamDockHistoryReader.Sample?
                    if readRecent {
                        // 全部账号共用的官方账本只读一次。保留已停用渠道可查的历史。
                        var dockSources = combined.map { [$0] } ?? source
                        dockSources.append(contentsOf: apiLedgers.values)
                        let profiles = root.appendingPathComponent("profiles")
                        var extras = ((try? FileManager.default.contentsOfDirectory(at: profiles, includingPropertiesForKeys: nil)) ?? [])
                            .filter { apiLedgers[$0.lastPathComponent] == nil }
                        extras.append(root)
                        for folder in extras {
                            if let ledger = cache.ledger(folder) { dockSources.append(ledger) }
                        }
                        dock = await history.sample(ledgers: dockSources, home: shared, resetAt: resetForHistory, needsProject: readProject, now: Date())
                    }
                    cache.finishSample()
                    return (selected, TeamModelTotal.merged(source + Array(apiLedgers.values), catalog: catalog),
                            TeamModelTotal.merged(source, catalog: catalog), apiModels, apiLedgers, recent, dock, cache)
                }.value
                guard launcher?.sessions.sharedHome == shared, entries.map(\.id) == accounts.map(\.id) else {
                    lastRead = .distantPast
                    return
                }
                usageCache = cache
                accountUsage = selected
                if modelTotals != models { modelTotals = models }
                if officialModelTotals != officialModels { officialModelTotals = officialModels }
                if apiModelTotals != apiModels { apiModelTotals = apiModels }
                let juapiModels = apiModels[TeamJuAPISettings.providerID] ?? []
                if juapiModelTotals != juapiModels { juapiModelTotals = juapiModels }
                apiUsage = apiLedgers
                minuteRecords = recent
                if let dock {
                    dockSample = dock
                    if readProject && dockProjects != dock.projects.paths { dockProjects = dock.projects.paths }
                    updateDockReadings(Date())
                }
                updateMinuteUsage(Date())
            }
        }
        if panel?.isVisible == true || quotaMenuActive {
            let age = now.timeIntervalSince(lastQuota)
            let justCompletedOfficial = quotaMenuActive && age >= 20 && reading?.events.contains {
                $0.destination == "official" && $0.phase == "completed" && $0.at > lastQuota
            } == true
            if age > (quotaMenuActive ? 45 : 60) || justCompletedOfficial { refresh(sharedHome: shared) }
            if panel?.isVisible == true && now.timeIntervalSince(lastProfile) > 300 { refreshProfiles(sharedHome: shared) }
            if now.timeIntervalSince(lastJuAPI) > 60 { refreshJuAPI() }
            if now.timeIntervalSince(lastAPIQuota) > 120 { refreshAPIQuotas() }
        }
    }

    private var dockResetDate: Date? {
        let id = loginAccountID ?? accounts.first?.id
        guard let id, let value = quotas[id]?.limits.windows.first(where: { $0.windowDurationMins == 10080 })?.resetsAt, value.isFinite else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    func selectDockProject(_ path: String?) {
        dockProjectPath = path
        if let data = try? JSONEncoder().encode(path ?? "") { try? privateWrite(data, to: root.appendingPathComponent("panel-project.json")) }
        updateDockReadings(Date())
    }

    private func updateDockReadings(_ now: Date) {
        guard panelDock && panel?.isVisible == true else { return }
        let index = dockSample?.projects ?? TeamDockProjects()
        let recent = lanes.filter(\.running).sorted {
            ($0.event.openedAt ?? $0.event.at) > ($1.event.openedAt ?? $1.event.at)
        }.map(\.event) + receipts.sorted { $0.at > $1.at }
        let project = dockProjectPath ?? recent.lazy.compactMap { event in
            (event.parentID.flatMap { index.byThread[$0] }) ?? (event.taskID.flatMap { index.byThread[$0] })
        }.first ?? index.lastActive
        let minute = index.minute(records: dockSample?.recent, project: project, now: now)
        let resetAt = dockResetDate
        let current = resetAt.map { $0 > now && $0 == dockSample?.resetAt } ?? false
        let next = TeamDockReadings(allPerMinute: minute.all, projectPerMinute: minute.project,
                                    sinceReset: current ? dockSample?.total : nil, resetAt: resetAt, projectPath: project,
                                    sinceResetEstimated: current && dockSample?.estimated == true,
                                    sinceResetSource: current ? dockSample?.source : nil,
                                    allMinutePartial: minute.allPartial, projectMinutePartial: minute.projectPartial)
        if next != dockReadings { dockReadings = next }
    }

    func refresh() {
        guard let home = launcher?.sessions.sharedHome else { return }
        refresh(sharedHome: home)
        refreshProfiles(sharedHome: home)
        refreshJuAPI()
        refreshAPIQuotas()
    }

    func refreshMenuQuotas() {
        guard let home = launcher?.sessions.sharedHome else { return }
        reloadAPIQuotaChannels()
        refresh(sharedHome: home)
        refreshJuAPI()
        refreshAPIQuotas()
    }

    func refreshQuota(_ account: SavedAccount) {
        guard let home = launcher?.sessions.sharedHome else { return }
        refresh(sharedHome: home, only: account)
    }

    func publishReviewModel(_ revision: String, route: String = ReviewModelProfile.modelID) async throws {
        let sessions = launcher?.sessions ?? SessionStore()
        try await modelCatalogSync.publishReview(root: sessions.library.root, home: sessions.sharedHome,
                                                 account: sessions.active.accountID, revision: revision, route: route)
    }

    func refreshModelCatalog(force: Bool = false, provider: TeamAPIProvider? = nil, localOnly: Bool = false) {
        guard launcher != nil, networkPermitted || localOnly else { return }
        let request: CatalogRequest
        if localOnly { request = .local }
        else if let provider { request = .channel(provider) }
        else if force { request = .all }
        else {
            let elapsed = Date().timeIntervalSince(lastModelCatalogCheck)
            guard !catalogTaskActive, elapsed >= 60 || elapsed < -300 else { return }
            lastModelCatalogCheck = Date()
            request = .automatic
        }
        if !catalogQueue.contains(request) { catalogQueue.append(request) }
        guard !catalogTaskActive else { return }
        catalogTaskActive = true
        Task {
            defer {
                catalogTaskActive = false
                if modelCatalogRefreshing { modelCatalogRefreshing = false }
            }
            while !catalogQueue.isEmpty {
                let request = catalogQueue.removeFirst()
                guard let launcher else { catalogQueue.removeAll(); break }
                let home = launcher.sessions.sharedHome
                let account = launcher.sessions.active.accountID
                if request == .automatic {
                    guard await modelCatalogSync.needsRefresh(root: root, home: home, account: account) else { continue }
                }
                guard request == .local || networkPermitted else { continue }
                let local = request == .local || (request == .all && (try? BridgePolicy.read(root).enabled(.catalogSync)) == false)
                let channel: TeamAPIProvider?
                if case .channel(let selected) = request { channel = selected } else { channel = nil }
                if !modelCatalogRefreshing { modelCatalogRefreshing = true }
                let state = await modelCatalogSync.refresh(root: root, home: home, account: account,
                    force: request == .all, provider: channel, localOnly: local)
                guard launcher.sessions.sharedHome == home, launcher.sessions.active.accountID == account else {
                    if !catalogQueue.contains(.local) { catalogQueue.append(.local) }
                    continue
                }
                if modelCatalogState != state { modelCatalogState = state }
                juapiSettings = TeamJuAPISettings.read(root)
            }
        }
    }

    func refreshJuAPI() {
        guard networkPermitted else { return }
        guard juapiSettings.enabled, !juapiRefreshing,
              (try? BridgePolicy.read(root).enabled(.quotas)) != false else { return }
        reloadAPIQuotaChannels()
        juapiRefreshing = true; lastJuAPI = Date()
        Task {
            defer { juapiRefreshing = false }
            do {
                guard let channel = apiQuotaChannels.first(where: \.isJuAPIWallet) else {
                    juapiBalance = nil
                    juapiError = "当前渠道未接入 JuAPI 余额查询。"
                    return
                }
                let paths = TeamJuAPISettings.paths(root)
                let balance = try await JuAPIBalance.fetch(provider: TeamJuAPISettings.provider, paths: paths)
                guard channel.matchesCredential(root), TeamJuAPISettings.read(root).enabled else { return }
                juapiBalance = balance
                if let data = try? JSONEncoder().encode(balance) { try? privateWrite(data, to: paths.root.appendingPathComponent("balance.json")) }
                juapiError = nil
            } catch {
                juapiError = (error as? AppFailure)?.message ?? "JuAPI 余额暂不可读"
            }
        }
    }

    func reloadAPIQuotaChannels() {
        let next = TeamAPIQuotaChannel.list(root, juapi: juapiSettings)
        guard next != apiQuotaChannels else { return }
        let old = Dictionary(uniqueKeysWithValues: apiQuotaChannels.map { ($0.id, $0) })
        if old[TeamJuAPISettings.providerID]?.scope != next.first(where: { $0.provider == .juapi })?.scope {
            juapiBalance = nil
            juapiError = nil
            lastJuAPI = .distantPast
        }
        apiQuotaChannels = next
        apiQuotaSnapshots = Dictionary(uniqueKeysWithValues: next.compactMap { channel in
            let current = channel.scope == old[channel.id]?.scope ? apiQuotaSnapshots[channel.id] : nil
            return (current ?? channel.cached(root)).map { (channel.id, $0) }
        })
        apiQuotaErrors = apiQuotaErrors.filter { entry in
            next.contains { $0.id == entry.key && $0.scope == old[entry.key]?.scope }
        }
        lastAPIQuota = .distantPast
    }

    func refreshAPIQuotas(_ provider: TeamAPIProvider? = nil) {
        guard networkPermitted else { return }
        guard (try? BridgePolicy.read(root).enabled(.quotas)) != false else { return }
        reloadAPIQuotaChannels()
        if provider == nil { lastAPIQuota = Date() }
        for channel in apiQuotaChannels where provider == nil || channel.provider == provider {
            guard channel.enabled, let reader = channel.reader, channel.scope != nil,
                  refreshingAPIQuotas.insert(channel.id).inserted else { continue }
            Task {
                defer { refreshingAPIQuotas.remove(channel.id) }
                do {
                    let snapshot = try await reader.fetch(channel, root: root)
                    guard channel.matchesCredential(root) else { return }
                    apiQuotaSnapshots[channel.id] = snapshot
                    apiQuotaErrors[channel.id] = nil
                    channel.cache(snapshot, root: root)
                } catch {
                    guard channel.matchesCredential(root) else { return }
                    apiQuotaErrors[channel.id] = (error as? AppFailure)?.message ?? "额度查询暂不可用"
                }
            }
        }
    }

    func saveJuAPI(_ settings: TeamJuAPISettings, refreshDirectory: Bool) throws {
        let needsBalance = refreshDirectory || settings.enabled != juapiSettings.enabled
        try settings.save(root)
        juapiSettings = settings
        reloadAPIQuotaChannels()
        if settings.enabled && needsBalance { refreshJuAPI() }
        refreshModelCatalog(provider: refreshDirectory ? .juapi : nil, localOnly: !refreshDirectory)
    }

    func routeStatus(account: String) -> String {
        let rate = outputRates[account] ?? 0
        if rate >= 1 { return String(format: "≈ %.0f tok/s", rate) }
        let running = lanes.filter { $0.running && ($0.event.accountID ?? $0.event.providerID) == account }
        if running.contains(where: { $0.event.phase == "streaming" }) { return "暂未输出" }
        return running.isEmpty ? "空闲" : "连接中"
    }

    func waitingForUsage(_ route: String) -> Bool {
        lanes.contains { $0.running && $0.event.phase == "streaming" && ($0.event.accountID ?? $0.event.providerID) == route }
    }

    private func updateMinuteUsage(_ now: Date) {
        let next = minuteRecords.mapValues { TeamMinuteUsage(records: $0, now: now) }
        if next != minuteUsage { minuteUsage = next }
    }

    var visibleConversationNumbers: [String: String] { conversationNumbers }

    func showPerformancePopover(_ visible: Bool) {
        performancePopover = visible
        updatePerformance()
    }

    private func updatePerformance() {
        performance.setActive(panel?.isVisible == true && (performancePopover || !panelDock))
    }

    func visibility(_ pane: TeamPane) -> Binding<Bool> {
        Binding(get: { !self.hiddenPanes.contains(pane) }, set: { shown in
            if shown { self.hiddenPanes.remove(pane) } else { self.hiddenPanes.insert(pane) }
            if pane == .review { self.syncWestworldVisibility() }
            self.updatePerformance()
            self.savePreferences()
        })
    }

    func accountLabel(_ account: SavedAccount, index: Int) -> String {
        teamAccountLabel(account, index: index, planType: quotas[account.id]?.limits.planType, primaryAccount: loginAccountID)
    }

    func accountLabel(_ event: RouteEvent) -> String {
        if event.destination == "api" { return event.providerID.flatMap(TeamAPIProvider.init(rawValue:))?.displayName(root) ?? event.provider }
        guard let index = accounts.firstIndex(where: { $0.id == event.accountID }) else {
            return compactAccountName(event.accountName ?? "官方账号")
        }
        let account = accounts[index]
        return accountLabel(account, index: index)
    }

    private func refreshProfiles(sharedHome: URL) {
        guard networkPermitted else { return }
        guard !readingProfile, !accounts.isEmpty else { return }
        readingProfile = true; lastProfile = Date()
        let list = accounts
        Task {
            defer { readingProfile = false }
            let pool = OfficialAccountPool(root: root, authFile: sharedHome.appendingPathComponent("auth.json"))
            for account in list {
                do {
                    guard let choice = try pool.choices(target: account.id).first,
                          let value = try await SavedOfficialAccountReader.shared.profileUsage(choice, root: root, sharedHome: sharedHome) else {
                        profileErrors.insert(account.id)
                        continue
                    }
                    profileUsage[account.id] = value
                    profileErrors.remove(account.id)
                } catch { profileErrors.insert(account.id) }
            }
        }
    }
    private func refresh(sharedHome: URL, only account: SavedAccount? = nil) {
        guard networkPermitted else { return }
        guard !refreshing, !accounts.isEmpty else { return }
        refreshing = true
        if account == nil { lastQuota = Date() }
        let primary = loginAccountID
        let list = account.map { [$0] } ?? accounts.sorted { ($0.id == primary ? 0 : 1) < ($1.id == primary ? 0 : 1) }
        Task {
            defer { refreshingAccount = nil; refreshing = false }
            let pool = OfficialAccountPool(root: root, authFile: sharedHome.appendingPathComponent("auth.json"))
            for account in list {
                refreshingAccount = account.id
                do {
                    guard let choice = try pool.choices(target: account.id).first else { continue }
                    quotas[account.id] = try await SavedOfficialAccountReader.shared.quota(choice, root: root, sharedHome: sharedHome)
                    quotaErrors[account.id] = nil
                } catch is OfficialLoginRequired {
                    quotaErrors[account.id] = OfficialLoginRequired.message
                } catch {
                    quotaErrors[account.id] = (error as? AppFailure)?.message ?? "额度读取失败，保留上次数据"
                }
            }
        }
    }

    func useResetCredit(_ account: SavedAccount) {
        guard !resettingAccounts.contains(account.id), let shared = launcher?.sessions.sharedHome else { return }
        resettingAccounts.insert(account.id)
        resetMessages[account.id] = nil
        Task {
            defer { resettingAccounts.remove(account.id) }
            let file = root.appendingPathComponent("switcher/reset-attempt-" + account.id + ".json")
            do {
                let attempt: OfficialResetAttempt
                if FileManager.default.fileExists(atPath: file.path) {
                    attempt = try JSONDecoder().decode(OfficialResetAttempt.self, from: Data(contentsOf: file))
                } else {
                    attempt = OfficialResetAttempt(creditId: quotas[account.id]?.limits.resetCredits?.nextCredit?.id)
                    try privateWrite(JSONEncoder().encode(attempt), to: file)
                }
                let pool = OfficialAccountPool(root: root, authFile: shared.appendingPathComponent("auth.json"))
                guard let choice = try pool.choices(target: account.id).first else { throw AppFailure(message: "所选账号已移除") }
                _ = try await SavedOfficialAccountReader.shared.renewedCredentials(choice, root: root, sharedHome: shared)
                let outcome = try await SavedOfficialAccountReader.shared.consumeResetCredit(choice, root: root, sharedHome: shared, attempt: attempt)
                try FileManager.default.removeItem(at: file)
                resetMessages[account.id] = outcome.message
                quotas[account.id]?.limits.resetCredits = nil
                do {
                    quotas[account.id] = try await SavedOfficialAccountReader.shared.quota(choice, root: root, sharedHome: shared)
                    quotaErrors[account.id] = nil
                } catch { quotaErrors[account.id] = "重置结果已返回，额度暂未刷新" }
                if outcome == .reset || outcome == .alreadyRedeemed { await notifyReset(account.id) }
            } catch is OfficialLoginRequired {
                resetMessages[account.id] = OfficialLoginRequired.message
            } catch {
                resetMessages[account.id] = (error as? AppFailure)?.message ?? "重置结果尚未确认，可右键重试同一操作"
            }
        }
    }

    private func notifyReset(_ account: String) async {
        guard let port = managedRoutePort(root),
              let token = try? String(contentsOf: root.appendingPathComponent("profiles/official-multi/bridge-token"), encoding: .utf8) else { return }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/account/reset-notice")!)
        request.httpMethod = "POST"; request.timeoutInterval = 3
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["accountID": account])
        let session = URLSession(configuration: .ephemeral, delegate: ServiceRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let result = try? await session.data(for: request)
        if (result?.1 as? HTTPURLResponse)?.statusCode != 200 {
            resetMessages[account, default: "已重置"] += " · 请用新版 Team 重开以更新轮换状态"
        }
    }

    func launcherWindow() { NSApp.windows.first { $0.title == "Dora Hub Public" }?.makeKeyAndOrderFront(nil) }

    @Published private(set) var quotaPanelVisible = false

    func showWestworld() { westworld.show(from: panel) }

    private func syncWestworldVisibility() {
        westworld.setPreviewVisible(quotaPanelVisible && !panelDock && !hiddenPanes.contains(.review))
    }

    func showPanel() {
        if let panel { panel.orderFrontRegardless(); quotaPanelVisible = true; syncWestworldVisibility(); reload(); return }
        guard let launcher else { return }
        let value = NSPanel(contentRect: NSRect(x: 28, y: 110, width: 400, height: 485),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        value.title = "Dora Hub Public · 额度"; value.titleVisibility = .hidden; value.titlebarAppearsTransparent = true
        value.isRestorable = false
        value.hidesOnDeactivate = false; value.isMovableByWindowBackground = true; value.isReleasedWhenClosed = false
        value.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = NSHostingView(rootView: TeamQuotaPanel(monitor: self, launcher: launcher).teamSkinScope())
        host.sizingOptions = []
        value.contentView = host
        panel = value
        panelGeometry.didClose = { [weak self] in
            self?.quotaPanelVisible = false
            self?.syncWestworldVisibility()
            self?.updatePerformance()
        }
        applyLayout()
        value.orderFrontRegardless()
        quotaPanelVisible = true
        syncWestworldVisibility()
        reload()
    }

    func togglePin() { panelPinned.toggle(); applyLevel(); savePreferences() }
    func toggleDock() { panelDock.toggle(); performancePopover = false; applyLayout(); syncWestworldVisibility(); updatePerformance(); savePreferences() }
    private func applyLevel() {
        panel?.isFloatingPanel = panelPinned
        panel?.level = panelPinned ? .floating : .normal
    }
    private func applyLayout() {
        guard let panel else { return }
        applyLevel()
        panelGeometry.present(panel, dock: panelDock)
    }
    var panelPreferences: PanelPreferences {
        PanelPreferences(pinned: panelPinned, dock: panelDock, quotaShare: legacyQuotaShare, modelShare: legacyModelShare,
                         paneShares: paneShares, hiddenPanes: hiddenPanes, style: panelStyle, dockFields: dockFields, reviewPaneConfigured: true)
    }

    func resetPanelSizing() {
        legacyQuotaShare = nil; legacyModelShare = nil; paneShares = nil
        savePreferences()
    }

    func savePreferences() {
        if let data = try? JSONEncoder().encode(panelPreferences) { try? privateWrite(data, to: root.appendingPathComponent("panel-layout.json")) }
    }
}
