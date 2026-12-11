import Foundation
import SQLite3

struct LocalConversationHistory {
    private struct Segment {
        let file: URL
        let conversation: String
        let end: Int?
        let ordinalEnd: Int?
    }
    private let segments: [Segment]

    init(conversation: String, home: URL) throws {
        let workspace = home.resolvingSymlinksInPath()
        let roots = ["sessions", "archived_sessions"].map { workspace.appendingPathComponent($0) }
        func belongsToWorkspace(_ url: URL) -> Bool {
            roots.contains { url.path.hasPrefix($0.path + "/") }
        }
        func rolloutFile(_ url: URL) -> URL {
            let plain = url.pathExtension == "zst" ? url.deletingPathExtension() : url
            return (FileManager.default.fileExists(atPath: plain.path) ? plain : plain.appendingPathExtension("zst")).resolvingSymlinksInPath()
        }
        func metadata(_ file: URL) throws -> [String: Any] {
            let header: Data
            if file.pathExtension == "zst" {
                header = try Self.read(file).prefix(1_048_576)
            } else {
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                header = try handle.read(upToCount: 1_048_576) ?? Data()
            }
            guard let newline = header.firstIndex(of: 10),
                  let record = try JSONSerialization.jsonObject(with: header[..<newline]) as? [String: Any],
                  record["type"] as? String == "session_meta", let meta = record["payload"] as? [String: Any] else {
                throw AppFailure(message: "本地续接历史身份或边界无法核对。")
            }
            return meta
        }
        let file = rolloutFile(try Self.indexedFile(conversation: conversation, home: workspace))
        guard belongsToWorkspace(file) else { throw AppFailure(message: "上下文索引不属于当前本地工作区。") }
        var meta = try metadata(file)
        guard (meta["id"] as? String)?.lowercased() == conversation.lowercased() else {
            throw AppFailure(message: "续接记录不属于同一对话。")
        }
        var lineage = [Segment(file: file, conversation: conversation.lowercased(), end: nil, ordinalEnd: nil)]
        var visited: Set<String> = [file.path]
        var filesBySegment: [String: [URL]]?
        while let base = meta["history_base"] as? [String: Any] {
            guard let segment = base["thread_id"] as? String, UUID(uuidString: segment) != nil,
                  let end = base["end_byte_offset"] as? Int, end > 0 else {
                throw AppFailure(message: "本地续接历史身份或边界无法核对。")
            }
            if filesBySegment == nil {
                var indexed: [String: [URL]] = [:]
                for root in roots {
                    let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
                    while let candidate = enumerator?.nextObject() as? URL {
                        let plain = candidate.pathExtension == "zst" ? candidate.deletingPathExtension() : candidate
                        guard plain.pathExtension == "jsonl" else { continue }
                        if candidate.pathExtension == "zst", FileManager.default.fileExists(atPath: plain.path) { continue }
                        let name = plain.deletingPathExtension().lastPathComponent
                        let id = String(name.suffix(36))
                        guard UUID(uuidString: id) != nil, name.dropLast(36).last.map({ $0 == "-" || $0 == "_" }) == true else { continue }
                        indexed[id.lowercased(), default: []].append(candidate)
                    }
                }
                filesBySegment = indexed
            }
            guard let matches = filesBySegment?[segment.lowercased()], matches.count == 1 else {
                throw AppFailure(message: "本地续接历史文件缺失或存在歧义。")
            }
            let parent = rolloutFile(matches[0])
            guard belongsToWorkspace(parent), visited.insert(parent.path).inserted else {
                throw AppFailure(message: "续接历史位置无效或存在循环，原始记录已保留。")
            }
            let parentMeta = try metadata(parent)
            guard let parentID = (parentMeta["id"] as? String)?.lowercased(), UUID(uuidString: parentID) != nil else {
                throw AppFailure(message: "续接记录不属于同一对话。")
            }
            let ordinal = base["end_ordinal_exclusive"] as? Int
            if parentID != lineage.last!.conversation {
                guard parentID == (meta["forked_from_id"] as? String)?.lowercased(),
                      let ordinal, ordinal > 0, ordinal == meta["forked_from_ordinal_exclusive"] as? Int else {
                    throw AppFailure(message: "续接记录不属于同一对话。")
                }
            }
            lineage.append(Segment(file: parent, conversation: parentID, end: end, ordinalEnd: ordinal))
            meta = parentMeta
        }
        segments = lineage.reversed()
    }

    private static func indexedFile(conversation: String, home: URL) throws -> URL {
        var database: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(database) }
        guard sqlite3_open_v2(home.appendingPathComponent("state_5.sqlite").path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw AppFailure(message: "本地上下文索引暂不可读。")
        }
        guard sqlite3_prepare_v2(database, "SELECT rollout_path FROM threads WHERE id=?", -1, &statement, nil) == SQLITE_OK else {
            throw AppFailure(message: "本地对话索引不可用。")
        }
        sqlite3_bind_text(statement, 1, conversation.lowercased(), -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW, let pointer = sqlite3_column_text(statement, 0) else {
            throw AppFailure(message: "本地对话尚未保存，暂不能迁移其压缩上下文。")
        }
        return URL(fileURLWithPath: String(cString: pointer))
    }

    private static func read(_ file: URL) throws -> Data {
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        return try decodeRequestBody(data, encoding: file.pathExtension == "zst" ? "zstd" : nil)
    }

    func visitRecords(_ visit: (String, String, [String: Any], Int) -> Void) throws {
        var ordinal = 0
        for segment in segments {
            let full = try Self.read(segment.file)
            let end = segment.end ?? full.count
            if segment.end != nil, end > full.count || full[end - 1] != 10 {
                throw AppFailure(message: "续接历史尚未完整保存，请稍后重试。")
            }
            for line in full.prefix(end).split(separator: 10) {
                ordinal += 1
                guard let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let kind = record["type"] as? String, let payload = record["payload"] as? [String: Any] else { continue }
                visit(segment.conversation, kind, payload, line.count)
            }
            if let expected = segment.ordinalEnd, ordinal != expected {
                throw AppFailure(message: "本地续接历史身份或边界无法核对。")
            }
        }
    }

    static func workspace(conversation: String, home: URL) -> String? {
        var database: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(database) }
        guard sqlite3_open_v2(home.appendingPathComponent("state_5.sqlite").path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(database, "SELECT cwd FROM threads WHERE id=?", -1, &statement, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(statement, 1, conversation.lowercased(), -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(statement) == SQLITE_ROW, let pointer = sqlite3_column_text(statement, 0) else { return nil }
        let cwd = String(cString: pointer)
        return cwd.hasPrefix("/") ? cwd : nil
    }

    func inheritedCheckpoints(_ checkpointValues: Set<String>, conversation: String) throws -> [String: Set<String>] {
        guard segments.contains(where: { $0.conversation != conversation }) else { return [:] }
        var owners: [String: Set<String>] = [:]
        try visitRecords { owner, kind, payload, _ in
            guard owner != conversation else { return }
            let items: [[String: Any]]
            if kind == "compacted" { items = payload["replacement_history"] as? [[String: Any]] ?? [] }
            else if kind == "response_item" { items = [payload] }
            else { return }
            for item in items where ["compaction", "context_compaction"].contains(item["type"] as? String ?? "") {
                if let value = item["encrypted_content"] as? String, checkpointValues.contains(value) {
                    owners[value, default: []].insert(owner)
                }
            }
        }
        return owners
    }
}
