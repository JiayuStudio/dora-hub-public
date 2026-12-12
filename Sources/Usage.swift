import Foundation
import CoreFoundation
import CryptoKit
import Darwin

enum UsageTokenField: Int, Codable, CaseIterable {
    case input, output, cached, cacheWrite, reasoning

    var mask: Int { 1 << rawValue }
}

struct TokenUsage: Codable, Hashable {
    var input: Int64 = 0
    var output: Int64 = 0
    var cached: Int64 = 0
    var cacheWrite: Int64 = 0
    var reasoning: Int64 = 0
    var total: Int64 = 0
    private var reportedFields: Int?

    init() {}
    init?(_ value: [String: Any]) {
        let input = Self.count(value["input_tokens"] ?? value["prompt_tokens"])
        let output = Self.count(value["output_tokens"] ?? value["completion_tokens"])
        if let total = Self.count(value["total_tokens"]) { self.total = total }
        else if let input, let output {
            let (sum, overflow) = input.addingReportingOverflow(output)
            guard !overflow else { return nil }
            total = sum
        } else { return nil }
        let detail = (value["input_tokens_details"] ?? value["prompt_tokens_details"]) as? [String: Any]
        let outputDetail = (value["output_tokens_details"] ?? value["completion_tokens_details"]) as? [String: Any]
        set(input, for: .input)
        set(output, for: .output)
        set(Self.count(detail?["cached_tokens"] ?? value["prompt_cache_hit_tokens"]), for: .cached)
        set(Self.count(detail?["cache_write_tokens"]), for: .cacheWrite)
        set(Self.count(outputDetail?["reasoning_tokens"]), for: .reasoning)
        reportedFields = reportedFields ?? 0
    }

    private static func count(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.int64Value >= 0, number == NSNumber(value: number.int64Value) else { return nil }
        return number.int64Value
    }

    private mutating func set(_ amount: Int64?, for field: UsageTokenField) {
        guard let amount else { return }
        self[keyPath: Self.keyPath(for: field)] = amount
        reportedFields = (reportedFields ?? 0) | field.mask
    }

    private static func keyPath(for field: UsageTokenField) -> WritableKeyPath<Self, Int64> {
        switch field {
        case .input: return \.input
        case .output: return \.output
        case .cached: return \.cached
        case .cacheWrite: return \.cacheWrite
        case .reasoning: return \.reasoning
        }
    }

    func value(for field: UsageTokenField) -> Int64 { self[keyPath: Self.keyPath(for: field)] }

    func reports(_ field: UsageTokenField) -> Bool {
        if let reportedFields { return (reportedFields & field.mask) != 0 }
        // 旧版回执要求输入和输出存在，其余字段的零值无法区分缺报。
        return field == .input || field == .output || value(for: field) > 0
    }
    mutating func add(_ other: TokenUsage) {
        input += other.input; output += other.output; cached += other.cached
        cacheWrite += other.cacheWrite; reasoning += other.reasoning; total += other.total
    }
    func adding(_ other: TokenUsage) -> TokenUsage {
        var total = self
        total.add(other)
        return total
    }
}

struct UsageRecord: Codable, Hashable {
    var at: Date
    var model: String
    var conversation: String?
    var tokens: TokenUsage?
    var status: String
}

struct UsageLedger: Codable {
    var startedAt = Date()
    var updatedAt = Date()
    var requests = 0
    var missingUsage = 0
    var failures = 0
    var totals = TokenUsage()
    var models: [String: TokenUsage] = [:]
    var requestsByID: [String: UsageRecord] = [:]
    var latest: UsageRecord?
    var conversations: [String: TokenUsage] = [:]
    var recent: [UsageRecord]?

    // 带请求 ID 的回执已有明细。旧桥的匿名回执只有总数，单独保留八天的分钟计数。
    var anonymousMinutes: [String: Int64]?
    var anonymousLegacyUntil: Date?
    var anonymousDetails: [String: UsageDetail]?

