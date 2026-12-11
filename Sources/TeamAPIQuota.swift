import Foundation
import CoreFoundation
import Darwin

struct TeamAPIQuotaLine: Codable {
    enum Unit: String, Codable {
        case cny, usd, credits, tokens, units, percent

        func text(_ value: Double, abbreviated: Bool = false) -> String {
            let precision = self == .cny || self == .usd ? 2 : 0
            let digits = value.formatted(.number.precision(.fractionLength(precision)))
            switch self {
            case .cny: return "¥" + digits
            case .usd: return "$" + digits
            case .credits, .tokens:
                let number = abbreviated && value >= 1_000 && value < Double(Int64.max)
                    ? shortTokens(Int64(value)) : digits
                return number + (self == .credits ? " Credits" : " Tok")
            case .units: return value.formatted(.number.precision(.fractionLength(0...2)))
            case .percent: return digits + "%"
            }
        }
    }
    var title: String
    var amount: Double
    var unit: Unit
    var total: Double? = nil
    var until: Date? = nil
    var expiry = false

    var fraction: Double? {
        if let total, total > 0 { return max(0, amount / total) }
        return unit == .percent ? amount / 100 : nil
    }
}

struct TeamAPIQuotaSnapshot: Codable {
    var at = Date()
    var plan: String? = nil
    var detail: String? = nil
    var headline: String? = nil
    var lines: [TeamAPIQuotaLine]
}

struct TeamAPIQuotaChannel: Identifiable, Equatable {
    struct Scope: Codable, Equatable {
        var address: String
        var keyModified: Date
        var keyInode: UInt64
    }
    var provider: TeamAPIProvider
    var name: String
    var enabled: Bool
    var scope: Scope?
    var reader: TeamAPIQuotaReader?
    var portal: URL?
    var capability: String?
    var id: String { provider.id }
    var isJuAPIWallet: Bool { provider == .juapi && scope?.address == TeamAPIProvider.juapi.origin }

    static func list(_ root: URL, juapi: TeamJuAPISettings) -> [Self] {
        TeamAPIProvider.providers(root).compactMap { provider in
            let endpoint = try? provider.activeEndpoint(root)
            let base = endpoint?.base
            let scope = endpoint.flatMap { Self.scope(for: $0, provider: provider, root: root) }
            guard scope != nil || provider.isCustom || (provider == .juapi && juapi.enabled) else { return nil }
            let enabled = provider != .juapi || juapi.enabled
            let reader = base.flatMap { TeamAPIQuotaReader.forAddress($0) }
            let portal: String?
            let capability: String?
            switch base {
            case TeamAPIProvider.stepPlanOrigin, "https://api.stepfun.com/step_plan":
                portal = "https://platform.stepfun.com/step-plan"; capability = "Step 5 · StepAudio 语音"
            case "https://api.stepfun.ai/step_plan", "https://api.stepfun.ai/step_plan/v1":
                portal = "https://platform.stepfun.ai/step-plan"; capability = "Step 5 · StepAudio 语音"
            case TeamAPIQuotaReader.bigModelAddress:
                portal = "https://bigmodel.cn/usercenter"; capability = "CogVideoX 视频"
            case TeamAPIQuotaReader.glmAddress:
                portal = "https://bigmodel.cn/usercenter"; capability = "GLM Coding Plan"
            case TeamAPIProvider.arkOrigin:
                portal = "https://console.volcengine.com/ark"; capability = "视频生成"
            case TeamAPIProvider.nowcoding.origin:
                portal = provider.quotaURL?.absoluteString; capability = nil
            case TeamAPIProvider.deepseek.origin:
                portal = "https://platform.deepseek.com/usage"; capability = nil
            case TeamAPIProvider.juapi.origin:
                portal = "https://www.juapi.net"; capability = nil
            case TeamAPIProvider.cehwa.origin:
                portal = "https://router.cehwa.com"; capability = nil
            default:
                if reader == .minimax {
                    portal = URL(string: base ?? "")?.host == "api.minimax.io"
                        ? "https://platform.minimax.io/console/usage" : "https://platform.minimax.cn/console/usage"
                } else { portal = nil }
                capability = nil
            }
            return Self(provider: provider, name: provider.displayName(root), enabled: enabled, scope: scope,
                        reader: reader, portal: portal.flatMap(URL.init(string:)), capability: capability)
        }
    }

