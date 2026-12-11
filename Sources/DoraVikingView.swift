import AppKit
import Foundation
import LocalAuthentication
import SwiftUI

@MainActor
struct DoraVikingView: View {
    @StateObject private var model = DoraVikingModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("OpenViking").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    if let checked = model.checked {
                        Text("上次检查 \(checked.formatted(date: .omitted, time: .standard))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    Task { await model.refresh() }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(model.refreshing || model.activeService != nil)
            }
            ForEach(DoraVikingService.allCases) { service in
                serviceCard(service, model.status[service])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task {
            while !Task.isCancelled {
                await model.refresh()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private func serviceCard(_ service: DoraVikingService, _ status: DoraVikingStatus?) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            LabeledContent {
                Label(status?.headline ?? (service.endpoint == nil ? "尚未连接" : "等待检查"), systemImage: status?.symbol ?? "ellipsis.circle")
                    .font(.subheadline.weight(.medium))
            } label: {
                Text(service.title).font(.headline)
            }
            HStack {
                Button(service.endpoint == nil ? "选择连接配置…" : "更换连接配置…") { model.choose(service, item: .connection) }
                if service.endpoint != nil {
                    Button("选择调用日志…") { model.choose(service, item: .log) }
                    Button("选择启动项…") { model.choose(service, item: .agent) }
                    Button("断开连接") { model.disconnect(service) }
                }
            }.disabled(model.activeService != nil || model.refreshing)
            Text(service.endpoint?.absoluteString ?? "请选择此实例的 OpenViking 客户端 JSON 配置，包含 url 和 api_key。")
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 6) {
                infoRow("本机服务", status?.job.text)
                infoRow("版本", status?.health.version)
                infoRow("接口健康", status?.health.text)
                infoRow("文件存储", status?.ready.filesystem)
                infoRow("向量索引", status?.ready.vectorIndex)
            }
            .font(.subheadline)
            Divider()
            HStack {
                if status?.canManage == true, let loaded = status?.job.loaded {
                    if loaded {
                        if status?.job.running != true {
                            actionButton(.start, service)
                        }
                        actionButton(.stop, service)
                        actionButton(.restart, service)
                    } else {
                        actionButton(.start, service)
                    }
                } else if service.endpoint != nil {
                    Text("选择此实例的 LaunchAgent 配置后可管理进程。").font(.caption).foregroundStyle(.secondary)
                }
                if model.activeService == service {
                    ProgressView().controlSize(.small).accessibilityLabel("正在管理本机服务")
                }
            }
            if let message = model.messages[service] {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(17)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private func actionButton(_ action: DoraVikingAction, _ service: DoraVikingService) -> some View {
        Button(action.title) { Task { await model.perform(action, service: service) } }
            .disabled(model.activeService != nil || model.refreshing)
            .help(action == .start ? "通过 macOS 认证后启动此服务" : "通过 macOS 认证后\(action.title)此服务，连接会暂时中断")
    }

    private func infoRow(_ title: String, _ value: String?) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value ?? "—").textSelection(.enabled)
        }
    }
}

private enum DoraVikingService: String, CaseIterable, Identifiable, Sendable {
    case pilot
    case agentMirror = "agent-mirror"

    var id: String { rawValue }
    var title: String { self == .pilot ? "本机记忆" : "Agent 镜像" }
    struct Settings: Codable {
        var url: String
        var api_key: String
        var log: String?
        var agent: String?