    func resetTokens(from start: Date, to now: Date) -> Int64? {
        guard start <= now, now.timeIntervalSince(start) <= 8 * 86400 else { return nil }
        let oldBoundary = anonymousMinutes == nil && requests > requestsByID.count ? updatedAt : anonymousLegacyUntil
        guard oldBoundary.map({ $0 < start }) ?? true else { return nil }
        let first = Int64(start.timeIntervalSince1970 / 60), last = Int64(now.timeIntervalSince1970 / 60)
        let anonymous = (anonymousMinutes ?? [:]).reduce(Int64(0)) { sum, entry in
            guard let key = Int64(entry.key), (first...last).contains(key) else { return sum }
            return sum + entry.value
        }
        return requestsByID.values.reduce(anonymous) { sum, item in
            sum + (item.at >= start && item.at <= now ? item.tokens?.total ?? 0 : 0)
        }
    }

    mutating func noteAnonymousUsage(_ total: Int64, at date: Date, archived: Int64 = 0) {
        if anonymousMinutes == nil {
            if requests > requestsByID.count { anonymousLegacyUntil = updatedAt }
            anonymousMinutes = [:]
        }
        let bucket = Int64(date.timeIntervalSince1970 / 60)
        if anonymousMinutes?[String(bucket)] == nil {
            let cutoff = bucket - 8 * 1440
            anonymousMinutes = anonymousMinutes?.filter { (Int64($0.key) ?? 0) >= cutoff }
            anonymousDetails = anonymousDetails?.filter { (Int64($0.key) ?? 0) >= cutoff }
        }
        let key = String(bucket)
        let previous = max(anonymousMinutes?[key] ?? 0, archived)
        anonymousMinutes?[key] = previous + total
    }

    mutating func noteAnonymousDetails(_ tokens: TokenUsage?, at date: Date, archived: UsageDetail?) {
        if anonymousDetails == nil { anonymousDetails = [:] }
        let bucket = String(Int64(date.timeIntervalSince1970 / 60))
        if let archived, archived.requestCount > (anonymousDetails?[bucket]?.requestCount ?? 0) {
            anonymousDetails?[bucket] = archived
        }
        anonymousDetails?[bucket, default: UsageDetail()].record(tokens)
    }

    func records(since cutoff: Date) -> [UsageRecord] {
        if let recent { return recent.filter { $0.at > cutoff } }
        var records = requestsByID.values.filter { $0.at > cutoff }
        if let latest, latest.at > cutoff, !records.contains(latest) { records.append(latest) }
        return records
    }
}

struct UsageDetail: Codable, Equatable {
    private(set) var tokens = TokenUsage()
    private(set) var reported = 0
    private(set) var unreported = 0
    private var fieldReports: [UsageTokenField: Int] = [:]

    func count(for field: UsageTokenField) -> Int { fieldReports[field, default: 0] }

    mutating func record(_ report: TokenUsage?) {
        guard let report else { unreported += 1; return }
        reported += 1
        tokens.add(report)
        for field in UsageTokenField.allCases where report.reports(field) {
            fieldReports[field, default: 0] += 1
        }
    }

    mutating func add(_ other: UsageDetail, removing previous: UsageDetail = UsageDetail()) {
        tokens.input += other.tokens.input - previous.tokens.input
        tokens.output += other.tokens.output - previous.tokens.output
        tokens.cached += other.tokens.cached - previous.tokens.cached
        tokens.cacheWrite += other.tokens.cacheWrite - previous.tokens.cacheWrite
        tokens.reasoning += other.tokens.reasoning - previous.tokens.reasoning
        tokens.total += other.tokens.total - previous.tokens.total
        reported += other.reported - previous.reported
        unreported += other.unreported - previous.unreported
        for field in UsageTokenField.allCases {
            fieldReports[field, default: 0] += other.count(for: field) - previous.count(for: field)
        }
    }

    var requestCount: Int { reported + unreported }
}

struct TeamMinuteUsage: Equatable {
    var tokens = TokenUsage()
    var unreported = 0

    init(records: [UsageRecord], now: Date) {
        let cutoff = now.addingTimeInterval(-60)
        for record in records where record.at > cutoff && record.at <= now {
            if let usage = record.tokens { tokens.add(usage) }
            else { unreported += 1 }
        }
    }
}

