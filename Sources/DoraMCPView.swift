import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum DoraCommand {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func execute(_ url: URL, _ arguments: [String], timeout seconds: TimeInterval = 45,
                        process: Process = Process()) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            process.executableURL = url
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            process.standardInput = FileHandle.nullDevice
            process.environment = ["HOME": PublicEdition.home.path,
                                   "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                                   "DORA_PUBLIC_LIBRARY": PublicEdition.library.path,
                                   "CODEX_HOME": PublicEdition.codex.path, "TMPDIR": NSTemporaryDirectory(), "LC_CTYPE": "UTF-8"]
            try process.run()
            let timeout = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timeout)
            defer { timeout.cancel() }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard process.terminationStatus == 0 else {
                let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: String]
                throw Failure(message: value?["error"] ?? (text.isEmpty ? "命令未返回结果" : String(text.prefix(650))))
            }
            return text
        }.value
    }
}

private struct PublicExtensionInventory: Decodable {
    let services: [String]
    let skills: [String]
}

@MainActor final class DoraMCPModel: ObservableObject {
    @Published fileprivate var inventory: PublicExtensionInventory?
    @Published var profile = "side"
    @Published var busy = false
    @Published var notice = ""
    @Published var failed = false
    var folder: URL { profile == "side" ? CodexSide.local.codex : PublicEdition.codex }

    func update(_ action: String = "status", value: String? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            guard let helper = Bundle.main.url(forResource: "broker", withExtension: "py", subdirectory: "DoraMCP") else {
                throw DoraCommand.Failure(message: "缺少扩展管理组件")
            }
            guard let python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
                .first(where: FileManager.default.isExecutableFile(atPath:)) else {
                throw DoraCommand.Failure(message: "需要 Python 3")
            }
            let args = ["-I", "-B", helper.path, "--library", PublicEdition.library.path, "--profile", profile, action]
            let result = try await DoraCommand.execute(URL(fileURLWithPath: python), args + (value.map { [$0] } ?? []))
            inventory = try JSONDecoder().decode(PublicExtensionInventory.self, from: Data(result.utf8))
            failed = false
            notice = action == "status" ? "" : "已保存。重新打开所选 Codex 客户端后会加载当前清单。"
        } catch {
            failed = true
            notice = error.localizedDescription
        }
    }
}

struct DoraMCPView: View {
    enum Page { case services, diagnostics, settings }
    @ObservedObject var model: DoraMCPModel
    let page: Page
    @State private var kind = "mcp"
    @State private var removal: String?
    @State private var confirmRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Picker("Codex 资料", selection: $model.profile) {
                    Text("公开版 Side").tag("side")
                    Text("公开版主客户端").tag("primary")
                }.pickerStyle(.menu).fixedSize()
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button { Task { await model.update() } } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
            }
            if !model.notice.isEmpty {
                Label(model.notice, systemImage: model.failed ? "exclamationmark.circle" : "checkmark.circle")
                    .textSelection(.enabled)
            }
            switch page {
            case .services: manager
            case .settings:
                Text("扩展配置").font(.headline)
                Text("项目写入所选公开版客户端的 config.toml 和 skills 文件夹。").foregroundStyle(.secondary)
                Button("打开客户端资料目录") { NSWorkspace.shared.open(model.folder) }
            case .diagnostics:
                Text("扩展诊断").font(.headline)
                if let entries = model.inventory {
                    LabeledContent("已导入 MCP", value: String(entries.services.count))
                    LabeledContent("已安装 Skills", value: String(entries.skills.count))
                }
                Text(model.folder.path).font(.caption.monospaced()).textSelection(.enabled)
                Button("打开客户端日志目录") {
                    let log = model.folder.appendingPathComponent("log")
                    NSWorkspace.shared.open(FileManager.default.fileExists(atPath: log.path) ? log : model.folder)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .disabled(model.busy)
        .task(id: model.profile) {
            model.inventory = nil
            await model.update()
        }
        .confirmationDialog("从所选公开版客户端移除「" + (removal ?? "") + "」？", isPresented: $confirmRemoval) {
            Button("移除", role: .destructive) {
                if let name = removal { Task { await model.update("remove-" + kind, value: name) } }
            }
        }
    }

    private var manager: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("扩展类型", selection: $kind) {
                    Text("MCP").tag("mcp")
                    Text("Skills").tag("skill")
                }.pickerStyle(.segmented).frame(width: 180)
                Spacer()
                Button(kind == "mcp" ? "导入 MCP 配置…" : "导入技能文件夹…") { choose() }
            }
            Text(kind == "mcp" ? "选择含 mcpServers 的 JSON 文件。支持 stdio 和 Streamable HTTP。"
                 : "选择含 SKILL.md 的文件夹。脚本、模板和其他配套文件会一并复制。")
                .font(.callout).foregroundStyle(.secondary)
            if let entries = model.inventory {
                let names = kind == "mcp" ? entries.services : entries.skills
                if names.isEmpty {
                    ContentUnavailableView(kind == "mcp" ? "尚未导入 MCP" : "尚未安装技能",
                                           systemImage: kind == "mcp" ? "point.3.connected.trianglepath.dotted" : "square.stack.3d.up")
                } else {
                    ForEach(names, id: \.self) { name in
                        HStack {
                            Text(name).fontWeight(.medium)
                            Spacer()
                            Button("移除") { removal = name; confirmRemoval = true }
                        }
                        Divider()
                    }
                }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = kind == "mcp"
        panel.canChooseDirectories = kind == "skill"
        panel.allowsMultipleSelection = false
        if kind == "mcp" { panel.allowedContentTypes = [.json] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await model.update("import-" + kind, value: url.path) }
    }
}