        var endpoint: URL? {
            guard let parts = URLComponents(string: url), parts.scheme == "http", parts.host == "127.0.0.1",
                  let port = parts.port, (1...65535).contains(port), parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.path) else { return nil }
            return URL(string: "http://127.0.0.1:\(port)")
        }
    }
    var file: URL {
        AppPaths().root.appendingPathComponent("openviking-connections")
            .appendingPathComponent(self == .pilot ? "main.json" : "mirror.json")
    }
    var settings: Settings? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
    }
    var endpoint: URL? { settings?.endpoint }
    var plist: URL? { settings?.agent.map { URL(fileURLWithPath: $0) } }
    static func agentLabel(_ file: URL) -> String? {
        let fs = FileManager.default
        guard file.pathExtension == "plist",
              let attr = try? fs.attributesOfItem(atPath: file.path),
              attr[.type] as? FileAttributeType == .typeRegular,
              (attr[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let mode = attr[.posixPermissions] as? NSNumber, mode.intValue & 0o022 == 0,
              let data = try? Data(contentsOf: file),
              let fields = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let id = fields["Label"] as? String, id.range(of: #"^[a-zA-Z0-9][A-Za-z0-9_.-]{0,180}$"#, options: .regularExpression) != nil,
              let executable = (fields["Program"] as? String) ?? (fields["ProgramArguments"] as? [String])?.first,
              executable.hasPrefix("/"), fs.isExecutableFile(atPath: executable) else { return nil }
        return id
    }
    var label: String? { plist.flatMap(Self.agentLabel) }
    var domain: String { "gui/\(getuid())" }
    var target: String? { label.map { domain + "/" + $0 } }
    var canManage: Bool { endpoint != nil && target != nil }

}

private enum DoraVikingAction {
    case start, stop, restart

    var title: String {
        switch self {
        case .start: "启动"
        case .stop: "停止"
        case .restart: "重启"
        }
    }
}

private enum DoraVikingJob {
    case running(Int32)
    case idle
    case unloaded
    case unavailable

    var loaded: Bool? {
        switch self {
        case .running, .idle: true
        case .unloaded: false
        case .unavailable: nil
        }
    }

    var running: Bool {
        if case .running = self { return true }
        return false
    }

    var text: String {
        switch self {
        case .running(let pid): "运行中 · PID \(pid)"
        case .idle: "已加载，等待运行"
        case .unloaded: "未加载"
        case .unavailable: "无法读取"
        }
    }
}

private struct DoraVikingHealth: Decodable {
    let healthy: Bool?
    let versionField: String?

    enum CodingKeys: String, CodingKey {
        case healthy
        case versionField = "version"
    }

    var version: String? {
        guard let value = versionField, !value.isEmpty, value.utf8.count <= 48,
              value.utf8.allSatisfy({ 48...57 ~= $0 || 65...90 ~= $0 || 97...122 ~= $0 || [43, 45, 46].contains($0) })
        else { return nil }
        return value
    }
}

private struct DoraVikingReady: Decodable {
    struct Checks: Decodable {
        struct Storage: Decodable { let status: String? }
        let agfs: Storage?
        let vectordb: String?
    }

    let status: String?
    let checks: Checks?

    var filesystem: String? { component(checks?.agfs?.status) }
    var vectorIndex: String? { component(checks?.vectordb) }

    private func component(_ value: String?) -> String? {
        switch value {
        case nil: nil
        case "ok": "就绪"
        case "not_configured": "未配置"
        default: "未就绪"
        }
    }
}

private struct DoraVikingStatus {
    let job: DoraVikingJob
    let canManage: Bool
    let healthCode: Int?
    let healthPayload: DoraVikingHealth?
    let readiness: DoraVikingReady?

    var healthy: Bool { healthCode == 200 && healthPayload?.healthy == true }
    var health: (text: String, version: String?) {
        let version = healthPayload?.version
        guard let healthCode else { return ("无响应", version) }
        return (healthy ? "正常" : "健康检查异常 · HTTP \(healthCode)", version)
    }

    var ready: (filesystem: String, vectorIndex: String) {
        (readiness?.filesystem ?? "未报告", readiness?.vectorIndex ?? "未报告")
    }

    var headline: String {
        if healthy { return readiness?.status == "ready" ? "已就绪" : "就绪检查未通过" }
        if job.running || healthCode != nil { return "服务异常" }
        return job.loaded == nil ? "状态未知" : "未运行"
    }

    var symbol: String {
        switch headline {
        case "已就绪": "checkmark.circle"
        case "未运行": "stop.circle"
        default: "exclamationmark.circle"
        }
    }
}

private final class DoraVikingNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum DoraVikingLocal {
    struct Command {
        let code: Int32
        let output: String
    }

    static func launchctl(_ arguments: [String]) -> Command {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return Command(code: -1, output: "") }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return Command(code: process.terminationStatus, output: output)
    }

    static func job(_ service: DoraVikingService) -> DoraVikingJob {
        guard let target = service.target else { return .unavailable }
        let result = launchctl(["print", target])
        guard result.code == 0 else { return result.code == 113 ? .unloaded : .unavailable }
        for line in result.output.split(separator: "\n") where line.hasPrefix("\tpid = ") {
            if let pid = Int32(line.dropFirst("\tpid = ".count)) { return .running(pid) }
        }
        return .idle
    }

    static func request<T: Decodable>(_ session: URLSession, service: DoraVikingService,
                                      path: String, as type: T.Type) async -> (Int?, T?) {
        guard let url = service.endpoint?.appendingPathComponent(path) else { return (nil, nil) }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return (nil, nil) }
        return (http.statusCode, data.count <= 16_384 ? try? JSONDecoder().decode(type, from: data) : nil)
    }

    static func snapshot(_ service: DoraVikingService, session: URLSession) async -> DoraVikingStatus {
        async let health = request(session, service: service, path: "health", as: DoraVikingHealth.self)
        async let readiness = request(session, service: service, path: "ready", as: DoraVikingReady.self)
        let (healthCode, healthPayload) = await health
        let (_, readyPayload) = await readiness
        return DoraVikingStatus(job: job(service), canManage: service.canManage, healthCode: healthCode,
                                healthPayload: healthPayload, readiness: readyPayload)
    }

    static func perform(_ action: DoraVikingAction, service: DoraVikingService) -> String? {
        guard service.canManage, let target = service.target, let plist = service.plist else { return "服务配置无法验证。" }
        let current = job(service)
        guard let loaded = current.loaded else { return "无法读取 macOS 服务状态。" }
        if action == .stop || action == .restart, loaded {
            let stop = launchctl(["bootout", target])
            guard stop.code == 0 else { return "停止失败 · launchctl \(stop.code)" }
        }
        guard action != .stop else { return nil }
        let start = action == .start && loaded
            ? launchctl(["kickstart", target])
            : launchctl(["bootstrap", service.domain, plist.path])
        return start.code == 0 ? nil : "启动失败 · launchctl \(start.code)"
    }
}