struct UsageAnonymousHistory: Codable, Equatable {
    static let retentionDays = 400
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    private(set) var days: [String: Int64] = [:]
    private(set) var minutes: [String: Int64] = [:]
    private(set) var dayDetails: [String: UsageDetail]?
    private(set) var minuteDetails: [String: UsageDetail]?
    private var sealedBefore: Int64?
    private var legacyThrough: Date?

    private static func dayKey(_ date: Date) -> String {
        String(Int64(calendar.startOfDay(for: date).timeIntervalSince1970))
    }

    mutating func merge(_ ledger: UsageLedger, at now: Date) {
        let oldestDay = Self.calendar.date(byAdding: .day, value: 1 - Self.retentionDays,
                                          to: Self.calendar.startOfDay(for: now)) ?? now
        var records = ledger.recent ?? []
        if let latest = ledger.latest, !records.contains(latest) { records.append(latest) }
        if let source = ledger.anonymousMinutes {
            for (key, total) in source {
                guard let bucket = Int64(key), bucket >= (sealedBefore ?? .min), total > (minutes[key] ?? 0) else { continue }
                let date = Date(timeIntervalSince1970: Double(bucket) * 60)
                guard (oldestDay...now).contains(date) else { continue }
                days[Self.dayKey(date), default: 0] += total - (minutes[key] ?? 0)
                minutes[key] = total
            }
            for record in records where record.tokens?.total == 0 && (oldestDay...now).contains(record.at) {
                noteKnownZero(at: record.at)
            }
        } else {
            // 只有分钟计数尚未出现的旧账，才从近时回执补录匿名用量。
            let identified = Set(ledger.requestsByID.values)
            for record in records where record.at > (legacyThrough ?? .distantPast) && (oldestDay...now).contains(record.at) {
                guard !identified.contains(record), let total = record.tokens?.total, total >= 0 else { continue }
                days[Self.dayKey(record.at), default: 0] += total
            }
            if let newest = records.map(\.at).filter({ $0 <= now }).max(), newest > (legacyThrough ?? .distantPast) {
                legacyThrough = newest
            }
        }
        for (key, detail) in ledger.anonymousDetails ?? [:] {
            guard let bucket = Int64(key), bucket >= (sealedBefore ?? .min) else { continue }
            let date = Date(timeIntervalSince1970: Double(bucket) * 60)
            let previous = minuteDetails?[key] ?? UsageDetail()
            guard (oldestDay...now).contains(date), detail.requestCount > previous.requestCount else { continue }
            if dayDetails == nil { dayDetails = [:] }
            if minuteDetails == nil { minuteDetails = [:] }
            dayDetails?[Self.dayKey(date), default: UsageDetail()].add(detail, removing: previous)
            minuteDetails?[key] = detail
        }
        // 分钟只用于与旧桥重复读取时去重。封存后只保留日期和用量。
        let floor = Int64(now.timeIntervalSince1970 / 60) - 9 * 1440
        if minutes.keys.contains(where: { (Int64($0) ?? .min) < floor }) ||
            minuteDetails?.keys.contains(where: { (Int64($0) ?? .min) < floor }) == true {
            minutes = minutes.filter { (Int64($0.key) ?? .min) >= floor }
            minuteDetails = minuteDetails?.filter { (Int64($0.key) ?? .min) >= floor }
            sealedBefore = max(sealedBefore ?? .min, floor)
        }
        let oldestKey = Int64(oldestDay.timeIntervalSince1970)
        days = days.filter { (Int64($0.key) ?? .min) >= oldestKey }
        dayDetails = dayDetails?.filter { (Int64($0.key) ?? .min) >= oldestKey }
    }

    mutating func noteKnownZero(at date: Date) {
        let key = Self.dayKey(date)
        if days[key] == nil { days[key] = 0 }
    }
}

// Store counts only. Prompt text, tool output, raw account IDs and response IDs never enter this file.
final class UsageRecorder: @unchecked Sendable {
    let file: URL
    let model: String
    init(paths: AppPaths, model: String) {
        file = paths.root.appendingPathComponent("usage.json"); self.model = model
    }

