import AppKit
import SwiftUI

struct SignalMemoryReference: Decodable {
    let uri: String
    let title: String
    let text: String
    let digest: String
}

@MainActor
struct SignalMemoryView: View {
    @ObservedObject var data: SignalData
    private let memoryRoot = AppPaths().root
    @State private var automatic = false
    @State private var externalRecall = false
    @State private var readReceipt: SignalMemoryReceipt?
    @State private var writeReceipt: SignalMemoryReceipt?
    @State private var queuedWrites = 0
    @State private var connection: Connection?
    @State private var query = ""
    @State private var submittedQuery = ""
    @State private var results: SearchResults?
    @State private var reference: SignalMemoryReference?
    @State private var copiedURI: String?
    @State private var pending: Request?
    @State private var searchGeneration = UUID()

    private var canUseMemory: Bool { ["Online", "Hybrid"].contains(data.mode) }
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSourceLookup: Bool { trimmedQuery.hasPrefix("viking://") }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            connectionSection
            automaticSection
            Divider()
            if canUseMemory {
                searchControls
                if let results {
                    searchResults(results)
                }
                if let reference {
                    referencePreview(reference)
                }
            } else {
                Text(modeDescription)
                    .foregroundStyle(.secondary)
            }
            if let pending {
                ProgressView(pending.label)
                    .controlSize(.small)
                    .font(.caption)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(SoftFace(radius: 20))
        .task {
            automatic = SignalMemoryRuntime.enabled(memoryRoot)
            externalRecall = SignalMemoryRuntime.permitsOutsideCodex(memoryRoot)
            while !Task.isCancelled {
                (readReceipt, writeReceipt, queuedWrites) = SignalMemoryRuntime.receipts(memoryRoot)
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        .onChange(of: data.busy) { _, busy in
            if !busy { pending = nil }
        }
        .onChange(of: canUseMemory) { _, available in
            guard !available else { return }
            searchGeneration = UUID()
            results = nil
            reference = nil
            submittedQuery = ""
            if pending != .checking { pending = nil }
        }
    }

    private var modeDescription: String {
        switch data.mode {
        case "Offline":
            return "Offline 继续使用本机上下文胶囊。切换到 Online 或 Hybrid 后可检索 OpenViking 记忆。"
        default:
            return "连接 Dora Hub Public 服务后，Online 和 Hybrid 可检索记忆。"
        }
    }

    private var automaticSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("自动读取并保存 Codex 对话", isOn: Binding(get: { automatic }, set: { next in
                changeMarker(next, name: "enabled") { automatic = next }
            }))
            .disabled(!FileManager.default.fileExists(atPath: memoryRoot.appendingPathComponent("openviking-connections/main.json").path))
            Text("先在 OpenViking 页面连接自己的实例。开启后，受管 Codex 可读取相关记忆，并保存本轮用户输入和最终回复。")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("允许第三方模型线路读取记忆", isOn: Binding(get: { externalRecall }, set: { next in
                changeMarker(next, name: "external-recall") { externalRecall = next }
            })).disabled(!automatic)
            if let readReceipt {
                Text(receiptLine("上次读取", readReceipt, result: "召回 \(readReceipt.count) 条")).font(.caption).foregroundStyle(.secondary)
            }
            if let writeReceipt {
                Text(receiptLine("上次写入", writeReceipt, result: "已保存")).font(.caption).foregroundStyle(.secondary)
            }
            if queuedWrites > 0 {
                Text("\(queuedWrites) 轮待同步").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func changeMarker(_ enabled: Bool, name: String, completion: () -> Void) {
        do { try SignalMemoryRuntime.setMarker(enabled, name: name, root: memoryRoot); completion() }
        catch { data.message = "无法保存自动记忆设置。" }
    }

    private func receiptLine(_ title: String, _ receipt: SignalMemoryReceipt, result: String) -> String {
        let time = Date(timeIntervalSince1970: receipt.at).formatted(date: .abbreviated, time: .standard)
        return title + " " + time + " · " + (receipt.issue ?? result)
    }

    private var connectionSection: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 16) {
                connectionDetails.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                connectionButton
            }
            VStack(alignment: .leading, spacing: 10) {
                connectionDetails
                connectionButton
            }
        }
    }

