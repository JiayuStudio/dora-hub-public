import AppKit
import SwiftUI

private enum ActivityFilter: String, CaseIterable {
    case all = "全部", live = "进行中", problem = "异常", success = "完成", canceled = "取消"
}

private struct ActivityRecord: Identifiable {
    let event: RouteEvent
    let connected: Bool
    var id: String { event.id }
    var time: Date { event.openedAt ?? event.at }
    var model: String { event.model.isEmpty ? event.requestedModel : event.model }
    var channel: String {
        switch event.destination {
        case "official": return "官方账号"
        case "api": return event.provider.isEmpty ? "第三方 API" : event.provider
        case "local": return "本地模型"
        default: return "未知渠道"
        }
    }
    var status: (filter: ActivityFilter, title: String, symbol: String) {
        switch event.phase {
        case "completed": return (.success, "完成", "checkmark.circle.fill")
        case "canceled", "cancelled": return (.canceled, "取消", "minus.circle")
        case "failed": return (.problem, "失败", "xmark.circle.fill")
        case "interrupted": return (.problem, "中断", "exclamationmark.triangle.fill")
        case "connecting", "streaming":
            guard connected else { return (.problem, "待更新", "clock.badge.questionmark") }
            return event.phase == "streaming" ? (.live, "回传中", "waveform") : (.live, "连接中", "ellipsis.circle")
        default: return (.problem, "未知", "questionmark.circle")
        }
    }

    func matches(_ query: String) -> Bool {
        query.isEmpty || [model, event.requestedModel, channel, event.http.map { "HTTP \($0)" } ?? ""]
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }

    var firstResponse: TimeInterval? {
        guard let start = event.openedAt, let first = event.startedAt, first >= start else { return nil }
        return first.timeIntervalSince(start)
    }
    func duration(now: Date) -> TimeInterval? {
        guard let start = event.openedAt else { return nil }
        let end = status.filter == .live ? now : event.at
        guard (status.filter == .live || RouteEvent.terminalPhases.contains(event.phase)), end >= start else { return nil }
        return end.timeIntervalSince(start)
    }
    static func format(_ interval: TimeInterval?) -> String {
        guard let interval else { return "—" }
        if interval < 1 { return String(format: "%.0f ms", interval * 1000) }
        if interval < 60 { return String(format: "%.2f s", interval) }
        return String(format: "%.1f min", interval / 60)
    }