    static func historyFile(for file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent("usage-days.json")
    }

    private static func withLedgerLock<T>(file: URL, _ body: () -> T) -> T? {
        let lock = file.deletingLastPathComponent().appendingPathComponent("usage-days.lock")
        let lease = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lease >= 0 else { return nil }
        defer { close(lease) }
        while flock(lease, LOCK_EX) != 0 {
            guard errno == EINTR else { return nil }
        }
        return body()
    }

    private static func load<T: Decodable>(_ type: T.Type, from file: URL) -> T? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    @discardableResult private static func save(_ history: UsageAnonymousHistory, previous: UsageAnonymousHistory, to file: URL) -> Bool {
        guard history != previous else { return true }
        guard let data = try? JSONEncoder().encode(history) else { return false }
        return (try? privateWrite(data, to: file)) != nil
    }

    static func read(_ path: URL, at now: Date) -> (UsageLedger?, UsageAnonymousHistory) {
        let file = path.resolvingSymlinksInPath(), archive = historyFile(for: file)
        func snapshot(persist: Bool) -> (UsageLedger?, UsageAnonymousHistory) {
            let ledger = load(UsageLedger.self, from: file)
            let previous = load(UsageAnonymousHistory.self, from: archive) ?? UsageAnonymousHistory()
            var history = previous
            if let ledger { history.merge(ledger, at: now) }
            if persist { save(history, previous: previous, to: archive) }
            return (ledger, history)
        }
        return withLedgerLock(file: file) { snapshot(persist: true) } ?? snapshot(persist: false)
    }

    func record(usage: [String: Any]?, conversation: String?, status: String, requestID: String? = nil, at timestamp: Date = Date()) {
        let file = self.file.resolvingSymlinksInPath()
        let folder = file.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: folder.path) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        _ = Self.withLedgerLock(file: file) {
            record(usage: usage, conversation: conversation, status: status, requestID: requestID, at: timestamp, file: file)
        }
    }

    private func record(usage: [String: Any]?, conversation: String?, status: String, requestID: String?, at timestamp: Date, file: URL) {
        var ledger = Self.load(UsageLedger.self, from: file) ?? UsageLedger()
        let tokens = usage.flatMap(TokenUsage.init)
        let key = requestID.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() }
        let previous = key.flatMap { ledger.requestsByID[$0] }
        if let previous, previous.tokens != nil || tokens == nil { return }
        let archive = Self.historyFile(for: file)
        let archived = Self.load(UsageAnonymousHistory.self, from: archive) ?? UsageAnonymousHistory()
        var history = archived
        history.merge(ledger, at: timestamp)
        // 先落盘旧分钟，再让原账的滚动窗口删除过期分钟。
        let beforeRecord = Self.save(history, previous: archived, to: archive) ? history : archived
        if key == nil {
            let bucket = String(Int64(timestamp.timeIntervalSince1970 / 60))
            ledger.noteAnonymousUsage(tokens?.total ?? 0, at: timestamp, archived: history.minutes[bucket] ?? 0)
            ledger.noteAnonymousDetails(tokens, at: timestamp, archived: history.minuteDetails?[bucket])
        }
        ledger.updatedAt = timestamp
        var recent = ledger.records(since: ledger.updatedAt.addingTimeInterval(-120))
        if let previous {
            ledger.missingUsage -= 1
            if previous.status != "completed" { ledger.failures -= 1 }
            if let index = recent.firstIndex(of: previous) { recent.remove(at: index) }
        } else { ledger.requests += 1 }
        if status != "completed" { ledger.failures += 1 }
        if let tokens {
            ledger.totals.add(tokens)
            var modelTotal = ledger.models[model] ?? TokenUsage(); modelTotal.add(tokens); ledger.models[model] = modelTotal
        } else { ledger.missingUsage += 1 }
        let identity = conversation.map { SHA256.hash(data: Data($0.utf8)).map { String(format: "%02x", $0) }.joined() }
        if let identity, let tokens {
            var total = ledger.conversations[identity] ?? TokenUsage(); total.add(tokens); ledger.conversations[identity] = total
        }
        let record = UsageRecord(at: ledger.updatedAt, model: model, conversation: identity, tokens: tokens, status: status)
        ledger.latest = record
        recent.append(record); ledger.recent = recent
        if let key { ledger.requestsByID[key] = record }
        guard let data = try? JSONEncoder().encode(ledger), (try? privateWrite(data, to: file)) != nil else { return }
        if key == nil {
            history.merge(ledger, at: timestamp)
            if tokens?.total == 0 { history.noteKnownZero(at: timestamp) }
        }
        Self.save(history, previous: beforeRecord, to: archive)
    }
}