    private var connectionDetails: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("本机 OpenViking").font(.headline).accessibilityAddTraits(.isHeader)
            if let connection {
                let state = connection.ready ? "已就绪" : "未就绪"
                Text(connection.version.isEmpty ? state : "\(state) · \(connection.version)")
                    .fontWeight(.medium)
                if let message = connection.message, !message.isEmpty {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } else {
                Text("尚未检查").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    private var connectionButton: some View {
        Button("检查本机连接", action: checkConnection)
            .buttonStyle(SoftButton())
            .disabled(data.busy)
            .fixedSize()
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("支持关键词或 viking:// 来源地址")
                .font(.caption)
                .foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    searchField.frame(minWidth: 180)
                    searchButton
                }
                VStack(alignment: .leading, spacing: 8) {
                    searchField
                    searchButton
                }
            }
        }
    }

    private var searchField: some View {
        TextField("输入要查找的内容", text: $query)
            .accessibilityLabel("关键词或 OpenViking 来源地址")
            .onSubmit(search)
    }

    private var searchButton: some View {
        Button(isSourceLookup ? "读取来源" : "语义检索", action: search)
            .buttonStyle(SoftButton())
            .disabled(trimmedQuery.isEmpty || data.busy)
            .fixedSize()
    }

    private func searchResults(_ results: SearchResults) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("检索结果 · \(submittedQuery)")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
            if results.items.isEmpty {
                Text("未找到相关记忆。可以换个说法再检索。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(results.items) { item in
                let selected = reference?.uri == item.uri
                Button { read(item.uri, expectedURI: item.uri) } label: {
                    HStack(spacing: 8) {
                        Text(verbatim: item.title)
                            .fontWeight(selected ? .semibold : .regular)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Image(systemName: selected ? "doc.text" : "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(data.busy)
                .accessibilityHint("打开来源预览")
                .accessibilityAddTraits(selected ? .isSelected : [])
                Divider()
            }
        }
    }

    private func referencePreview(_ reference: SignalMemoryReference) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: reference.title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
            Text("来源 \(reference.uri)")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Divider()
            Text("原文片段").font(.caption.weight(.medium))
            Text(verbatim: reference.text)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Button("复制参考到 Codex") {
                guard canUseMemory, !data.busy else { return }
                let excerpt = "OpenViking 参考 · \(reference.title)\n来源 \(reference.uri)\n摘要校验 \(reference.digest)\n\n\(reference.text)"
                NSPasteboard.general.clearContents()
                if NSPasteboard.general.setString(excerpt, forType: .string) {
                    copiedURI = reference.uri
                } else {
                    data.message = "无法复制来源参考。"
                }
            }
            .buttonStyle(SoftButton())
            .disabled(data.busy)
            if copiedURI == reference.uri {
                Text("已复制。可将来源和原文粘贴到 Codex 对话。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .modifier(SoftFace(inset: true, radius: 12))
    }

    private func checkConnection() {
        guard !data.busy else { return }
        pending = .checking
        connection = nil
        data.call("signalMemoryStatus", [:]) { value in
            guard let response = reviewDecode(Connection.self, value) else {
                data.message = "无法读取 OpenViking 连接状态。"
                return
            }
            connection = response
        }
    }

    private func search() {
        let submitted = trimmedQuery
        guard canUseMemory, !data.busy, !submitted.isEmpty else { return }
        results = nil
        reference = nil
        copiedURI = nil
        if isSourceLookup {
            read(submitted)
            return
        }
        let generation = searchGeneration
        pending = .searching
        data.call("signalMemorySearch", ["query": submitted]) { value in
            guard canUseMemory, searchGeneration == generation else { return }
            guard let response = reviewDecode(SearchResults.self, value) else {
                data.message = "无法读取 OpenViking 检索结果。"
                return
            }
            submittedQuery = submitted
            results = response
        }
    }

    private func read(_ uri: String, expectedURI: String? = nil) {
        guard canUseMemory, !data.busy else { return }
        let generation = searchGeneration
        pending = .reading
        reference = nil
        data.call("signalMemoryRead", ["uri": uri]) { value in
            guard canUseMemory, searchGeneration == generation else { return }
            guard let response = reviewDecode(SignalMemoryReference.self, value),
                  expectedURI == nil || response.uri == expectedURI else {
                data.message = "OpenViking 未返回所选来源的正文。"
                return
            }
            reference = response
        }
    }

    private struct Connection: Decodable {
        let ready: Bool
        let version: String
        let message: String?
    }

    private struct SearchResults: Decodable {
        let items: [SearchResult]
    }

    private struct SearchResult: Decodable, Identifiable {
        let uri: String
        let title: String
        var id: String { uri }
    }

    private enum Request {
        case checking, searching, reading

        var label: String {
            switch self {
            case .checking: return "正在检查连接"
            case .searching: return "正在检索记忆"
            case .reading: return "正在读取来源"
            }
        }
    }
}