    // The bridge has already checked the allowed fields against the credential.
    // Recheck the shape at the clipboard boundary, including older on-disk receipts.
    var diagnostics: [(String, String)] {
        guard let d = event.juapiDiagnostic else { return [] }
        var fields = [(String, String)]()
        func append(_ label: String, _ value: String?, _ pattern: String) {
            guard let value, value.utf8.count <= 128,
                  value.range(of: pattern, options: .regularExpression) != nil,
                  value.range(of: #"(?i)sk[-_]|api[-_]?key|bearer|ghp_|eyJ"#, options: .regularExpression) == nil else { return }
            fields.append((label, value))
        }
        append("错误码", d.code, #"\A[a-zA-Z0-9_-]{1,56}\z"#)
        append("参数字段", d.param, #"\A[A-Za-z_][A-Za-z0-9_.\[\]]*\z"#)
        append("请求 ID", d.requestID, #"\A(?:(?:req|request|rid)[_-][a-zA-Z0-9_-]{4,110}|[0-9a-fA-F-]{16,64}|[0-9]{10,24}[a-zA-Z0-9_-]{2,60})\z"#)
        return fields
    }

    // Exclude free text, model aliases, channel names, identities and conversation IDs.
    func summary(now: Date) -> String {
        var lines = [time.ISO8601Format(), status.title]
        if let code = event.http { lines.append("HTTP \(code)") }
        lines.append("首响 " + Self.format(firstResponse))
        lines.append("耗时 " + Self.format(duration(now: now)))
        if let tokens = event.tokens { lines.append("Token \(tokens.total)") }
        lines += diagnostics.map { $0.0 + " " + $0.1 }
        return lines.joined(separator: "\n")
    }
}

struct DoraActivity: View {
    @ObservedObject var monitor: RouteMonitor
    private let focusID: String?
    private let problemsOnly: Bool
    @State private var query = ""
    @State private var filter: ActivityFilter
    @State private var expanded: String?
    @State private var wide = false
    @FocusState private var searching: Bool

    init(monitor: RouteMonitor, focusID: String? = nil, problemsOnly: Bool = false) {
        self.monitor = monitor
        self.focusID = focusID
        self.problemsOnly = problemsOnly
        _expanded = State(initialValue: focusID)
        _filter = State(initialValue: problemsOnly && focusID == nil ? .problem : .all)
    }

    private func applySelection() {
        query = ""
        expanded = focusID
        filter = problemsOnly && focusID == nil ? .problem : .all
    }

    private func visibleRecords(_ records: [ActivityRecord]) -> [ActivityRecord] {
        var result = records.filter { filter == .all || $0.status.filter == filter }
        if let focusID, let index = result.firstIndex(where: { $0.id == focusID }), index > 0 {
            let selected = result.remove(at: index)
            result.insert(selected, at: 0)
        }
        return result
    }

    var body: some View {
        // TeamRouteLane groups concurrent calls. Any running lane implies a fresh
        // bridge snapshot for every active event in this same feed.
        let connected = monitor.lanes.contains(where: \.running)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let records = monitor.receipts.map { ActivityRecord(event: $0, connected: connected) }
            .filter { $0.matches(needle) }
        let results = visibleRecords(records)
        let now = Date()
        VStack(alignment: .leading, spacing: 0) {
            controls(records).padding(.bottom, 18)
            if results.isEmpty {
                empty
            } else {
                HStack(spacing: 12) {
                    Text("发起时间").frame(width: 72, alignment: .leading)
                    Text("模型与渠道").frame(maxWidth: .infinity, alignment: .leading)
                    Text("状态").frame(width: 84, alignment: .leading)
                    if wide { Text("首响").frame(width: 82, alignment: .trailing) }
                    Text("耗时").frame(width: 82, alignment: .trailing)
                    if wide { Text("Token").frame(width: 100, alignment: .trailing) }
                    Color.clear.frame(width: 14, height: 1)
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.horizontal, 12)
                .padding(.bottom, 8)
                Divider()
                LazyVStack(spacing: 0) {
                    ForEach(results) { item in
                        ActivityRow(record: item, now: now, wide: wide, expanded: $expanded)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .onChange(of: focusID) { _, _ in applySelection() }
        .onChange(of: problemsOnly) { _, _ in applySelection() }
        .background(GeometryReader { geometry in
            Color.clear.onChange(of: geometry.size.width >= 760, initial: true) { _, value in wide = value }
        })
    }

    private func controls(_ records: [ActivityRecord]) -> some View {
        let counts = Dictionary(grouping: records, by: { $0.status.filter }).mapValues(\.count)
        let layout = wide ? AnyLayout(HStackLayout(spacing: 18)) : AnyLayout(VStackLayout(spacing: 12))
        return layout {
            Picker("状态", selection: $filter) {
                ForEach(ActivityFilter.allCases, id: \.self) { scope in
                    let count = scope == .all ? records.count : counts[scope, default: 0]
                    Text("\(scope.rawValue) \(count)").tag(scope)
                }
            }
            .labelsHidden().pickerStyle(.segmented).frame(maxWidth: wide ? 490 : .infinity)
            if wide { Spacer(minLength: 0) }
            HStack(spacing: 7) {
                Button { searching = true } label: { Image(systemName: "magnifyingglass") }
                    .keyboardShortcut("f", modifiers: .command).accessibilityLabel("搜索").help("搜索 ⌘F")
                TextField("模型、渠道或 HTTP 状态码", text: $query)
                    .textFieldStyle(.plain).focused($searching).foregroundStyle(.primary)
                if !query.isEmpty {
                    Button { query = ""; searching = true } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("清空搜索").help("清空搜索")
                }
            }
            .buttonStyle(.plain).foregroundStyle(.secondary).padding(.vertical, 7).padding(.horizontal, 10)
            .frame(minWidth: 215, maxWidth: wide ? 310 : .infinity)
            .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(searching ? Color.accentColor : .clear))
        }
    }

    private var empty: some View {
        let filtered = !query.isEmpty || filter != .all
        return VStack(spacing: 12) {
            Image(systemName: filtered ? "magnifyingglass" : "clock.arrow.circlepath")
                .font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
            Text(filtered ? "没有匹配的请求" : "暂无请求").font(.headline)
            if filtered {
                Button("清除筛选") { query = ""; filter = .all }
            } else {
                Text("通过主 Bridge 使用官方账号或第三方 API 后，最近的请求会显示在这里。")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity).padding(.vertical, 72)
    }
}

private struct ActivityRow: View {
    let record: ActivityRecord
    let now: Date
    let wide: Bool
    @Binding var expanded: String?
    @Environment(\.colorScheme) private var scheme
    @State private var hover = false
    @State private var copied: Bool?

    private var event: RouteEvent { record.event }
    private var open: Bool { expanded == record.id }
    private var accent: Color {
        let dark = scheme == .dark
        switch record.status.filter {
        case .success: return dark ? Color(red: 0.35, green: 0.66, blue: 1) : Color(red: 0.05, green: 0.35, blue: 0.73)
        case .live: return dark ? Color(red: 0.77, green: 0.54, blue: 1) : Color(red: 0.47, green: 0.2, blue: 0.74)
        case .problem where event.phase == "failed":
            return dark ? Color(red: 1, green: 0.49, blue: 0.47) : Color(red: 0.76, green: 0.18, blue: 0.18)
        case .problem: return dark ? Color(red: 1, green: 0.71, blue: 0.39) : Color(red: 0.61, green: 0.31, blue: 0)
        default: return .secondary
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded = open ? nil : record.id
                copied = nil
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.time, format: .dateTime.hour().minute().second()).font(.callout)
                        Text(record.time, format: .dateTime.month(.twoDigits).day(.twoDigits))
                            .font(.caption).foregroundStyle(.secondary)
                    }.frame(width: 72, alignment: .leading)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(record.model.isEmpty ? "未知模型" : record.model).font(.body.weight(.semibold))
                            .truncationMode(.middle)
                        Text(record.channel).font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Image(systemName: record.status.symbol).frame(width: 16)
                            Text(record.status.title)
                        }.foregroundStyle(accent).font(.callout.weight(.medium))
                        if let http = event.http { Text("HTTP \(http)").font(.caption).foregroundStyle(.secondary) }
                    }.frame(width: 84, alignment: .leading)
                    if wide {
                        Text(ActivityRecord.format(record.firstResponse)).frame(width: 82, alignment: .trailing)
                    }
                    Text(ActivityRecord.format(record.duration(now: now))).frame(width: 82, alignment: .trailing)
                    if wide {
                        Text(event.tokens?.total.formatted() ?? "—").frame(width: 100, alignment: .trailing)
                    }
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 14)
                }
                .lineLimit(1).monospacedDigit().font(.callout).padding(12).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityValue(open ? "已展开" : "已折叠").onHover { hover = $0 }
            if open { details }
        }
        .background(open ? accent.opacity(0.08) : Color.primary.opacity(hover ? 0.04 : 0))
        Divider()
    }

    private func field(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var details: some View {
        let first = ActivityRecord.format(record.firstResponse)
        let elapsed = ActivityRecord.format(record.duration(now: now))
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                Text("首响  \(first)").help("从发起请求到 Bridge 开始回传")
                Text("耗时  \(elapsed)")
                Spacer()
                Button {
                    let clipboard = NSPasteboard.general
                    clipboard.clearContents()
                    copied = clipboard.setString(record.summary(now: Date()), forType: .string)
                } label: {
                    Label(copied.map { $0 ? "已复制" : "复制失败" } ?? "复制脱敏摘要",
                          systemImage: copied == true ? "checkmark" : "doc.on.doc")
                }
                .help("仅复制时间、状态、耗时、Token 总量和脱敏诊断字段")
                .task(id: copied) {
                    guard copied != nil else { return }
                    do { try await Task.sleep(for: .seconds(2)); copied = nil } catch {}
                }
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                field("发起时间", record.time.formatted(date: .numeric, time: .standard))
                field("实际模型", record.model.isEmpty ? "未知" : record.model)
                if !event.requestedModel.isEmpty && event.requestedModel != record.model {
                    field("请求模型", event.requestedModel)
                }
                field("渠道", record.channel)
                if !event.operation.isEmpty { field("操作", event.operation) }
                if !event.reason.isEmpty { field("说明", event.reason) }
                if let tokens = event.tokens {
                    field("Token", "总计 \(tokens.total.formatted())")
                    let parts = usageParts(tokens)
                    if !parts.isEmpty { field("分项", parts) }
                } else {
                    field("Token", record.status.filter == .live ? "等待回执" : "未上报")
                }
                ForEach(record.diagnostics, id: \.0) { label, value in field(label, value) }
            }
        }
        .font(.callout).monospacedDigit().padding(.leading, wide ? 30 : 12).padding(.trailing, 12)
        .padding(.bottom, 18)
    }

    private func usageParts(_ tokens: TokenUsage) -> String {
        let metrics: [(UsageTokenField, String)] = [(.input, "输入"), (.output, "输出"), (.cached, "缓存命中"),
                                                    (.cacheWrite, "缓存写入"), (.reasoning, "推理")]
        return metrics.compactMap { field, label in
            tokens.reports(field) ? "\(label) \(tokens.value(for: field).formatted())" : nil
        }.joined(separator: "    ")
    }
}