// Incremental SSE accounting runs alongside forwarding; it never delays streamed bytes.
final class ResponseUsage: @unchecked Sendable {
    let recorder: UsageRecorder
    let conversation: String?
    let mirror: UsageRecorder?
    var buffer = Data()
    var usage: [String: Any]?
    var status = "unknown"
    var sse = false
    var requestID: String?
    var estimatedOutputTokens: Double = 0
    var onProgress: ((Double) -> Void)?
    var onText: ((String) -> Void)?
    var onFinalResponse: (([String: Any]) -> Void)?
    private var terminalResponse: [String: Any]?
    private var reviewedResponse: [String: Any]?
    private var lastProgress = Date.distantPast
    var hasToolCalls = false, hasFinal = false, hasPhase = false, sawMessage = false
    var endsTurn: Bool { status == "completed" && !hasToolCalls && (hasFinal || (!hasPhase && sawMessage)) }
    init(recorder: UsageRecorder, conversation: String?, mirror: UsageRecorder? = nil) { self.recorder = recorder; self.conversation = conversation; self.mirror = mirror }
    func receive(_ data: Data) {
        buffer.append(data)
        guard sse else { return }
        while let end = buffer.firstIndex(of: 10) {
            let line = buffer[..<end]; buffer.removeSubrange(...end)
            guard line.starts(with: Data("data:".utf8)), let object = try? JSONSerialization.jsonObject(with: line.dropFirst(5)) as? [String: Any] else { continue }
            let response = object["response"] as? [String: Any] ?? object
            if onFinalResponse != nil, object["type"] as? String == "response.completed" { terminalResponse = response }
            consume(response)
        }
    }
    func consume(_ object: [String: Any]) {
        if let type = object["type"] as? String, ["response.output_text.delta", "response.refusal.delta"].contains(type), let delta = object["delta"] as? String {
            onText?(delta)
        }
        if let type = object["type"] as? String,
           ["response.output_text.delta", "response.refusal.delta", "response.function_call_arguments.delta",
            "response.custom_tool_call_input.delta"].contains(type), let delta = object["delta"] as? String {
            estimatedOutputTokens += delta.unicodeScalars.reduce(0.0) { $0 + ($1.isASCII ? 0.25 : (0x3400...0x9fff).contains($1.value) ? 0.67 : 0.4) }
            if Date().timeIntervalSince(lastProgress) >= 0.5 { lastProgress = Date(); onProgress?(estimatedOutputTokens) }
        }
        let items = (object["output"] as? [[String: Any]]) ?? (object["item"] as? [String: Any]).map { [$0] } ?? []
        for item in items {
            let type = item["type"] as? String ?? ""
            if ["function_call", "custom_tool_call", "tool_search_call"].contains(type) { hasToolCalls = true }
            if type == "message" {
                sawMessage = true
                if let phase = item["phase"] as? String { hasPhase = true; hasFinal = hasFinal || phase == "final_answer" }
            }
        }
        if let value = object["usage"] as? [String: Any] { usage = value }
        if let value = object["status"] as? String { status = value }
        else if object["object"] as? String == "response.compaction" { status = "completed" }
    }
    func replaceFinalResponse(_ response: [String: Any]) { reviewedResponse = response }
    func deliverFinalResponse() {
        defer { terminalResponse = nil; reviewedResponse = nil }
        if endsTurn, let response = reviewedResponse ?? terminalResponse { onFinalResponse?(response) }
    }
    func finish(http: Int, error: Bool) {
        if estimatedOutputTokens > 0 { onProgress?(estimatedOutputTokens) }
        if !sse, let object = try? JSONSerialization.jsonObject(with: buffer) as? [String: Any] {
            if onFinalResponse != nil { terminalResponse = object }
            consume(object)
        }
        let timestamp = Date()
        recorder.record(usage: usage, conversation: conversation, status: error || http != 200 ? "failed" : status, requestID: requestID, at: timestamp)
        mirror?.record(usage: usage, conversation: conversation, status: error || http != 200 ? "failed" : status, requestID: requestID, at: timestamp)
    }
}

