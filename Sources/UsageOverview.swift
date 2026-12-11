import Foundation
import CryptoKit
import SQLite3

struct UsageSource: Identifiable {
    var id: String
    var name: String
    var scope: UsageActivityScope
    var ledger: UsageLedger
    var anonymous = UsageAnonymousHistory()
    var usesCanonicalArchive = false
}

enum UsageActivityScope: Hashable {
    case all, official, account(String), stepPlan, otherAPI, local, api(String), source(String)
}

struct UsageActivitySnapshot: Equatable {
    static let reportingCalendar = UsageAnonymousHistory.calendar

    var calendar: Calendar
    var asOf: Date
    var days: [Date: Int64]
    var details: [Date: UsageDetail] = [:]
    var lifetime: Int64?

    var earliestRecordedDay: Date? { (Array(days.keys) + Array(details.keys)).min() }

    func tokens(on date: Date) -> Int64? {
        days[calendar.startOfDay(for: date)]
    }

    func detail(on date: Date) -> UsageDetail {
        details[calendar.startOfDay(for: date)] ?? UsageDetail()
    }
}

struct MonthTotal: Identifiable {
    var month: String
    var tokens: Int64
    var id: String { month }
}

struct UsageOverview {
    var sources: [UsageSource] = []
    var accounts: [UsageSource] = []
    var unreadable = 0
    private var officialUsesMirrors = false
    private var officialArchiveFallback: UsageAnonymousHistory?
    var totals: TokenUsage {
        var value = TokenUsage()
        for source in sources { value.add(source.ledger.totals) }
        return value
    }
    var requests: Int { sources.reduce(0) { $0 + $1.ledger.requests } }
    var missing: Int { sources.reduce(0) { $0 + $1.ledger.missingUsage } }
    var startedAt: Date? { sources.map(\.ledger.startedAt).min() }
    func activitySnapshot(scope: UsageActivityScope = .all, calendar: Calendar = UsageActivitySnapshot.reportingCalendar,
                          now: Date = Date()) -> UsageActivitySnapshot {
        let api = sources.filter { $0.scope == .stepPlan || $0.scope == .otherAPI }
        let official = sources.filter { $0.scope == .official && (!officialUsesMirrors || $0.id != "official") }
            + (officialUsesMirrors ? accounts : [])
        let selected: [UsageSource]
        switch scope {
        case .all: selected = sources.filter { $0.scope != .official } + official
        case .official: selected = official
        case .account(let id): selected = accounts.filter { $0.id == id }
        case .stepPlan, .otherAPI, .local: selected = sources.filter { $0.scope == scope }
        case .source(let id): selected = sources.filter { $0.id == id }
        case .api(let id): selected = api.filter { $0.id == "api/" + id || $0.id == id }
        }

        var days: [Date: Int64] = [:]
        var details: [Date: UsageDetail] = [:]
        var primaryOfficialDays = Set<Date>()
        let today = calendar.startOfDay(for: now)
        let archiveZone = UsageActivitySnapshot.reportingCalendar.timeZone
        var officialRequests: [String: UsageRecord] = [:]
        var apiRequests: [String: Set<UsageRecord>] = [:]
        var lifetime = selected.reduce(Int64(0)) { sum, source in
            let anonymous = source.anonymous.days.values.reduce(0, +)
            let identified = source.ledger.requestsByID.values.compactMap { $0.tokens?.total }.reduce(0, +)
            return sum + max(anonymous, source.ledger.totals.total - identified)
        }
        func add(_ amount: Int64, at date: Date, primary: Bool = false) {
            let day = calendar.startOfDay(for: date)
            guard day <= today, amount >= 0 else { return }
            days[day, default: 0] += amount
            if primary { primaryOfficialDays.insert(day) }
        }
        func add(_ detail: UsageDetail, at date: Date) {
            let day = calendar.startOfDay(for: date)
            guard day <= today else { return }
            details[day, default: UsageDetail()].add(detail)
        }
        func add(_ record: UsageRecord, primary: Bool = false) {
            let day = calendar.startOfDay(for: record.at)
            if let tokens = record.tokens {
                add(tokens.total, at: record.at, primary: primary)
                lifetime += tokens.total
            }
            details[day, default: UsageDetail()].record(record.tokens)
        }

        for source in selected {
            if calendar.timeZone == archiveZone {
                for (key, amount) in source.anonymous.days {
                    guard let seconds = Int64(key) else { continue }
                    add(amount, at: Date(timeIntervalSince1970: Double(seconds)), primary: source.usesCanonicalArchive)
                }
                for (key, detail) in source.anonymous.dayDetails ?? [:] {
                    guard let seconds = Int64(key) else { continue }
                    add(detail, at: Date(timeIntervalSince1970: Double(seconds)))
                }
            } else {
                // 封存后的日期无法平移到其他时区。只有留存的分钟仍能重新分组。
                for (key, amount) in source.anonymous.minutes {
                    guard let bucket = Int64(key) else { continue }
                    let date = Date(timeIntervalSince1970: Double(bucket) * 60)
                    if date <= now { add(amount, at: date, primary: source.usesCanonicalArchive) }
                }
                for (key, detail) in source.anonymous.minuteDetails ?? [:] {
                    guard let bucket = Int64(key) else { continue }
                    let date = Date(timeIntervalSince1970: Double(bucket) * 60)
                    if date <= now { add(detail, at: date) }
                }
            }
            for (id, record) in source.ledger.requestsByID where record.at <= now {
                if source.usesCanonicalArchive {
                    let previous = officialRequests[id]
                    if previous == nil || (previous?.tokens == nil && record.tokens != nil) ||
                        ((previous?.tokens == nil) == (record.tokens == nil) && (previous?.at ?? .distantPast) < record.at) {
                        officialRequests[id] = record
                    }
                } else if apiRequests[id, default: []].insert(record).inserted {
                    add(record)
                }
            }
        }
        for record in officialRequests.values { add(record, primary: true) }
        if (scope == .all || scope == .official), calendar.timeZone == archiveZone, let officialArchiveFallback {
            // 总账缺失时，保留仅在总账日归档存在的日期。
            for (key, detail) in officialArchiveFallback.dayDetails ?? [:] {
                guard let seconds = Int64(key) else { continue }
                let date = Date(timeIntervalSince1970: Double(seconds))
                if !primaryOfficialDays.contains(calendar.startOfDay(for: date)) { add(detail, at: date) }
            }
            for (key, amount) in officialArchiveFallback.days {
                guard let seconds = Int64(key) else { continue }
                let date = Date(timeIntervalSince1970: Double(seconds))
                if !primaryOfficialDays.contains(calendar.startOfDay(for: date)), date <= today, amount >= 0 {
                    add(amount, at: date)
                    lifetime += amount
                }
            }
        }
        let hasKnownUsage = !days.isEmpty || selected.contains { $0.ledger.requests > $0.ledger.missingUsage || $0.ledger.totals.total > 0 }
        return UsageActivitySnapshot(calendar: calendar, asOf: now, days: days, details: details,
                                     lifetime: hasKnownUsage ? lifetime : nil)
    }

