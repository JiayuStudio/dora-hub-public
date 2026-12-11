import Foundation
import SQLite3
import SwiftUI

private func sqliteRows(_ file: URL, _ sql: String, _ parameters: [String] = []) -> [[String]] {
    var db: OpaquePointer?
    let status = sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil)
    defer { sqlite3_close(db) }
    guard status == SQLITE_OK else { return [] }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
    defer { sqlite3_finalize(statement) }
    for (i, value) in parameters.enumerated() {
        sqlite3_bind_text(statement, Int32(i + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }
    var rows: [[String]] = []
    while sqlite3_step(statement) == SQLITE_ROW {
        rows.append((0..<sqlite3_column_count(statement)).map { index in
            sqlite3_column_text(statement, index).map { String(cString: $0) } ?? ""
        })
    }
    return rows
}

func conversationNumber(title: String, created: String) -> String? {
    if let match = title.range(of: #"^\s*(?:☁️\s*)?[0-9]{2}·[0-9]{4}-[0-9]{2}[0-9AB](?=\s|[|｜]|$)"#, options: .regularExpression),
       let number = title[match].range(of: #"[0-9]{2}·[0-9]{4}-[0-9]{2}[0-9AB]"#, options: .regularExpression) {
        return String(title[number])
    }
    guard let seconds = Double(created), seconds.isFinite, seconds > 0 else { return nil }
    let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "Asia/Shanghai"); formatter.dateFormat = "yy·MMdd-HHmm"
    let parts = formatter.string(from: Date(timeIntervalSince1970: seconds))
    guard let minutes = Int(parts.suffix(2)) else { return nil }
    return String(parts.dropLast(2)) + String(minutes / 5, radix: 12, uppercase: true)
}

func conversationDisplayTitle(_ title: String) -> String {
    let name = title.replacingOccurrences(of: #"^\s*(?:☁️\s*)?[0-9]{2}·[0-9]{4}-[0-9]{2}[0-9AB]\s*[|｜]?\s*"#, with: "", options: .regularExpression)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? title : name
}

struct LocalConversationSummary: Sendable {
    var number: String
    var title: String
}

func localConversationSummaries(_ home: URL, ids: Set<String>) -> [String: LocalConversationSummary] {
    guard !ids.isEmpty else { return [:] }
    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
    return Dictionary(uniqueKeysWithValues: sqliteRows(home.appendingPathComponent("state_5.sqlite"),
        "SELECT id, COALESCE(NULLIF(name,''), title), created_at FROM threads WHERE id IN (\(placeholders))", Array(ids)).map { row in
        (row[0], LocalConversationSummary(number: conversationNumber(title: row[1], created: row[2]) ?? "", title: row[1]))
    })
}

func localConversationNumbers(_ home: URL, ids: Set<String>) -> [String: String] {
    localConversationSummaries(home, ids: ids).compactMapValues { $0.number.isEmpty ? nil : $0.number }
}

func localThreadExists(_ home: URL, id: String) -> Bool {
    !sqliteRows(home.appendingPathComponent("state_5.sqlite"), "SELECT id FROM threads WHERE id=? LIMIT 1", [id]).isEmpty
}

func localActivityPaths(_ home: URL, ids: Set<String>) -> [String: URL] {
    guard !ids.isEmpty else { return [:] }
    let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
    let root = home.resolvingSymlinksInPath()
    return Dictionary(uniqueKeysWithValues: sqliteRows(home.appendingPathComponent("state_5.sqlite"),
        "SELECT id, rollout_path FROM threads WHERE id IN (\(placeholders))", Array(ids)).compactMap { row in
        let file = URL(fileURLWithPath: row[1]).resolvingSymlinksInPath()
        guard file.pathExtension == "jsonl", ["sessions", "archived_sessions"].contains(where: {
            file.path.hasPrefix(root.appendingPathComponent($0).path + "/")
        }) else { return nil }
        return (row[0], file)
    })
}

struct LocalChat: Identifiable, Sendable {
    var id: String
    var title: String
    var project: String
    var section: String
    var number: String
    var file: String
}

func localChats(_ home: URL, credential: Data?, includeAll: Bool = false) -> [LocalChat] {
    let auth = credential.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    let owner = (auth?["tokens"] as? [String: Any])?["account_id"] as? String ?? ""
    let global = (try? Data(contentsOf: home.appendingPathComponent(".codex-global-state.json")))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    let scope = global["electron-account-renderer-state-v1"] as? [String: Any]
    let renderer = credential.flatMap { try? rendererOwner($0) }
    let slot = renderer.flatMap { (scope?["inactive"] as? [String: [String: Any]])?[$0] }
    let current = includeAll || scope == nil || renderer != nil && renderer == scope?["owner"] as? String
    let globals = current ? global : slot?["globals"] as? [String: Any] ?? [:]
    let atoms = (current ? global["electron-persisted-atom-state"] : slot?["atoms"]) as? [String: Any] ?? [:]
    let workspace = credential.flatMap { try? accountInfo($0).workspace } ?? ""
    let layout = (atoms["sidebar-custom-sections-v3"] as? [String: [String: Any]])?[workspace]
    var sectionNames: [String: String] = [:]
    for section in layout?["sections"] as? [[String: Any]] ?? [] {
        guard let name = (section["label"] ?? section["name"] ?? section["title"]) as? String else { continue }
        for key in section["itemKeys"] as? [String] ?? [] where key.hasPrefix("codex:thread:local:") {
            sectionNames[String(key.dropFirst("codex:thread:local:".count))] = name
        }
    }
    let labels = globals["electron-workspace-root-labels"] as? [String: String] ?? [:]
    let assignments = globals["thread-project-assignments"] as? [String: [String: Any]] ?? [:]
    let projects = globals["local-projects"] as? [String: [String: Any]] ?? [:]
    let rows = sqliteRows(home.appendingPathComponent("state_5.sqlite"), """
        SELECT t.id, COALESCE(NULLIF(t.name,''), t.title), t.created_at, t.cwd, t.rollout_path, s.name, p.name FROM threads t
        LEFT JOIN thread_sections s ON s.id=t.thread_section_id LEFT JOIN projects p ON p.id=t.project_id
        WHERE t.archived=0 AND t.attached_thread_parent_id IS NULL AND t.source NOT LIKE '%"subagent"%'
          AND (t.preview<>'' OR t.first_user_message<>'' OR t.has_user_event=1)
          AND (?='all' OR t.creator_account_id IS NULL OR t.creator_account_id=?)
        ORDER BY t.recency_at DESC, t.updated_at DESC
        """, [includeAll ? "all" : "owner", owner])
    let sessionPath = home.resolvingSymlinksInPath().appendingPathComponent("sessions").path + "/"
    return rows.compactMap { row in
        let rollout = URL(fileURLWithPath: row[4]).resolvingSymlinksInPath()
        guard rollout.pathExtension == "jsonl", rollout.path.hasPrefix(sessionPath) else { return nil }
        let legacyProject = (assignments[row[0]]?["projectId"] as? String).flatMap { projects[$0]?["name"] as? String }
        let project = row[6].isEmpty ? (legacyProject ?? labels[row[3]] ?? (row[3].isEmpty ? "本地" : URL(fileURLWithPath: row[3]).lastPathComponent)) : row[6]
        return LocalChat(id: row[0], title: row[1].isEmpty ? "未命名对话" : row[1], project: project,
            section: row[5].isEmpty ? sectionNames[row[0]] ?? "" : row[5], number: conversationNumber(title: row[1], created: row[2]) ?? "", file: row[4])
    }
}

struct LocalMessage: Identifiable, Sendable {
    var id: Int
    var role: String
    var text: String
}

func localMessages(_ home: URL, _ chat: LocalChat) -> [LocalMessage] {
    let saved = sqliteRows(home.appendingPathComponent("thread_history_1.sqlite"),
        "SELECT item_type, item_json FROM thread_items WHERE thread_id=? AND item_type IN ('userMessage','agentMessage') ORDER BY rollout_ordinal DESC LIMIT 200", [chat.id]).reversed()
    var messages: [LocalMessage] = []
    for row in saved {
        guard let item = try? JSONSerialization.jsonObject(with: Data(row[1].utf8)) as? [String: Any] else { continue }
        let text = item["text"] as? String ?? (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        if !text.isEmpty { messages.append(LocalMessage(id: messages.count, role: row[0] == "userMessage" ? "你" : "Codex", text: text)) }
    }
    if !messages.isEmpty { return messages }
    let file = URL(fileURLWithPath: chat.file).resolvingSymlinksInPath()
    guard file.path.hasPrefix(home.resolvingSymlinksInPath().path + "/sessions/"), let reader = try? FileHandle(forReadingFrom: file) else { return [] }
    defer { try? reader.close() }
    guard let end = try? reader.seekToEnd() else { return [] }
    try? reader.seek(toOffset: end > 8_000_000 ? end - 8_000_000 : 0)
    guard let data = try? reader.readToEnd() else { return [] }
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              event["type"] as? String == "response_item", let item = event["payload"] as? [String: Any],
              item["type"] as? String == "message", let role = item["role"] as? String, ["user", "assistant"].contains(role) else { continue }
        let text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        if !text.isEmpty { messages.append(LocalMessage(id: messages.count, role: role == "user" ? "你" : "Codex", text: text)) }
    }
    return Array(messages.suffix(200))
}

struct LocalWorkspaceView: View {
    private enum Scope: Hashable {
        case all, unassigned, account(String)
    }

    @ObservedObject var launcher: Launcher
    @Environment(\.teamSkin) private var skin
    @State private var scope = Scope.all
    @State private var chats: [LocalChat] = []
    @State private var selection: String?
    @State private var messages: [LocalMessage] = []
    @State private var search = ""
    @State private var loading = false
    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(chats.filter { search.isEmpty || ($0.title + $0.project + $0.section + $0.number).localizedCaseInsensitiveContains(search) }) { chat in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(chat.title).lineLimit(1)
                        Text([chat.number, chat.section, chat.project].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }.tag(chat.id)
                }
            }.scrollContentBackground(.hidden).background(TeamPaper())
                .navigationSplitViewColumnWidth(min: 240, ideal: 340)
                .searchable(text: $search, prompt: "搜索对话、分区或项目")
                .safeAreaInset(edge: .top) {
                    Picker("记录", selection: $scope) {
                        Text("全部本地记录").tag(Scope.all)
                        Text("未归属的本地记录").tag(Scope.unassigned)
                        ForEach(launcher.accounts) { Text($0.name).tag(Scope.account($0.id)) }
                    }.padding(8).background(TeamTitleSurface())
                }
        } detail: {
            Group {
                if let chat = chats.first(where: { $0.id == selection }) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 18) {
                            Text(chat.title).font(.title2.bold()).textSelection(.enabled)
                            Text("本地只读 · 最近 200 条文字消息").font(.caption).foregroundStyle(.secondary)
                            ForEach(messages) { message in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(message.role).font(.caption.bold()).foregroundStyle(.secondary)
                                    Text(message.text).textSelection(.enabled)
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                                    .modifier(TeamCard(color: skin.blue))
                            }
                            if messages.isEmpty { Text("暂无可读取的本地文字记录").foregroundStyle(.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
                    }
                } else if loading { ProgressView() }
                else { ContentUnavailableView("本地工作区", systemImage: "folder", description: Text(chats.isEmpty ? "这个范围没有已保存在本机的对话。" : "选择一条已保存在本机的对话。")) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(TeamPaper())
        }.frame(minWidth: 700, minHeight: 420)
            .toolbar { Button("刷新", systemImage: "arrow.clockwise") { refresh() } }
            .onAppear(perform: refresh)
            .onChange(of: scope) { _, _ in refresh() }
            .task(id: selection) {
                messages = []
                if let chat = chats.first(where: { $0.id == selection }) {
                    let home = launcher.sessions.sharedHome
                    let result = await Task.detached { localMessages(home, chat) }.value
                    if !Task.isCancelled { messages = result }
                }
            }
    }
    func refresh() {
        let selected = scope, home = launcher.sessions.sharedHome
        let credential: Data?
        if case .account(let id) = selected {
            credential = try? Data(contentsOf: launcher.sessions.authFile(id))
        } else {
            credential = nil
        }
        selection = nil; chats = []; loading = true
        Task {
            let result = await Task.detached { localChats(home, credential: credential, includeAll: selected == .all) }.value
            guard selected == scope else { return }
            chats = result; selection = result.first?.id; loading = false
        }
    }
}