    static func scope(for endpoint: TeamAPIEndpoint, provider: TeamAPIProvider, root: URL) -> Scope? {
        let keyFile = endpoint.keyFile(provider, root)
        var metadata = stat()
        // 后台刷新只核对应用私有凭据的文件版本。
        let result = keyFile.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return fstatat(AT_FDCWD, path, &metadata, 0)
        }
        guard result == 0, metadata.st_size > 0 else { return nil }
        let stamp = metadata.st_mtimespec
        let date = Date(timeIntervalSince1970: Double(stamp.tv_sec) + Double(stamp.tv_nsec) / 1_000_000_000)
        return Scope(address: endpoint.base, keyModified: date, keyInode: metadata.st_ino)
    }

    func matchesCredential(_ root: URL) -> Bool {
        guard let scope, let endpoint = try? provider.activeEndpoint(root) else { return false }
        return Self.scope(for: endpoint, provider: provider, root: root) == scope
    }

    private struct Cached: Codable {
        var scope: Scope
        var snapshot: TeamAPIQuotaSnapshot
    }

    private func cacheFile(_ root: URL) -> URL { provider.paths(root).root.appendingPathComponent("panel-quota.json") }

    func cached(_ root: URL) -> TeamAPIQuotaSnapshot? {
        guard let scope, let data = try? Data(contentsOf: cacheFile(root)),
              let cache = try? JSONDecoder().decode(Cached.self, from: data), cache.scope == scope else { return nil }
        var snapshot = cache.snapshot
        if reader == .minimax {
            snapshot.lines = snapshot.lines.filter { $0.title == "每周" }
            guard !snapshot.lines.isEmpty else { return nil }
            snapshot.detail = TeamAPIQuotaReader.miniMaxQuotaSource
        }
        return snapshot
    }
    func cache(_ value: TeamAPIQuotaSnapshot, root: URL) {
        guard let scope, let data = try? JSONEncoder().encode(Cached(scope: scope, snapshot: value)) else { return }
        try? privateWrite(data, to: cacheFile(root))
    }
}

enum TeamAPIQuotaReader: String {
    case deepseek, nowCoding, step, glm, bigModel, cehwa, minimax

    static let glmAddress = "https://open.bigmodel.cn/api/v1"
    static let bigModelAddress = "https://open.bigmodel.cn/api/paas/v4"

    static let miniMaxQuotaSource = "此 API Key 的 M Plan 周额度"
    private static let miniMaxOrigins = ["https://api.minimax.cn": "https://www.minimax.cn",
                                         "https://api.minimaxi.com": "https://www.minimax.cn",
                                         "https://api.minimax.io": "https://www.minimax.io"]
    private static func miniMaxOrigin(_ base: String) -> String? {
        let origin = base.hasSuffix("/v1") ? String(base.dropLast(3)) : base
        return miniMaxOrigins[origin]
    }

    static func forAddress(_ base: String) -> Self? {
        if miniMaxOrigin(base) != nil { return .minimax }
        if ["https://api.stepfun.com/step_plan", TeamAPIProvider.stepPlanOrigin,
            "https://api.stepfun.ai/step_plan", "https://api.stepfun.ai/step_plan/v1"].contains(base) { return .step }
        if ["https://open.bigmodel.cn/api/coding/paas/v4", "https://open.bigmodel.cn/api/anthropic"].contains(base) {
            return .glm
        }
        switch base {
        case TeamAPIProvider.deepseek.origin: return .deepseek
        case TeamAPIProvider.nowcoding.origin: return .nowCoding
        case glmAddress: return .glm
        case bigModelAddress: return .bigModel
        case TeamAPIProvider.cehwa.origin: return .cehwa
        default: return nil
        }
    }

    private func endpoint(base: String) -> String {
        switch self {
        case .deepseek: return "https://api.deepseek.com/user/balance"
        case .nowCoding: return "https://api.nowcoding.cn/v1/usage"
        case .step: return base + (base.hasSuffix("/v1") ? "/usage" : "/v1/usage")
        case .glm: return "https://open.bigmodel.cn/api/monitor/usage/quota/limit"
        case .bigModel: return "https://open.bigmodel.cn/api/biz/account/query-customer-account-report"
        case .cehwa: return TeamAPIProvider.cehwa.origin + "/dashboard/billing/subscription"
        case .minimax: return (Self.miniMaxOrigin(base) ?? "https://www.minimax.cn") + "/v1/token_plan/remains"
        }
    }

