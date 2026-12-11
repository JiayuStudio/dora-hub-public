import Foundation
import SQLite3

private struct DoraCallEvent {
    let date: Date
    let failed: Bool
}

struct DoraCallCounts: Equatable, Sendable {
    var seconds = Array(repeating: 0, count: 60)
    var failures = 0
    var sources = 0
    var partial = false
    var total: Int { seconds.reduce(0, +) }

    fileprivate mutating func add(_ event: DoraCallEvent, at now: Date) {
        let age = now.timeIntervalSince(event.date)
        guard age >= 0 && age < 60 else { return }
        seconds[59 - Int(age)] += 1
        if event.failed { failures += 1 }
    }
}

struct DoraCallActivity: Equatable, Sendable {
    var mcp = DoraCallCounts()
    var viking = DoraCallCounts()
}

// Codex projects completed MCP calls into its own per-profile history database.
private struct DoraNativeMCPHistory {
    let file: URL
    private var lastSignature: String?
    private var readings: [DoraCallEvent] = []
    private var available = false

    init(profile: URL) { file = profile.appendingPathComponent("thread_history_1.sqlite") }

    mutating func sample(now: Date, into counts: inout DoraCallCounts) {
        let fs = FileManager.default
        guard file.resolvingSymlinksInPath().standardizedFileURL.path == file.standardizedFileURL.path,
              let info = try? fs.attributesOfItem(atPath: file.path) else {
            lastSignature = nil
            readings = []
            available = false
            return
        }
        func signature(_ info: [FileAttributeKey: Any]) -> String {
            "\(info[.systemFileNumber] ?? "")-\(info[.size] ?? "")-\((info[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
        let wal = file.path + "-wal"
        let stamp = signature(info) + ":" + ((try? fs.attributesOfItem(atPath: wal)).map(signature) ?? "")
        if lastSignature != stamp {
            var updated = query(now: now)
            if updated == nil && !fs.fileExists(atPath: wal) && !fs.fileExists(atPath: file.path + "-shm") {
                // A checkpointed WAL-mode database can outlive its last client. Read its
                // immutable snapshot only while there is no live WAL or shared-memory file.
                let snapshot = query(now: now, immutable: true)
                if !fs.fileExists(atPath: wal) && !fs.fileExists(atPath: file.path + "-shm") { updated = snapshot }
            }
            guard let updated else {
                available = false
                lastSignature = nil
                return
            }
            readings = updated
            available = true
            lastSignature = stamp
        }
        readings.removeAll { now.timeIntervalSince($0.date) >= 60 }
        if available { counts.sources += 1 }
        for event in readings { counts.add(event, at: now) }
    }

    private func query(now: Date, immutable: Bool = false) -> [DoraCallEvent]? {
        var db: OpaquePointer?
        let path = immutable ? file.absoluteString + "?mode=ro&immutable=1" : file.path
        let flags = immutable ? SQLITE_OPEN_READONLY | SQLITE_OPEN_URI : SQLITE_OPEN_READONLY
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        defer { sqlite3_close(db) }
        // Filter recent or still active turns first, then join through the thread/turn index.
        let sql = """
            SELECT i.completed_at_ms, json_extract(i.item_json, '$.status') = 'failed'
            FROM thread_turns t CROSS JOIN thread_items i
            WHERE (t.completed_at IS NULL OR t.completed_at >= ?1)
              AND i.thread_id = t.thread_id AND i.turn_id = t.turn_id
              AND i.item_type = 'mcpToolCall' AND i.completed_at_ms >= ?2
              AND json_extract(i.item_json, '$.status') IN ('completed', 'failed')
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let cutoff = now.timeIntervalSince1970 - 60
        sqlite3_bind_int64(statement, 1, Int64(cutoff))
        sqlite3_bind_int64(statement, 2, Int64(cutoff * 1000))
        var events: [DoraCallEvent] = []
        var state = sqlite3_step(statement)
        while state == SQLITE_ROW {
            let date = Date(timeIntervalSince1970: Double(sqlite3_column_int64(statement, 0)) / 1000)
            events.append(DoraCallEvent(date: date, failed: sqlite3_column_int(statement, 1) != 0))
            state = sqlite3_step(statement)
        }
        return state == SQLITE_DONE ? events : nil
    }
}

// Read only new bytes after opening a log. A capped initial tail is reported as
// a lower bound if it starts inside the displayed minute.
private struct DoraVikingLog {
    let file: URL
    private let formatter: ISO8601DateFormatter
    private var inode: UInt64?
    private var offset: UInt64 = 0
    private var fragment = Data()
    private var calls: [DoraCallEvent] = []
    private var partialUntil = Date.distantPast

    init(file: URL) {
        self.file = file
        formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    private func completion(_ line: Substring, date: Date) -> DoraCallEvent? {
        guard line.contains(" openviking.observability.http "),
              line.contains("message=\"HTTP request completed "),
              let routeStart = line.range(of: " http_route=\"/api/v1/")?.upperBound,
              ["fs", "content", "search", "resources", "relations", "memories", "sessions", "snapshot", "archive"]
                .contains(String(line[routeStart...].prefix { $0 != "/" && $0 != "\"" })),
              let statusStart = line.range(of: " http_status_code=")?.upperBound,
              let status = Int(line[statusStart...].prefix(while: { $0.isNumber })) else { return nil }
        return DoraCallEvent(date: date, failed: status >= 400)
    }

    mutating func merge(into result: inout DoraCallCounts, now: Date) {
        calls.removeAll { now.timeIntervalSince($0.date) >= 60 }
        do {
            let info = try FileManager.default.attributesOfItem(atPath: file.path)
            guard let size = (info[.size] as? NSNumber)?.uint64Value,
                  let current = (info[.systemFileNumber] as? NSNumber)?.uint64Value else { return }
            if current != inode || size < offset {
                offset = 0
                fragment.removeAll()
                inode = current
            }
            if size > offset {
                let cap: UInt64 = 1_048_576
                let skip = size - offset > cap
                let start = skip ? size - cap : offset
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                try handle.seek(toOffset: start)
                let bytes = try handle.read(upToCount: Int(size - start)) ?? Data()
                var data = skip ? Data() : fragment
                data.append(bytes)
                var lines = data.split(separator: 10, omittingEmptySubsequences: false)[...]
                fragment = lines.popLast().map { Data($0) } ?? Data()
                if fragment.count > 65_536 { fragment.removeAll() }
                if skip, !lines.isEmpty { lines.removeFirst() }
                var firstDate: Date?
                for raw in lines {
                    let line = String(decoding: raw, as: UTF8.self)[...]
                    guard let space = line.firstIndex(of: " "),
                          let at = formatter.date(from: String(line[..<space])) else { continue }
                    if firstDate == nil { firstDate = at }
                    if now.timeIntervalSince(at) < 60, let event = completion(line, date: at) { calls.append(event) }
                }
                if skip { partialUntil = (firstDate ?? now).addingTimeInterval(60) }
                offset = start + UInt64(bytes.count)
            }
            result.sources += 1
        } catch { /* The view reports the missing source. */ }
        result.partial = result.partial || now < partialUntil
        for call in calls { result.add(call, at: now) }
    }
}

struct DoraCallSampler {
    private var mcp: [DoraNativeMCPHistory]
    private var viking: [DoraVikingLog]

    private let connectionRoot: URL

    init(root: URL = AppPaths().root) {
        mcp = ["home/.codex", "Side/home/.codex"].map {
            DoraNativeMCPHistory(profile: root.appendingPathComponent($0))
        }
        viking = []
        connectionRoot = root.appendingPathComponent("openviking-connections")
    }

    private mutating func updateSources() {
        struct Connection: Decodable { let log: String? }
        let paths = ["main.json", "mirror.json"].compactMap { name -> URL? in
            guard let data = try? Data(contentsOf: connectionRoot.appendingPathComponent(name)),
                  let path = (try? JSONDecoder().decode(Connection.self, from: data))?.log,
                  path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: path)
        }
        let files = Array(Set(paths)).sorted { $0.path < $1.path }
        if files != viking.map(\.file) {
            viking = files.map { file in viking.first(where: { $0.file == file }) ?? DoraVikingLog(file: file) }
        }
    }

    mutating func sample(now: Date = Date()) -> DoraCallActivity {
        updateSources()
        var counts = DoraCallCounts()
        for i in viking.indices { viking[i].merge(into: &counts, now: now) }
        counts.partial = counts.partial || counts.sources < viking.count
        var native = DoraCallCounts()
        for i in mcp.indices { mcp[i].sample(now: now, into: &native) }
        return DoraCallActivity(mcp: native, viking: counts)
    }
}
