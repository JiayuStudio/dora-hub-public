import SwiftUI
import AppKit
import Foundation

private struct DoraLocalWeight: Decodable, Identifiable {
    let id: String
    let title: String
    let detail: String
    let size: Int64
    let status: String
    let action: String?
    let progress: Double?
}

private struct DoraLocalInventory: Decodable {
    let native: [DoraLocalWeight]
    let studio: [DoraLocalWeight]
    let studioInstalled: Bool
    let runtime: Bool
    let notice: String?
}

@MainActor private final class DoraLocalLibrary: ObservableObject {
    static let shared = DoraLocalLibrary()
    @Published var inventory: DoraLocalInventory?
    @Published var checking = false
    @Published var activeID: String?
    @Published var receipt = ""
    @Published var readError = ""
    private var download: Process?
    private var paused = false

    private func call(_ arguments: [String], timeout: TimeInterval = 45,
                      process: Process = Process()) async throws -> String {
        guard let script = Bundle.main.url(forResource: "dora_models", withExtension: "py", subdirectory: "Review") else {
            throw DoraCommand.Failure(message: "缺少本地模型管理组件。")
        }
        let python = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
        guard let python else { throw DoraCommand.Failure(message: "未找到 Python 3。") }
        return try await DoraCommand.execute(URL(fileURLWithPath: python), ["-E", "-s", "-B", script.path] + arguments,
                                             timeout: timeout, process: process)
    }

    func refresh() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        do {
            let json = try await call(["status"])
            inventory = try JSONDecoder().decode(DoraLocalInventory.self, from: Data(json.utf8))
            readError = ""
        } catch {
            readError = error.localizedDescription
        }
    }

    func perform(_ row: DoraLocalWeight) async {
        guard activeID == nil, let action = row.action else { return }
        activeID = row.id
        receipt = ""
        paused = false
        let process = Process()
        download = action == "download" ? process : nil
        defer { download = nil; activeID = nil }
        do {
            _ = try await call([action, row.id], timeout: action == "download" ? 86_400 : 300, process: process)
            let result = action == "download" ? "下载完成" : (action == "load" ? "已加载" : "已释放")
            receipt = row.title + " · " + result
        } catch {
            receipt = paused ? "下载已暂停，可继续下载。" : error.localizedDescription
        }
        await refresh()
    }

    func downloadRepository(_ repository: String) async {
        guard activeID == nil else { return }
        activeID = "studio-download"
        receipt = ""
        defer { activeID = nil }
        do {
            _ = try await call(["studio-download", repository], timeout: 86_500)
            receipt = repository + " · 下载完成"
        } catch {
            receipt = error.localizedDescription
        }
        await refresh()
    }

    func configureTool(_ name: String, remove: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.message = "选择本机已安装的 " + name + " 可执行文件。"
        do {
            let folder = PublicEdition.library.appendingPathComponent("local-tools", isDirectory: true)
            let marker = folder.appendingPathComponent(name + ".path")
            if remove {
                if FileManager.default.fileExists(atPath: marker.path) { try FileManager.default.removeItem(at: marker) }
            } else {
                guard panel.runModal() == .OK, let file = panel.url else { return }
                guard file.lastPathComponent == name, FileManager.default.isExecutableFile(atPath: file.path) else {
                    throw DoraCommand.Failure(message: "请选择名为 " + name + " 的可执行文件。")
                }
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                       attributes: [.posixPermissions: 0o700])
                try privateWrite(Data(file.path.utf8), to: marker)
            }
            receipt = remove ? "已断开 " + name : "已连接 " + name
            Task { await refresh() }
        } catch { receipt = error.localizedDescription }
    }

    func pauseDownload() {
        if let download, download.isRunning {
            paused = true
            download.terminate()
        }
    }
}

@MainActor struct DoraLocalModelsView: View {
    @ObservedObject private var library = DoraLocalLibrary.shared
    @State private var repository = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("离线模型").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Menu("连接本地工具") {
                    Button("选择 llama-server…") { library.configureTool("llama-server") }
                    Button("选择 LM Studio 的 lms…") { library.configureTool("lms") }
                    if library.inventory?.studioInstalled == true {
                        Button("断开 LM Studio") { library.configureTool("lms", remove: true) }
                    }
                    if library.inventory?.runtime == true {
                        Button("移除 llama-server 连接") { library.configureTool("llama-server", remove: true) }
                    }
                }
                if library.checking && library.inventory == nil { ProgressView().controlSize(.small) }
                Button { Task { await library.refresh() } } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }.disabled(library.checking)
            }
            if !library.readError.isEmpty { Text(library.readError).textSelection(.enabled) }
            if !library.receipt.isEmpty {
                Text(library.receipt).font(.callout.weight(.medium)).textSelection(.enabled)
            }
            if let snapshot = library.inventory {
                Text(snapshot.runtime ? "llama.cpp 已就绪 · 推理完成后自动释放" : "尚未找到已准备的 llama.cpp 后端")
                    .font(.callout).foregroundStyle(.secondary)
                rows(snapshot.native)
                if snapshot.studioInstalled {
                    Divider()
                    Text("LM Studio").font(.headline).accessibilityAddTraits(.isHeader)
                    if let notice = snapshot.notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
                    if snapshot.notice == nil {
                        HStack {
                            TextField("Hugging Face 作者名/仓库名", text: $repository)
                                .textFieldStyle(.roundedBorder)
                                .accessibilityLabel("GGUF 模型仓库")
                            Button("下载 GGUF") { Task { await library.downloadRepository(repository) } }
                                .disabled(library.activeID != nil || repository.trimmingCharacters(in: .whitespaces).isEmpty)
                            if library.activeID == "studio-download" { ProgressView().controlSize(.small) }
                        }
                    }
                    rows(snapshot.studio)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            while !Task.isCancelled {
                await library.refresh()
                try? await Task.sleep(for: .seconds(library.activeID == nil ? 10 : 3))
            }
        }
    }

    private func rows(_ models: [DoraLocalWeight]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(models) { row in
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.title).font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                        Text(row.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        Text(ByteCountFormatter.string(fromByteCount: row.size, countStyle: .file) + " · " + row.status)
                            .font(.caption).foregroundStyle(.secondary)
                        if let progress = row.progress {
                            ProgressView(value: progress)
                                .accessibilityLabel("权重下载进度").accessibilityValue(progress.formatted(.percent))
                        }
                    }
                    Spacer(minLength: 5)
                    if library.activeID == row.id {
                        ProgressView().controlSize(.small)
                        if row.action == "download" { Button("暂停") { library.pauseDownload() } }
                    } else if let action = row.action {
                        let title = action == "download" ? (row.progress == nil ? "下载" : "继续下载") :
                            (action == "load" ? "加载" : "释放")
                        Button(title) { Task { await library.perform(row) } }
                            .disabled(library.activeID != nil)
                            .accessibilityLabel(title + " " + row.title)
                    }
                }.padding(.vertical, 8)
                if row.id != models.last?.id { Divider() }
            }
        }
    }
}
