import Foundation
import Network

// Waiting time is measured from the upstream request, independently of SSE heartbeats.
func rotationInterval(_ key: String, _ standard: TimeInterval) -> TimeInterval {
    let env = ProcessInfo.processInfo.environment
    if env["CODEX_API_TEST_HOME"] != nil, let value = env[key].flatMap(Double.init), value.isFinite, value > 0 { return value }
    return standard
}

final class RotationRecovery: @unchecked Sendable {
    struct Probe { let route: String; let keys: Set<String> }
    private struct Watch { var keys: Set<String>; var due: Date }
    private let lock = NSLock()
    private var watches: [String: Watch] = [:]
    private let path = NWPathMonitor()
    private let interval = rotationInterval("CODEX_API_TEST_PROBE_INTERVAL", 240)

    var hasPending: Bool { lock.lock(); defer { lock.unlock() }; return !watches.isEmpty }

    func start(on queue: DispatchQueue) { path.start(queue: queue) }

    func watch(_ route: String, key: String) {
        lock.lock(); defer { lock.unlock() }
        if watches[route] == nil { watches[route] = Watch(keys: [], due: Date().addingTimeInterval(interval)) }
        watches[route]?.keys.insert(key)
    }

    func due(active: Set<String>) -> [Probe] {
        lock.lock(); defer { lock.unlock() }
        watches = watches.filter { active.contains($0.key) }
        let now = Date()
        let due = watches.filter { $0.value.due <= now }
        for route in due.keys { watches[route]?.due = now.addingTimeInterval(interval) }
        return due.map { Probe(route: $0.key, keys: $0.value.keys) }
    }

    func recovered(_ route: String) {
        lock.lock(); defer { lock.unlock() }
        watches.removeValue(forKey: route)
    }

    func networkHealthy(alternatives: [URL]) async -> Bool {
        guard path.currentPath.status == .satisfied else { return false }
        return await withTaskGroup(of: Bool.self) { group in
            for url in Set(alternatives) { group.addTask { await Self.http(url, method: "HEAD") != nil } }
            for await reachable in group where reachable { group.cancelAll(); return true }
            return false
        }
    }

    // No prompt, token usage, retry of a generation request, or cross-origin redirect.
    static func http(_ url: URL, method: String = "GET", key: String? = nil) async -> (Int, Data)? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = method
        if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        let configuration = url.host == "chatgpt.com" ? URLSessionConfiguration.ephemeral : externalAPISessionConfiguration()
        let session = URLSession(configuration: configuration, delegate: ServiceRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(for: request), let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
        return (status, data)
    }
}

extension Bridge {
    func officialAutoCandidates(_ model: String) -> [String] {
        let saved = (try? Data(contentsOf: libraryRoot.appendingPathComponent("switcher/accounts.json")))
            .flatMap { try? JSONDecoder().decode([SavedAccount].self, from: $0) } ?? []
        let settings = OfficialRoutingSettings.read(libraryRoot)
        guard settings.enabled else { return [] }
        return settings.ordered(saved).filter {
            !settings.excluded.contains($0.id) && knownOfficialModels(libraryRoot, account: $0.id)?.contains(model) != false
        }.map { "official/" + $0.id + "/" + model }
    }

    func pollRotation() {
        guard rotationRecovery.hasPending,
              let policy = try? BridgePolicy.read(libraryRoot), policy.enabled(.quotas), policy.enabled(.official) else { return }
        let shared = authFile?.deletingLastPathComponent() ?? libraryRoot
        let slugs = officialCatalog(shared).compactMap { $0["slug"] as? String }
        let allowed = Set(slugs.flatMap(officialAutoCandidates))
        let probes = rotationRecovery.due(active: allowed)
        let byAccount = Dictionary(grouping: probes) { (try? officialRoute($0.route))?.account ?? "" }
        for (id, entries) in byAccount where !id.isEmpty {
            Task {
                let account = try? officialAccounts.choices(target: id, respectCooldown: false).first
                let snapshot: OfficialQuotaSnapshot?
                if let account { snapshot = try? await SavedOfficialAccountReader.shared.quota(account, root: libraryRoot, sharedHome: shared) }
                else { snapshot = nil }
                let hasQuota = snapshot.map { !$0.limits.windows.isEmpty && $0.limits.windows.allSatisfy { $0.remaining > 0 } } ?? false
                let interval = rotationInterval("CODEX_API_TEST_PROBE_INTERVAL", 240) + rotationInterval("CODEX_API_TEST_ROTATION_TICK", 5)
                for probe in entries {
                    if hasQuota {
                        for key in probe.keys { automatic.recoveredIfUnrestricted(key) }
                        rotationRecovery.recovered(probe.route)
                    } else {
                        for key in probe.keys { automatic.deferRecovery(key, interval: interval) }
                    }
                }
            }
        }
    }

    func rotationNetworkHealthy() async -> Bool {
        await rotationRecovery.networkHealthy(alternatives: [officialResponsesURL("/models")])
    }
}