    var monthTotals: [MonthTotal] {
        let snapshot = activitySnapshot()
        var buckets: [String: Int64] = [:]
        for (date, amount) in snapshot.days {
            let parts = snapshot.calendar.dateComponents([.year, .month], from: date)
            let key = String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
            buckets[key, default: 0] += amount
        }
        return buckets.map { MonthTotal(month: $0.key, tokens: $0.value) }.sorted { $0.month < $1.month }
    }
    var currentMonthTokens: Int64 {
        let key = UsageActivitySnapshot.reportingCalendar.dateComponents([.year, .month], from: Date())
        return monthTotals.first { $0.month == String(format: "%04d-%02d", key.year ?? 0, key.month ?? 0) }?.tokens ?? 0
    }

    // Cheap change detection for the two-second panel loop. Only sizes and
    // modification times are collected; the files are parsed when the signature moves.
    static func usageSignature(_ root: URL) -> String {
        let manager = FileManager.default
        let profiles = (try? manager.contentsOfDirectory(at: root.appendingPathComponent("profiles"), includingPropertiesForKeys: nil)) ?? []
        let accounts = (try? manager.contentsOfDirectory(at: root.appendingPathComponent("official-usage/accounts"), includingPropertiesForKeys: nil)) ?? []
        let files = [root.appendingPathComponent("usage.json"), root.appendingPathComponent("official-usage/usage.json"),
                     root.appendingPathComponent("local-usage/usage.json")]
            + (profiles + accounts).map { $0.appendingPathComponent("usage.json") }
        let review = reviewDatabase(in: root)
        let configuration = [root.appendingPathComponent(TeamAPIChannel.filename), LibraryStore(root: root).file,
                             review, URL(fileURLWithPath: review.path + "-wal")]
        var parts: [String] = []
        for file in files + files.map(UsageRecorder.historyFile(for:)) + configuration {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            parts.append(file.path + ":" + String(values?.fileSize ?? -1) + ":" + String(values?.contentModificationDate?.timeIntervalSince1970 ?? -1))
        }
        return SHA256.hash(data: Data(parts.sorted().joined(separator: "|").utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func read(root: URL, providers: [Provider], savedAccounts: [SavedAccount], now: Date = Date()) -> UsageOverview {
        var result = UsageOverview(), seenPaths = Set<String>(), seenFiles = Set<AnyHashable>()
        let manager = FileManager.default
        func load(_ folder: URL, id: String, name: String, scope: UsageActivityScope,
                  primary: Bool = false) -> (source: UsageSource, hasLedger: Bool)? {
            let file = folder.appendingPathComponent("usage.json").resolvingSymlinksInPath()
            let rawExists = manager.fileExists(atPath: file.path)
            let archive = UsageRecorder.historyFile(for: file)
            guard rawExists || manager.fileExists(atPath: archive.path), seenPaths.insert(file.path).inserted else { return nil }
            if let opaque = (try? file.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier,
               let identity = opaque as? AnyHashable, !seenFiles.insert(identity).inserted { return nil }
            let (ledger, history) = UsageRecorder.read(file, at: now)
            if rawExists && ledger == nil { result.unreadable += 1 }
            guard ledger != nil || !history.days.isEmpty || history.dayDetails?.isEmpty == false else { return nil }
            let source = UsageSource(id: id, name: name, scope: scope, ledger: ledger ?? UsageLedger(),
                                     anonymous: history, usesCanonicalArchive: primary)
            return (source, ledger != nil)
        }
        let officialRoot = root.appendingPathComponent("official-usage")
        let combined = load(officialRoot, id: "official", name: "ChatGPT 官方", scope: .official, primary: true)
        let accountFolders = (try? manager.contentsOfDirectory(at: officialRoot.appendingPathComponent("accounts"), includingPropertiesForKeys: nil)) ?? []
        for folder in accountFolders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = folder.lastPathComponent
            let name = savedAccounts.first { $0.id == id }?.name ?? "历史官方账号"
            if let loaded = load(folder, id: id, name: name, scope: .account(id), primary: true) { result.accounts.append(loaded.source) }
        }
        if let combined, combined.hasLedger || result.accounts.isEmpty {
            result.sources.append(combined.source)
        } else if !result.accounts.isEmpty {
            // 缺少官方总账时，保留账号镜像的日期与逐笔请求。
            result.officialUsesMirrors = true
            result.officialArchiveFallback = combined?.source.anonymous
            var ledger = UsageLedger()
            for account in result.accounts {
                ledger.totals.add(account.ledger.totals); ledger.requests += account.ledger.requests
                ledger.missingUsage += account.ledger.missingUsage
                ledger.startedAt = min(ledger.startedAt, account.ledger.startedAt)
            }
            result.sources.append(UsageSource(id: "official", name: "ChatGPT 官方", scope: .official, ledger: ledger))
        }
        let profiles = (try? manager.contentsOfDirectory(at: root.appendingPathComponent("profiles"), includingPropertiesForKeys: nil)) ?? []
        for folder in profiles.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = folder.lastPathComponent
            let team = TeamAPIProvider(rawValue: id)
            let provider = providers.first { $0.id == id }
            let name = team?.displayName(root) ?? provider?.name ?? "历史 API"
            let hasStepOrigin = team?.stepPlan(root) == true || provider?.connection.baseURL == TeamAPIProvider.stepPlanOrigin
            if let loaded = load(folder, id: "api/" + id, name: name, scope: hasStepOrigin ? .stepPlan : .otherAPI) {
                result.sources.append(loaded.source)
            }
        }
        let legacyName = providers.first { $0.id == "legacy" }?.name ?? "早期 API"
        if let loaded = load(root, id: "legacy", name: legacyName, scope: .otherAPI) { result.sources.append(loaded.source) }
        if let local = load(root.appendingPathComponent("local-usage"), id: "local", name: "本机", scope: .local) {
            result.sources.append(local.source)
        }
        result.sources += readIndependentReview(root: root, now: now)
        result.sources.sort { $0.ledger.totals.total > $1.ledger.totals.total }
        return result
    }

    private static func reviewDatabase(in root: URL) -> URL {
        let override = ProcessInfo.processInfo.environment["TEAM_REVIEW_HOME"]
        let reviewRoot = override.map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent("signal-v35")
        return reviewRoot.appendingPathComponent("team.sqlite3")
    }

    private static func readIndependentReview(root: URL, now: Date) -> [UsageSource] {
        let file = reviewDatabase(in: root)
        guard FileManager.default.isReadableFile(atPath: file.path) else { return [] }
        var database: OpaquePointer?
        let opened = sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(database) }
        guard opened == SQLITE_OK else { return [] }
        var statement: OpaquePointer?
        // 固定的原生直连渠道不经过桥。固定订阅的新回执由桥写账，自定义渠道可能会回环。
        let query = """
            SELECT c.id, c.status, json_extract(c.body, '$.provider'), json_extract(c.body, '$.model'),
                   json_extract(c.body, '$.started') + coalesce(json_extract(c.body, '$.elapsed'), 0),
                   json_extract(c.body, '$.usage')
            FROM calls c JOIN tasks t ON t.id = c.task
            WHERE c.status IN ('completed', 'failed', 'unknown')
              AND coalesce(json_extract(t.body, '$.sim'), 0) = 0
              AND json_extract(c.body, '$.provider') IN ('codex', 'step-plan', 'deepseek', 'gguf')
            """
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        var ledgers: [String: UsageLedger] = [:]
        func column(_ index: Int32) -> String? {
            sqlite3_column_text(statement, index).map { String(cString: $0) }
        }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = column(0), let status = column(1), let provider = column(2), let model = column(3),
                  sqlite3_column_type(statement, 4) != SQLITE_NULL else { continue }
            let at = Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
            guard at <= now else { continue }
            let usage = column(5).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            let tokens = usage.flatMap { value in
                TokenUsage([
                    "input_tokens": value["input"] ?? NSNull(),
                    "output_tokens": value["output"] ?? NSNull(),
                    "total_tokens": value["total"] ?? NSNull(),
                    "input_tokens_details": ["cached_tokens": value["cached"] ?? NSNull(),
                                             "cache_write_tokens": value["cacheWrite"] ?? NSNull()],
                    "output_tokens_details": ["reasoning_tokens": value["reasoning"] ?? NSNull()]
                ])
            }
            var ledger = ledgers.removeValue(forKey: provider) ?? UsageLedger()
            ledger.startedAt = min(ledger.startedAt, at)
            ledger.requests += 1
            if let tokens { ledger.totals.add(tokens) } else { ledger.missingUsage += 1 }
            ledger.requestsByID["review/" + id] = UsageRecord(at: at, model: model, conversation: nil, tokens: tokens, status: status)
            ledgers[provider] = ledger
        }
        return ledgers.map { provider, ledger in
            let scope: UsageActivityScope
            let name: String
            switch provider {
            case "codex": (scope, name) = (.official, "官方独立审核")
            case "step-plan": (scope, name) = (.stepPlan, "Step Plan 独立审核")
            case "gguf": (scope, name) = (.local, "本机独立审核")
            default: (scope, name) = (.otherAPI, "DeepSeek 独立审核")
            }
            return UsageSource(id: "review:" + provider, name: name, scope: scope, ledger: ledger)
        }
    }
}

func shortTokens(_ count: Int64) -> String {
    if count >= 1_000_000_000 { return String(format: "%.2fB", Double(count) / 1_000_000_000) }
    if count >= 1_000_000 { return String(format: "%.2fM", Double(count) / 1_000_000) }
    if count >= 1_000 { return String(format: "%.1fK", Double(count) / 1_000) }
    return count.formatted()
}