    func fetch(_ channel: TeamAPIQuotaChannel, root: URL) async throws -> TeamAPIQuotaSnapshot {
        guard channel.enabled, channel.reader == self, channel.matchesCredential(root) else {
            throw AppFailure(message: "渠道地址或凭据已更新。")
        }
        let credential = try channel.provider.credential(root)
        guard credential.base == channel.scope?.address, channel.matchesCredential(root) else {
            throw AppFailure(message: "渠道地址或凭据已更新。")
        }
        let environment = ProcessInfo.processInfo.environment
        let fixture: URL?
        if environment["CODEX_API_TEST_HOME"] == root.path,
           let local = environment["CODEX_API_TEST_SERVICES_BASE"].flatMap(URL.init(string:)),
           local.scheme == "http", local.host == "127.0.0.1", local.user == nil, local.password == nil {
            fixture = local.appendingPathComponent(rawValue)
        } else {
            fixture = nil
        }
        if self == .cehwa {
            let usageURL = URL(string: TeamAPIProvider.cehwa.origin + "/dashboard/billing/usage")!
            let statusURL = URL(string: "https://router.cehwa.com/api/status")!
            async let subscription = request(fixture?.appendingPathComponent("subscription") ?? URL(string: endpoint(base: credential.base))!, key: credential.key)
            async let usage = request(fixture?.appendingPathComponent("usage") ?? usageURL, key: credential.key)
            async let status = try? request(fixture?.appendingPathComponent("status") ?? statusURL, key: "")
            return try await cehwa(subscription: subscription, usage: usage, status: status)
        }
        return try await parse(request(fixture ?? URL(string: endpoint(base: credential.base))!, key: credential.key))
    }

    private func request(_ url: URL, key: String) async throws -> [String: Any] {
        let response = try await ServiceHTTP.request(url, token: key, bareAuthorization: self == .glm,
                                                     headers: ["User-Agent": "DoraHubPublic"])
        guard (200..<300).contains(response.code) else {
            throw AppFailure(message: "额度查询 HTTP \(response.code)")
        }
        return response.object
    }

    func parse(_ object: [String: Any]) throws -> TeamAPIQuotaSnapshot {
        let result: TeamAPIQuotaSnapshot
        switch self {
        case .deepseek: result = deepSeek(object)
        case .nowCoding: result = nowCoding(object)
        case .step: result = step(object)
        case .minimax: result = miniMax(object)
        case .glm:
            let value = try DirectServiceQuota.zhipu(object)
            let lines = [value.primary, value.secondary].compactMap { $0 }.map { window in
                TeamAPIQuotaLine(title: window.windowDurationMins == 300 ? "5 小时" : "周",
                                 amount: window.remaining, unit: .percent,
                                 until: window.resetsAt.map(Date.init(timeIntervalSince1970:)))
            }
            result = TeamAPIQuotaSnapshot(plan: value.plan, detail: value.detail, lines: lines)
        case .bigModel:
            let value = try ProviderBalance.parse(host: "open.bigmodel.cn", object: object)
            var lines = [TeamAPIQuotaLine(title: "可用余额", amount: value.available, unit: .cny)]
            if let used = value.used, used.isFinite { lines.append(.init(title: "累计消费", amount: used, unit: .cny)) }
            result = TeamAPIQuotaSnapshot(lines: lines)
        case .cehwa: throw AppFailure(message: "词花账单需要订阅和用量两项回执。")
        }
        guard !result.lines.isEmpty, result.lines.allSatisfy({ $0.amount.isFinite }) else {
            throw AppFailure(message: "服务暂未返回可读取的额度。")
        }
        return result
    }

