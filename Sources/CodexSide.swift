import AppKit
import SwiftUI
import Darwin

struct CodexSide {
    let workspace: URL
    let storage: URL
    var profileHome: URL { storage.appendingPathComponent("home", isDirectory: true) }
    var codex: URL { profileHome.appendingPathComponent(".codex", isDirectory: true) }
    var desktop: URL { storage.appendingPathComponent("Desktop", isDirectory: true) }

    static let local = CodexSide(
        workspace: PublicEdition.library.appendingPathComponent("Workspace - Side", isDirectory: true),
        storage: PublicEdition.library.appendingPathComponent("Side", isDirectory: true)
    )

    private func directory(_ url: URL) throws {
        guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path else {
            throw AppFailure(message: "Side 目录指向其他位置：" + url.path)
        }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func seed(_ url: URL, _ contents: String) throws {
        if let kind = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType {
            guard kind == .typeRegular else { throw AppFailure(message: "Side 配置必须是独立的普通文件：" + url.path) }
            return
        }
        try Data(contents.utf8).write(to: url, options: .withoutOverwriting)
    }

    func prepare() throws {
        for folder in [workspace, storage, profileHome, codex, desktop] { try directory(folder) }
        try seed(workspace.appendingPathComponent("AGENTS.md"), "")
        try seed(codex.appendingPathComponent("config.toml"), PublicEdition.clientDefaults + "sandbox_mode = \"workspace-write\"\n")
    }

    static func isMain(_ app: NSRunningApplication) -> Bool {
        guard app.bundleIdentifier == "com.openai.codex", !app.isTerminated, let args = desktopArguments(of: app) else { return false }
        return args.contains("--user-data-dir=" + PublicEdition.desktop.path)
    }

    func running() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.openai.codex").first {
            !$0.isTerminated && desktopArguments(of: $0)?.contains("--user-data-dir=" + desktop.path) == true
        }
    }

    private func configureBridge() async throws -> String {
        let library = AppPaths().root
        let profile = AppPaths(root: storage.appendingPathComponent("Bridge", isDirectory: true))
        try directory(profile.root)
        try directory(profile.engine)
        try seed(profile.bridgeToken, "side-" + UUID().uuidString + UUID().uuidString)
        let key = try String(contentsOf: profile.bridgeToken, encoding: .utf8)
        let publication = TeamGatewaySettings.read(library)
        let models = TeamGatewaySettings.models(library).filter { $0.codexSelectable && publication.exposes($0.id) && $0.provider.configured(library) }
        guard !models.isEmpty else { throw AppFailure(message: "请在 API 本地网关发布至少一个可对话的模型。") }
        let rows = models.map { item -> [String: Any] in
            let endpoint = (try? item.provider.activeEndpoint(library))?.base ?? item.provider.origin
            let connection = Connection(baseURL: endpoint, model: item.entry.id)
            var row = apiModelDefinition(connection, exact: nil, template: nil)
            row["slug"] = item.id
            row["display_name"] = item.channel + " · " + item.displayName
            row["input_modalities"] = item.provider.supportsImages(item.entry) ? ["text", "image"] : ["text"]
            let knownLevels = item.reasoningLevels.filter { ["none","minimal","low","medium","high","xhigh","max"].contains($0) }
            let levels = knownLevels.isEmpty ? ["none"] : knownLevels
            row["default_reasoning_level"] = item.reasoningDefault.flatMap { levels.contains($0) ? $0 : nil } ?? levels[0]
            row["supported_reasoning_levels"] = levels.map { ["effort": $0, "description": $0] }
            if let size = item.entry.context { row["context_window"] = size; row["max_context_window"] = size }
            row["tool_mode"] = NSNull()
            row["supports_experimental_context"] = false
            row["supports_reasoning_effort_updates"] = false
            row["supports_reasoning_summary_parameter"] = false
            return row
        }
        try privateWrite(JSONSerialization.data(withJSONObject: ["models": rows]), to: profile.catalog)
        let portFile = profile.root.appendingPathComponent("port")
        let previous = (try? String(contentsOf: portFile, encoding: .utf8)).flatMap(UInt16.init)
        let port: UInt16
        if let previous, await bridgeHealthy(port: previous, key: key) { port = previous }
        else {
            guard let binary = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("APIBridge") else {
                throw AppFailure(message: "找不到 Side 桥程序。")
            }
            port = try await Task.detached {
                let process = Process(), pipe = Pipe()
                process.executableURL = binary
                process.arguments = ["--codex-side", storage.path]
                var env = ProcessInfo.processInfo.environment
                env["CODEX_API_BIND_PORT"] = previous.map(String.init)
                env["CODEX_HOME"] = codex.path
                process.environment = env
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                try process.run()
                var descriptor = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&descriptor, 1, 10_000) > 0,
                      let ready = try? JSONDecoder().decode([String: UInt16].self, from: pipe.fileHandleForReading.availableData),
                      let opened = ready["port"] else {
                    if process.isRunning { process.terminate() }
                    throw AppFailure(message: "Side 专用桥未能打开本机端口。")
                }
                return opened
            }.value
            try privateWrite(Data(String(port).utf8), to: portFile)
        }
        let base = "http://127.0.0.1:\(port)/v1"
        let config = codex.appendingPathComponent("config.toml")
        let current = try String(contentsOf: config, encoding: .utf8)
        let parsed = configParts(current)
        let priorModel = parsed.root.first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("model =") }
            .flatMap { $0.split(separator: "=", maxSplits: 1).last }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) }
        let selected = priorModel.flatMap { id in models.contains { $0.id == id } ? id : nil } ?? models[0].id
        // 只更新 Side 的模型连接项，保留项目、MCP、界面及用户选择的推理设置。
        let rest = parsed.rest.components(separatedBy: "\n")
            .filter { !$0.hasPrefix("model_providers.dora_side =") }.joined(separator: "\n")
        let options = parsed.root.filter { line in
            let key = line.components(separatedBy: "=")[0].trimmingCharacters(in: .whitespaces)
            return ["web_search", "model_reasoning_effort"].contains(key)
        }
        let header = [
            "model = " + tomlString(selected), "model_provider = \"dora_side\"",
            "openai_base_url = " + tomlString(base), "model_catalog_json = " + tomlString(profile.catalog.path),
            "model_providers.dora_side = { name = \"Dora Hub Side\", base_url = " + tomlString(base) +
                ", wire_api = \"responses\", env_key = \"DORA_SIDE_TOKEN\", requires_openai_auth = false }"
        ] + options
        let next = withCompression(header.joined(separator: "\n") + "\n" + rest.trimmingCharacters(in: .newlines) + "\n", value: "false")
        if next != current { try privateWrite(Data(next.utf8), to: config) }
        return key
    }

    private func bridgeHealthy(port: UInt16, key: String) async -> Bool {
        let url = URL(string: "http://127.0.0.1:\(port)/v1/health")!
        let result = try? await ServiceHTTP.request(url, token: key, maximumBytes: 4096)
        return result?.code == 200 && result?.object["service"] as? String == "dora-codex-side"
    }

    @MainActor private static var starting: [URL: Task<NSRunningApplication, Error>] = [:]

    @MainActor func open(activate: Bool = true) async throws -> NSRunningApplication {
        if let pending = Self.starting[storage] { return try await pending.value }
        let task = Task { @MainActor in try await start(activate: activate) }
        Self.starting[storage] = task
        defer { Self.starting.removeValue(forKey: storage) }
        return try await task.value
    }

    @MainActor private func start(activate: Bool) async throws -> NSRunningApplication {
        try prepare()
        let key = try await configureBridge()
        if let running = running() {
            if activate { running.activate(options: []) }
            return running
        }
        let appURL = try sourceApp()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = activate
        configuration.hides = !activate
        configuration.arguments = ["--user-data-dir=" + desktop.path, "--open-project", workspace.path]
        configuration.environment = [
            "HOME": profileHome.path,
            "CFFIXED_USER_HOME": profileHome.path,
            "ZDOTDIR": profileHome.path,
            "CODEX_HOME": codex.path,
            "CODEX_SQLITE_HOME": codex.path,
            "CODEX_ELECTRON_USER_DATA_PATH": desktop.path,
            "CODEX_APP_SERVER_FORCE_CLI": "1",
            "CODEX_APP_SERVER_USE_LOCAL_DAEMON": "0",
            "CODEX_CHROME_USER_DATA_DIR": storage.appendingPathComponent("Browser").path,
            "CODEX_APP_SERVER_WS_URL": "", "CODEX_CLI_PATH": "", "CODEX_APP_SERVER_OPENAI_BASE_URL": "",
            "DORA_SIDE_TOKEN": key, "OPENAI_API_KEY": "", "CODEX_API_KEY": "", "OPENVIKING_API_KEY": "",
            "CODEX_API_RUNTIME_PROFILE": "", "CODEX_API_RUNTIME_OPTIONS": "",
            "CODEX_DESKTOP_MCP_BINDINGS": "", "OPENAI_BASE_URL": "", "OPENVIKING_CONFIG_FILE": ""
        ]
        let app = try await NSWorkspace.shared.openApplication(at: appURL, configuration: configuration)
        guard desktopArguments(of: app)?.contains("--user-data-dir=" + desktop.path) == true else {
            throw AppFailure(message: "系统未返回使用 Side 数据目录的桌面实例。")
        }
        return app
    }
}

struct CodexSideView: View {
    @State private var opening = false
    @State private var status = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("在独立 Codex 窗口直接使用 Bridge 已发布的 API 模型。会话保存在 Side，免登录 ChatGPT。")
            LabeledContent("工作区", value: CodexSide.local.workspace.path)
            LabeledContent("配置与会话", value: CodexSide.local.storage.path)
            HStack {
                Button("用 Bridge 打开 Codex Side", systemImage: "macwindow.on.rectangle") {
                    opening = true
                    Task { @MainActor in
                        defer { opening = false }
                        do { _ = try await CodexSide.local.open(); status = "Side 独立窗口已打开。" }
                        catch { status = error.localizedDescription }
                    }
                }.disabled(opening)
                Button("显示工作区", systemImage: "folder") {
                    do {
                        try CodexSide.local.prepare()
                        NSWorkspace.shared.open(CodexSide.local.workspace)
                    } catch { status = error.localizedDescription }
                }
            }
            if !status.isEmpty { Text(status).font(.callout).textSelection(.enabled) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }
}
