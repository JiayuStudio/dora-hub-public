import Foundation
import CryptoKit
import SQLite3

struct TeamDockReadings: Equatable {
    var allPerMinute: Int64?
    var projectPerMinute: Int64?
    var sinceReset: Int64?
    var resetAt: Date?
    var projectPath: String?
    var sinceResetEstimated = false
    var sinceResetSource: String?
    var allMinutePartial = false
    var projectMinutePartial = false
    var projectName: String? { projectPath.map { URL(fileURLWithPath: $0).lastPathComponent } }
}

struct TeamDockProjects {
    var byThread: [String: String] = [:]
    var byDigest: [String: String] = [:]
    var paths: [String] = []
    var lastActive: String?

    static func read(home: URL) -> Self {
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_open_v2(home.appendingPathComponent("state_5.sqlite").path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return Self() }
        let ordered = "SELECT id, cwd FROM threads WHERE cwd LIKE '/%' ORDER BY updated_at DESC"
        guard sqlite3_prepare_v2(db, ordered, -1, &statement, nil) == SQLITE_OK else { return Self() }
        var index = Self(), seen = Set<String>()
        let hex = Array("0123456789abcdef".utf8)
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let idText = sqlite3_column_text(statement, 0), let pathText = sqlite3_column_text(statement, 1) else { continue }
            let id = String(cString: idText), path = (String(cString: pathText) as NSString).standardizingPath
            guard !id.isEmpty, !path.isEmpty else { continue }
            index.byThread[id] = path
            let bytes = SHA256.hash(data: Data(id.utf8)).flatMap { [hex[Int($0 >> 4)], hex[Int($0 & 15)]] }
            let digest = String(decoding: bytes, as: UTF8.self)
            index.byDigest[digest] = path
            if seen.insert(path).inserted { index.paths.append(path) }
        }
        index.lastActive = index.paths.first
        index.paths.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        return index
    }

    func minute(records: [UsageRecord]?, project: String?, now: Date) -> (all: Int64?, project: Int64?, allPartial: Bool, projectPartial: Bool) {
        guard let records else { return (nil, nil, false, false) }
        let cutoff = now.addingTimeInterval(-60)
        var total: Int64 = 0, projectTotal: Int64 = 0
        var missingTotal = false, missingProject = false, knownTotal = false, knownProject = false
        for entry in records where entry.at > cutoff && entry.at <= now {
            let assigned = entry.conversation.flatMap { byDigest[$0] }
            let matching = project != nil && assigned == project
            if entry.conversation != nil && assigned == nil { missingProject = true }
            if let tokens = entry.tokens {
                total += tokens.total; knownTotal = true
                if matching { projectTotal += tokens.total; knownProject = true }
            } else {
                missingTotal = true
                if matching { missingProject = true }
            }
        }
        return (missingTotal && !knownTotal ? nil : total, project == nil || (missingProject && !knownProject) ? nil : projectTotal, missingTotal, missingProject)
    }
}

actor TeamDockHistoryReader {
    private var lastIndex = Date.distantPast
    private var lastHome: URL?
    private var projects = TeamDockProjects()

    struct Sample {
        var projects: TeamDockProjects
        var recent: [UsageRecord]?
        var resetAt: Date?
        var total: Int64?
        var estimated = false
        var source: String?
    }

    func sample(ledgers: [UsageLedger], home: URL, resetAt: Date?, needsProject: Bool, now: Date) -> Sample {
        if needsProject && (lastHome != home || now.timeIntervalSince(lastIndex) >= 30) {
            projects = TeamDockProjects.read(home: home)
            lastIndex = now; lastHome = home
        }
        let cutoff = now.addingTimeInterval(-70)
        var result = Sample(projects: projects, recent: ledgers.isEmpty ? nil : ledgers.flatMap { $0.records(since: cutoff) }, resetAt: resetAt)
        guard let resetAt, resetAt > now else { return result }
        let start = resetAt.addingTimeInterval(-7 * 86400)
        let totals = ledgers.compactMap { $0.resetTokens(from: start, to: now) }
        if !ledgers.isEmpty, totals.count == ledgers.count {
            result.total = totals.reduce(0, +)
            result.estimated = true
            result.source = "Team 本机用量，按当前账号周窗口起点估算"
            return result
        }
        return result
    }
}