    func cehwa(subscription: [String: Any], usage: [String: Any], status: [String: Any]?) throws -> TeamAPIQuotaSnapshot {
        guard subscription["object"] as? String == "billing_subscription", usage["object"] as? String == "list",
              let limit = number(subscription["hard_limit_usd"]), limit >= 0,
              let hundredths = number(usage["total_usage"]), hundredths >= 0 else {
            throw AppFailure(message: "词花未返回可读取的账单。")
        }
        let currency = (status?["data"] as? [String: Any])?["quota_display_type"] as? String
        let unit: TeamAPIQuotaLine.Unit = currency == "CNY" ? .cny : currency == "USD" ? .usd : .units
        let used = hundredths / 100
        let spend = TeamAPIQuotaLine(title: "渠道累计", amount: used, unit: unit)
        let note = unit == .units ? "金额按站点额度单位显示" : nil
        if limit == 100_000_000 {
            return TeamAPIQuotaSnapshot(detail: note, headline: "Key 不限额", lines: [spend])
        }
        let remaining = TeamAPIQuotaLine(title: "可用额度", amount: limit - used, unit: unit,
                                        until: time(subscription["access_until"]), expiry: true)
        return TeamAPIQuotaSnapshot(detail: note, lines: [remaining, spend])
    }

    private func deepSeek(_ object: [String: Any]) -> TeamAPIQuotaSnapshot {
        let rows = object["balance_infos"] as? [[String: Any]] ?? []
        let lines = rows.flatMap { row -> [TeamAPIQuotaLine] in
            guard let currency = row["currency"] as? String, ["CNY", "USD"].contains(currency),
                  let available = number(row["total_balance"]) else { return [] }
            let unit: TeamAPIQuotaLine.Unit = currency == "CNY" ? .cny : .usd
            return [TeamAPIQuotaLine(title: "可用余额", amount: available, unit: unit)]
                + [("赠金", "granted_balance"), ("充值余额", "topped_up_balance")].compactMap { label, key in
                    number(row[key]).map { TeamAPIQuotaLine(title: label, amount: $0, unit: unit) }
                }
        }
        return TeamAPIQuotaSnapshot(detail: object["is_available"] as? Bool == false ? "账户当前不可调用" : nil, lines: lines)
    }

    private func nowCoding(_ object: [String: Any]) -> TeamAPIQuotaSnapshot {
        let usage = object["usage"] as? [String: Any] ?? [:], limits = object["limits"] as? [String: Any] ?? [:]
        let monthly = limits["monthly"] as? [String: Any] ?? [:], spend = usage["spend"] as? [String: Any] ?? [:]
        let plan = object["plan"] as? String
        let expiry = time(object["expires_at"])
        let windows = [("5 小时", "h5"), ("周", "week"), ("月", "month")].compactMap { label, key -> TeamAPIQuotaLine? in
            guard let total = number(monthly[key]), total > 0,
                  let used = number(spend[key]), used >= 0 else { return nil }
            return .init(title: label, amount: max(0, total - used), unit: .units, total: total)
        }
        if plan == "monthly", !windows.isEmpty {
            return TeamAPIQuotaSnapshot(plan: "月套餐", detail: expiry.map { "套餐到期 " + dateLabel($0) }, lines: windows)
        }
        let lines = [("剩余 Token", "tokens", TeamAPIQuotaLine.Unit.tokens), ("剩余调用", "requests", .units)].compactMap { label, key, unit -> TeamAPIQuotaLine? in
            guard let total = number(limits[key]), total > 0,
                  let used = number(usage[key]), used >= 0 else { return nil }
            return .init(title: label, amount: max(0, total - used), unit: unit, total: total)
        }
        return TeamAPIQuotaSnapshot(detail: expiry.map { "套餐到期 " + dateLabel($0) }, lines: lines)
    }

    private func miniMax(_ object: [String: Any]) -> TeamAPIQuotaSnapshot {
        guard let status = object["base_resp"] as? [String: Any], number(status["status_code"]) == 0,
              let rows = object["model_remains"] as? [[String: Any]],
              let shared = rows.first(where: { $0["model_name"] as? String == "general" }) else {
            return TeamAPIQuotaSnapshot(lines: [])
        }
        guard let amount = number(shared["current_weekly_remaining_percent"]),
              (0...100).contains(amount) else { return TeamAPIQuotaSnapshot(lines: []) }
        let week = TeamAPIQuotaLine(title: "每周", amount: amount, unit: .percent,
                                    until: time(shared["weekly_end_time"]))
        return TeamAPIQuotaSnapshot(plan: "MiniMax M Plan", detail: Self.miniMaxQuotaSource, lines: [week])
    }