struct BalanceSnapshot: Codable {
    var available: Double
    var used: Double?
    var currency: String
    var updatedAt: Date
    var keyUnlimited: Bool?
    var detail: String? = nil
}

enum ProviderBalance {
    static func supported(_ provider: Provider) -> Bool {
        ["www.juapi.net", "juapi.net", "api.deepseek.com", "open.bigmodel.cn", "api.minimax.cn", "api.ktcoding.cn",
         "api.nowcoding.cn"].contains(URL(string: provider.connection.baseURL)?.host ?? "")
    }
    static func fetch(provider: Provider, paths: AppPaths) async throws -> BalanceSnapshot {
        let host = URL(string: provider.connection.baseURL)?.host ?? ""
        if ["www.juapi.net", "juapi.net"].contains(host) { return try await JuAPIBalance.fetch(provider: provider, paths: paths) }
        if provider.isDirectService {
            let value = try await DirectServiceQuota.fetch(provider, paths: paths)
            guard let amount = value.amount, let currency = value.currency else { throw AppFailure(message: "订阅额度见账号额度卡，不按钱包余额换算。") }
            return BalanceSnapshot(available: amount, currency: currency, updatedAt: value.at, detail: value.detail)
        }
        let route: String
        switch host {
        case "api.deepseek.com": route = "/user/balance"
        case "open.bigmodel.cn": route = "/api/biz/account/query-customer-account-report"
        case "api.minimax.cn": route = "/account/query_balance"
        case "api.ktcoding.cn", "api.nowcoding.cn": route = "/v1/usage"
        default: throw AppFailure(message: "该服务未提供已验证的余额接口；下方可查看本机调用 Token。")
        }
        let key = try String(contentsOf: paths.secret, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        var request = URLRequest(url: URL(string: "https://" + host + route)!)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue("CodexAPI/0.6.4", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15; request.cachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: externalAPISessionConfiguration(), delegate: BalanceRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppFailure(message: "额度查询失败（HTTP \(code)），上次结果可能已过期。")
        }
        return try parse(host: host, object: object)
    }
    static func parse(host: String, object: [String: Any]) throws -> BalanceSnapshot {
        func number(_ value: Any?) -> Double? {
            if let value = value as? NSNumber { return value.doubleValue }
            if let value = value as? String { return Double(value) }
            return nil
        }
        switch host {
        case "api.deepseek.com":
            if let item = (object["balance_infos"] as? [[String: Any]])?.first,
               let amount = number(item["total_balance"]), let currency = item["currency"] as? String {
                return BalanceSnapshot(available: amount, used: nil, currency: currency, updatedAt: Date())
            }
        case "open.bigmodel.cn":
            if object["success"] as? Bool == true, let data = object["data"] as? [String: Any], let amount = number(data["availableBalance"]) {
                return BalanceSnapshot(available: amount, used: number(data["totalSpendAmount"]), currency: "CNY", updatedAt: Date())
            }
        case "api.minimax.cn":
            if (object["base_resp"] as? [String: Any])?["status_code"] as? Int == 0, let amount = number(object["available_amount"]) {
                return BalanceSnapshot(available: amount, used: nil, currency: "CNY", updatedAt: Date())
            }
        case "api.ktcoding.cn", "api.nowcoding.cn":
            if let usage = object["usage"] as? [String: Any], let limits = object["limits"] as? [String: Any] {
                if object["plan"] as? String == "monthly", let spent = usage["spend"] as? [String: Any], let total = limits["monthly"] as? [String: Any],
                   let h5 = number(spent["h5"]), let h5Limit = number(total["h5"]) {
                    let week = number(spent["week"]) ?? 0, weekLimit = number(total["week"]) ?? 0
                    let month = number(spent["month"]) ?? 0, monthLimit = number(total["month"]) ?? 0
                    let detail = String(format: "5 小时已用 %.2f / %.2f · 周 %.2f / %.2f · 月 %.2f / %.2f（套餐计费额度）", h5, h5Limit, week, weekLimit, month, monthLimit)
                    return BalanceSnapshot(available: h5Limit - h5, used: h5, currency: "PLAN_QUOTA", updatedAt: Date(), detail: detail)
                }
                if let total = number(limits["tokens"]), let used = number(usage["tokens"]) {
                    return BalanceSnapshot(available: total - used, used: used, currency: "TOKENS", updatedAt: Date(), detail: "试用 Key 剩余 Token，非账户货币余额")
                }
            }
        default: break
        }
        throw AppFailure(message: "服务未返回可识别的余额或额度。")
    }
}

final class BalanceRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

enum JuAPIBalance {
    static func parse(subscription: [String: Any], usage: [String: Any]) throws -> BalanceSnapshot {
        // Both billing responses use the wallet's quota unit. Usage is scaled by 100.
        func amount(_ value: Any?) -> Double? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0 else { return nil }
            return number.doubleValue
        }
        guard subscription["object"] as? String == "billing_subscription",
              let granted = amount(subscription["hard_limit_usd"]),
              usage["object"] as? String == "list",
              let usedHundredths = amount(usage["total_usage"]) else {
            throw AppFailure(message: "JuAPI 账单数据暂不可读，已保留上次余额。")
        }
        guard granted != 100_000_000 else {
            throw AppFailure(message: "这条账单仅返回不限额 Key。可在 JuAPI 钱包查看账户余额。")
        }
        let used = usedHundredths / 100
        return BalanceSnapshot(available: granted - used, used: used, currency: "JUAPI_CREDIT",
                               updatedAt: Date(), detail: "JuAPI 钱包额度，人民币按实付充值比例折算。")
    }
    static func fetch(provider: Provider, paths: AppPaths) async throws -> BalanceSnapshot {
        guard let url = URLComponents(string: provider.connection.baseURL), url.scheme == "https",
              let host = url.host, ["www.juapi.net", "juapi.net"].contains(host),
              url.port == nil, url.user == nil, url.password == nil else {
            throw AppFailure(message: "仅为已配置的 JuAPI 官方域名查询余额。")
        }
        guard let key = try? String(contentsOf: paths.secret, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { throw AppFailure(message: "请在 JuAPI 渠道设置填写 Key 后刷新余额。") }
        let session = URLSession(configuration: externalAPISessionConfiguration(), delegate: BalanceRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let environment = ProcessInfo.processInfo.environment
        let fixture = environment["CODEX_API_TEST_HOME"].flatMap { testRoot -> URL? in
            guard paths.root.path.hasPrefix(testRoot + "/"),
                  let url = environment["CODEX_API_TEST_SERVICES_BASE"].flatMap(URL.init(string:)),
                  url.scheme == "http", url.host == "127.0.0.1", url.user == nil, url.password == nil else { return nil }
            return url.appendingPathComponent("juapi")
        }
        let origin = fixture?.absoluteString ?? "https://" + host
        @Sendable func get(_ path: String) async throws -> [String: Any] {
            var request = URLRequest(url: URL(string: origin + path)!)
            request.timeoutInterval = 15; request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("CodexAPI/0.6.4", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                throw AppFailure(message: "JuAPI 余额查询失败（HTTP \(code)），已保留上次余额。")
            }
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AppFailure(message: "JuAPI 账单数据暂不可读，已保留上次余额。")
            }
            return object
        }
        async let subscription = get("/v1/dashboard/billing/subscription")
        async let usage = get("/v1/dashboard/billing/usage")
        return try await parse(subscription: subscription, usage: usage)
    }
}