@MainActor
private final class DoraVikingModel: ObservableObject {
    @Published private(set) var status: [DoraVikingService: DoraVikingStatus] = [:]
    @Published private(set) var messages: [DoraVikingService: String] = [:]
    @Published private(set) var checked: Date?
    @Published private(set) var activeService: DoraVikingService?
    @Published private(set) var refreshing = false

    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForResource = 3
        session = URLSession(configuration: configuration, delegate: DoraVikingNoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    enum Item { case connection, log, agent }

    func choose(_ service: DoraVikingService, item: Item) {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        switch item {
        case .connection: picker.message = "选择包含本机回环 URL 和 API Key 的 OpenViking 客户端配置。"
        case .log: picker.message = "选择此 OpenViking 实例的 HTTP 调用日志，供浮窗统计。"
        case .agent: picker.message = "选择此实例的 LaunchAgent plist，随后可启动、停止或重启该进程。"
        }
        guard picker.runModal() == .OK, let selected = picker.url else { return }
        do {
            var settings: DoraVikingService.Settings
            if item == .connection {
                struct Client: Decodable { let url: String; let api_key: String }
                let attr = try FileManager.default.attributesOfItem(atPath: selected.path)
                guard attr[.type] as? FileAttributeType == .typeRegular,
                      let size = attr[.size] as? NSNumber, size.intValue <= 16_384 else {
                    throw AppFailure(message: "配置应为 16 KB 以内的普通 JSON 文件。")
                }
                let client = try JSONDecoder().decode(Client.self, from: Data(contentsOf: selected))
                settings = .init(url: client.url, api_key: client.api_key)
                guard let endpoint = settings.endpoint, (1...1024).contains(settings.api_key.utf8.count),
                      settings.api_key.utf8.allSatisfy({ (33...126).contains($0) }) else {
                    throw AppFailure(message: "需要 http://127.0.0.1 加端口和有效的 API Key。")
                }
                settings.url = endpoint.absoluteString
                if service == .pilot {
                    try SignalMemoryRuntime.setMarker(false, name: "enabled", root: AppPaths().root)
                    try SignalMemoryRuntime.setMarker(false, name: "external-recall", root: AppPaths().root)
                }
            } else {
                guard let saved = service.settings else { throw AppFailure(message: "请先选择连接配置。") }
                settings = saved
                if item == .agent {
                    guard DoraVikingService.agentLabel(selected) != nil else { throw AppFailure(message: "请选用当前用户拥有且可验证的 LaunchAgent。") }
                    settings.agent = selected.path
                } else {
                    guard (try selected.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else { throw AppFailure(message: "请选用普通日志文件。") }
                    settings.log = selected.path
                }
            }
            try FileManager.default.createDirectory(at: service.file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try privateWrite(JSONEncoder().encode(settings), to: service.file)
            messages[service] = "已保存"
            Task { await refresh() }
        } catch { messages[service] = (error as? AppFailure)?.message ?? "无法读取或保存所选文件。" }
    }

    func disconnect(_ service: DoraVikingService) {
        do {
            if service == .pilot {
                    try SignalMemoryRuntime.setMarker(false, name: "enabled", root: AppPaths().root)
                    try SignalMemoryRuntime.setMarker(false, name: "external-recall", root: AppPaths().root)
                }
            try FileManager.default.removeItem(at: service.file)
            status[service] = nil
            messages[service] = "已断开"
        } catch { messages[service] = "无法移除连接配置。" }
    }

    func refresh() async {
        guard activeService == nil, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        for service in DoraVikingService.allCases {
            if service.endpoint != nil {
                status[service] = await DoraVikingLocal.snapshot(service, session: session)
            } else { status[service] = nil }
        }
        checked = .now
    }

    func perform(_ action: DoraVikingAction, service: DoraVikingService) async {
        guard activeService == nil, !refreshing else { return }
        activeService = service
        defer { activeService = nil }
        messages[service] = nil

        let owner = LAContext()
        guard owner.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil),
              (try? await owner.evaluatePolicy(.deviceOwnerAuthentication,
                localizedReason: "\(action.title) OpenViking \(service.title)服务")) == true
        else {
            messages[service] = "设备所有者认证未完成。"
            return
        }

        let failure = await Task.detached { DoraVikingLocal.perform(action, service: service) }.value
        if let failure { messages[service] = failure }
        for _ in 0..<(failure == nil ? 8 : 1) {
            let current = await DoraVikingLocal.snapshot(service, session: session)
            status[service] = current
            checked = .now
            guard failure == nil else { return }
            let finished = action == .stop
                ? current.job.loaded == false && current.healthCode == nil
                : current.job.running && current.healthy
            if finished {
                messages[service] = "已\(action.title) \(service.title)服务。"
                return
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
        messages[service] = "macOS 已接受\(action.title)请求，服务状态仍待确认。"
    }
}