    private func step(_ object: [String: Any]) -> TeamAPIQuotaSnapshot {
        let plan = object["plan"] as? [String: Any] ?? [:]
        let quota = object["quota"] as? [String: Any] ?? [:]
        let buckets = quota["credit_buckets"] as? [[String: Any]] ?? []
        let now = Date().timeIntervalSince1970
        var lines = buckets.compactMap { bucket -> TeamAPIQuotaLine? in
            guard bucket["unsupported"] as? Bool != true else { return nil }
            if let expiry = number(bucket["expires_at_ms"]), expiry > 0 {
                let seconds = expiry > 10_000_000_000 ? expiry / 1000 : expiry
                if seconds <= now { return nil }
            }
            if let reset = number(bucket["resets_at_ms"]), reset > 0 {
                let seconds = reset > 10_000_000_000 ? reset / 1000 : reset
                if seconds <= now { return nil }
            }
            guard let remaining = number(bucket["remaining"]), remaining >= 0 else { return nil }
            let kind = bucket["type"] as? String ?? "额度池"
            let label = kind == "subscription" ? "订阅额度" : kind == "topup" ? "加油包" : "其他赠额"
            let reset = time(bucket["resets_at_ms"])
            return .init(title: label, amount: remaining, unit: .credits, total: number(bucket["total"]),
                         until: reset ?? time(bucket["expires_at_ms"]), expiry: reset == nil)
        }
        let subscriptionInfo = plan["subscription"] as? [String: Any]
        let subscriptionEnd = time(subscriptionInfo?["expires_at_ms"])
        let subscription = lines.filter { $0.title == "订阅额度" }
        let matching = buckets.filter { bucket in
            subscriptionEnd != nil && bucket["type"] as? String == "subscription" &&
            time(bucket["expires_at_ms"]) == subscriptionEnd &&
            bucket["unsupported"] as? Bool != true && (time(bucket["resets_at_ms"]) ?? .distantFuture) > Date() &&
            (number(bucket["remaining"]) ?? -1) >= 0 && (number(bucket["total"]) ?? 0) > 0
        }
        let matchingTotal = matching.reduce(0) { $0 + (number($1["total"]) ?? 0) }
        let baseline = matchingTotal > 0 && subscriptionEnd.map({ $0 > Date() }) == true
            ? matchingTotal : subscription.reduce(0) { $0 + ($1.total ?? 0) }
        if baseline > 0 {
            let available = lines.reduce(0) { $0 + $1.amount }
            let nextReset = lines.filter { !$0.expiry }.compactMap(\.until).min()
            let expiry = subscriptionEnd ?? subscription.filter(\.expiry).compactMap(\.until).min()
            let line = TeamAPIQuotaLine(title: "可用余额", amount: available, unit: .credits, total: baseline,
                                        until: nextReset ?? expiry, expiry: nextReset == nil && expiry != nil)
            lines.insert(line, at: 0)
        }
        for row in quota["windows"] as? [[String: Any]] ?? [] where row["limited"] as? Bool == true {
            guard let id = row["id"] as? String, let used = number(row["used_percent"]),
                  (0...100).contains(used), let title = ["five_hour": "5 小时", "weekly": "每周"][id] else { continue }
            lines.append(.init(title: title, amount: 100 - used, unit: .percent, until: time(row["resets_at_ms"])))
        }
        return TeamAPIQuotaSnapshot(plan: (plan["name"] as? String).map { String($0.prefix(80)) },
                                    detail: quota["allowed"] as? Bool == false ? "套餐当前不可调用" : nil, lines: lines)
    }

    private func number(_ value: Any?) -> Double? {
        let amount: Double?
        if let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() { amount = value.doubleValue }
        else if let value = value as? String { amount = Double(value) }
        else { amount = nil }
        return amount.flatMap { $0.isFinite ? $0 : nil }
    }
    private func time(_ value: Any?) -> Date? {
        guard let value = number(value), value > 0, value < 32_503_680_000_000 else { return nil }
        return Date(timeIntervalSince1970: value > 10_000_000_000 ? value / 1000 : value)
    }
    private func dateLabel(_ date: Date) -> String { date.formatted(date: .abbreviated, time: .shortened) }
}
