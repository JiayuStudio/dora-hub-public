import AppKit
import SwiftUI

@MainActor final class TeamGatewayMonitor: ObservableObject {
    let root = AppPaths().root
    @Published private(set) var settings = TeamGatewaySettings()
    @Published private(set) var online = false
    @Published private(set) var supportsSelection = false
    @Published private(set) var supportsManagement = false
    @Published private(set) var models: [TeamGatewayModel] = []
    @Published private(set) var checking = false
    @Published private(set) var error: String?
    private var worker: Process?

    func saveAlias(_ alias: TeamGatewayAlias) -> Bool {
        do {
            var next = TeamGatewaySettings.read(root)
            try next.setAlias(alias, models: models)
            try next.save(root)
            settings = next
            error = nil
            return true
        } catch {
            self.error = (error as? AppFailure)?.message ?? "路由未能保存。"
            return false
        }
    }

    func removeAlias(_ id: String) {
        do {
            var next = TeamGatewaySettings.read(root)
            next.aliases = (next.aliases ?? []).filter { $0.id != id }
            try next.save(root)
            settings = next
            error = nil
        } catch { self.error = "路由未能移除。" }
    }

    func publish(_ models: Set<String>?) {
        do {
            var next = TeamGatewaySettings.read(root)
            next.modelIDs = models
            try next.save(root)
            settings = next
            error = nil
        } catch { self.error = "模型发布清单无法保存。" }
    }

    func update(enabled: Bool) {
        do {
            var next = TeamGatewaySettings.read(root)
            next.enabled = enabled
            try next.save(root)
            if next.enabled { try TeamGatewaySettings.prepareKey(root) }
            settings = next
            refresh()
        } catch { self.error = "本机网关设置无法保存。" }
    }

    private var refreshRequested = false

    func refresh() {
        settings = TeamGatewaySettings.read(root)
        guard !checking else { refreshRequested = true; return }
        let root = root
        error = nil
        checking = true
        Task {
            defer {
                checking = false
                if refreshRequested { refreshRequested = false; refresh() }
            }
            models = await Task.detached(priority: .utility) { TeamGatewaySettings.models(root) }.value
            guard settings.enabled else { online = false; supportsSelection = false; supportsManagement = false; return }
            do {
                let key = try await Task.detached(priority: .utility) {
                    try TeamGatewaySettings.prepareKey(root)
                    return try TeamGatewaySettings.credential(root)
                }.value
                if await health(key) { online = true; return }
                online = false
                if worker?.isRunning != true {
                    guard let binary = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("APIBridge"),
                          FileManager.default.isExecutableFile(atPath: binary.path) else {
                        throw AppFailure(message: "已安装应用内找不到 API 组件。")
                    }
                    let launch = Process()
                    launch.executableURL = binary
                    launch.arguments = ["--gateway", root.path]
                    launch.standardInput = FileHandle.nullDevice
                    launch.standardOutput = FileHandle.nullDevice
                    launch.standardError = FileHandle.nullDevice
                    try launch.run()
                    worker = launch
                }
                for _ in 0..<10 {
                    if await health(key) { online = true; return }
                    if worker?.isRunning != true { break }
                    try await Task.sleep(for: .milliseconds(120))
                }
                throw AppFailure(message: "网关未响应。请检查端口 \(TeamGatewaySettings.port) 是否被占用。")
            } catch {
                online = false
                self.error = (error as? AppFailure)?.message ?? "本机网关无法启动。"
            }
        }
    }

    private func health(_ key: String) async -> Bool {
        let url = URL(string: TeamGatewaySettings.baseURL + "/health")!
        let result = try? await ServiceHTTP.request(url, token: key, maximumBytes: 8 * 1024)
        let matches = result?.code == 200 && result?.object["service"] as? String == "dora-public-api-gateway"
        supportsSelection = matches && result?.object["model_selection"] as? Bool == true
        supportsManagement = matches && result?.object["model_management"] as? Bool == true
        return matches
    }

    func copyKey() {
        guard let key = try? TeamGatewaySettings.credential(root) else { return }
        copy(key)
    }

    func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}

struct TeamGatewayView: View {
    @ObservedObject var monitor: TeamGatewayMonitor
    var standalone = true
    var channels: RouteMonitor? = nil
    var canEditChannels = true
    @State private var editingProvider: TeamAPIProvider?
    @State private var modelEdit: ModelEdit?
    @State private var pendingRemoval: TeamGatewayModel?
    @State private var editIssue: String?

    private struct ModelEdit: Identifiable {
        let provider: TeamAPIProvider
        let model: TeamGatewayModel?
        let id = UUID()
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.teamSkin) private var skin
    @State private var copied: String?
    @State private var query = ""
    @State private var route = ""
    @State private var name = ""
    @State private var targets = ["", "", ""]
    @State private var savedRoute = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if standalone { Label("API 本地网关", systemImage: "network").font(.title2.bold()) }
                Spacer()
                Label(monitor.online ? "运行中" : monitor.checking ? "启动中" : (monitor.settings.enabled ? "未连接" : "已关闭"),
                      systemImage: monitor.online ? "checkmark.circle.fill" : "circle")
                    .font(.caption).foregroundStyle(monitor.online ? skin.green : Color.secondary)
            }
            Toggle("允许本机 Agent 接入", isOn: Binding(get: { monitor.settings.enabled },
                set: { monitor.update(enabled: $0) })).disabled(monitor.checking)
            VStack(alignment: .leading, spacing: 9) {
                Text(TeamGatewaySettings.baseURL)
                    .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .accessibilityLabel("Base URL " + TeamGatewaySettings.baseURL)
                HStack {
                    Button("复制 Base URL") { monitor.copy(TeamGatewaySettings.baseURL); copied = "已复制地址" }
                    Button("复制本机密钥") { monitor.copyKey(); copied = "已复制本机密钥" }.disabled(!monitor.online)
                    if let copied { Text(copied).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                }.buttonStyle(TeamButton())
            }.padding(11).frame(maxWidth: .infinity, alignment: .leading).modifier(TeamCard(color: skin.blue))
            if let channels {
                channelManagement(channels)
                TeamGatewayMiniMaxQuota(monitor: channels)
            }
            aliasEditor
            publication
            Divider()
            if let editIssue { Text(editIssue).font(.caption).foregroundStyle(.orange) }
            if let error = monitor.error { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button("检查连接", action: monitor.refresh).disabled(monitor.checking || !monitor.settings.enabled)
                Spacer()
                if standalone { Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction) }
            }.buttonStyle(TeamButton())
        }.padding(standalone ? 24 : 0).frame(maxWidth: standalone ? 482 : .infinity, alignment: .leading).background(TeamPaper())
        .onAppear(perform: monitor.refresh)
        .sheet(item: $editingProvider) { provider in
            if let channels {
                TeamAPIEndpointEditor(provider: provider, root: channels.root) {
                    refreshAfterEdit(channels)
                }
            }
        }
        .sheet(item: $modelEdit) { edit in
            if let channels {
                TeamGatewayModelEditor(provider: edit.provider, model: edit.model, root: channels.root) {
                    refreshAfterEdit(channels)
                }
            }
        }
        .alert("移除模型？", isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
               presenting: pendingRemoval) { model in
            Button("移除", role: .destructive) {
                guard let channels else { return }
                do {
                    try TeamAPIModelEdits.update(channels.root, provider: model.provider, id: model.entry.id, remove: true)
                    refreshAfterEdit(channels)
                } catch { editIssue = (error as? AppFailure)?.message ?? "模型未能移除。" }
            }
            Button("取消", role: .cancel) {}
        } message: { model in
            let routes = (monitor.settings.aliases ?? []).filter { $0.models.contains(model.id) }.map(\.id)
            Text("“\(model.displayName)”将从网关和 Codex 的目录移除。以后可用同一 ID 加回。" +
                 (routes.isEmpty ? "" : " 以下路由将跳过这个模型，直到模型加回并发布：\(routes.joined(separator: "、"))。"))
        }
    }

    private func refreshAfterEdit(_ channels: RouteMonitor) {
        editIssue = nil
        channels.reloadAPIQuotaChannels()
        channels.refreshModelCatalog(localOnly: true)
        monitor.refresh()
    }

    private func channelManagement(_ channels: RouteMonitor) -> some View {
        let providers = TeamAPIProvider.providers(channels.root)
        let configured = providers.filter { $0.configured(channels.root) }
        let editableProviders = configured.filter { !$0.arkVideo(channels.root) &&
            ($0 != .juapi || TeamJuAPISettings.read(channels.root).enabled) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("API 渠道与模型", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Menu("管理渠道") {
                    ForEach(providers) { provider in
                        Button(provider.stepPlan(channels.root) ? "Step Plan" : provider.displayName(channels.root)) {
                            editingProvider = provider
                        }
                    }
                }.disabled(!canEditChannels)
                    .accessibilityIdentifier("gateway-channel-manage")
                Button { editingProvider = .custom() } label: { Label("新增 API", systemImage: "plus") }
                    .disabled(!canEditChannels).accessibilityIdentifier("gateway-api-add")
            }
            HStack {
                Text("已配置 \(configured.count) 个渠道").font(.caption).foregroundStyle(.secondary)
                Spacer()
                CodePlanLoginMenu()
                Menu {
                    ForEach(editableProviders) { provider in
                        Button(provider.stepPlan(channels.root) ? "Step Plan" : provider.displayName(channels.root)) {
                            modelEdit = ModelEdit(provider: provider, model: nil)
                        }
                    }
                } label: { Label("新增模型", systemImage: "plus.circle") }
                    .disabled(!canEditChannels || monitor.checking || editableProviders.isEmpty)
                    .accessibilityIdentifier("gateway-model-add")
            }
            if monitor.online && !monitor.supportsManagement {
                Text("当前网关仍运行旧版，需重新启用网关后，模型改动才会反映到调用目录。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(11).frame(maxWidth: .infinity, alignment: .leading)
        .modifier(TeamCard(color: skin.blue))
    }

    private var aliasEditor: some View {
        let options = monitor.models.filter { model in
            monitor.settings.exposes(model.id) && model.interfaces.contains { [.chat, .responses, .messages].contains($0) }
        }
        let aliases = (monitor.settings.aliases ?? []).sorted { $0.name < $1.name }
        return VStack(alignment: .leading, spacing: 9) {
            Text("模型路由").font(.subheadline.bold()).accessibilityAddTraits(.isHeader)
            Picker("编辑路由", selection: $route) {
                Text("新建路由").tag("")
                ForEach(aliases) { Text($0.id).tag($0.id) }
            }.onChange(of: route) { _, value in
                let selected = aliases.first { $0.id == value }
                name = selected?.name ?? ""
                targets = Array(((selected?.models ?? []) + ["", "", ""]).prefix(3))
                savedRoute = false
            }
            TextField("别名，例如 coding", text: $name).textFieldStyle(.roundedBorder)
                .accessibilityLabel("路由别名").disabled(!route.isEmpty)
            if !name.isEmpty { Text("route/" + name).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
            ForEach(0..<3) { index in
                Picker(["主模型", "备用模型 1", "备用模型 2"][index], selection: $targets[index]) {
                    Text(index == 0 ? "选择已发布模型" : "无").tag("")
                    if !targets[index].isEmpty && !options.contains(where: { $0.id == targets[index] }) {
                        Text("模型暂不可用").tag(targets[index])
                    }
                    ForEach(options.filter { model in
                        model.id == targets[index] || !targets.contains(model.id)
                    }) { Text($0.displayName.hasPrefix($0.channel + "·") ? $0.displayName : $0.channel + " / " + $0.displayName).tag($0.id) }
                }
            }.onChange(of: targets) { _, _ in savedRoute = false }
            HStack {
                Button("保存路由") {
                    let alias = TeamGatewayAlias(name: name, models: targets.filter { !$0.isEmpty })
                    if monitor.saveAlias(alias) { route = alias.id; savedRoute = true }
                }.disabled(name.isEmpty || targets[0].isEmpty)
                if !route.isEmpty {
                    Button("复制模型 ID") { monitor.copy(route); copied = "已复制模型 ID" }
                    Button("移除路由") {
                        monitor.removeAlias(route)
                        if monitor.error == nil { route = "" }
                    }
                }
                if savedRoute { Text("已应用").font(.caption).foregroundStyle(.secondary) }
            }.buttonStyle(TeamButton())
            Text("Agent 使用固定模型 ID。保存后，新请求立即使用现有顺序。备用模型按顺序接管可重试错误。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.padding(11).frame(maxWidth: .infinity, alignment: .leading).modifier(TeamCard(color: skin.blue))
    }

    private var publication: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = monitor.models.filter { term.isEmpty || $0.id.localizedCaseInsensitiveContains(term) ||
            $0.channel.localizedCaseInsensitiveContains(term) || $0.displayName.localizedCaseInsensitiveContains(term) }
        let groups = Dictionary(grouping: visible, by: \.channel)
        let count = monitor.models.filter { monitor.settings.exposes($0.id) }.count
        let editable = !monitor.checking && (!monitor.settings.enabled || monitor.supportsSelection)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("发布模型", systemImage: "checklist").font(.subheadline.bold())
                Spacer()
                Text("\(count) / \(monitor.models.count)").monospacedDigit().foregroundStyle(.secondary)
            }
            HStack {
                TextField("搜索模型或渠道", text: $query).textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("gateway-model-search")
                Button("全部发布") { monitor.publish(nil) }
                    .disabled(!editable || monitor.settings.modelIDs == nil)
                Button("全部取消") { monitor.publish([]) }
                    .disabled(!editable || monitor.settings.modelIDs?.isEmpty == true)
            }
            if visible.isEmpty {
                Text(monitor.models.isEmpty ? "用「新增 API」填写接口地址、密钥和模型后即可发布。" : "没有匹配的模型。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 7) {
                        ForEach(groups.keys.sorted(), id: \.self) { channel in
                            Text(channel).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(groups[channel] ?? []) { model in
                                HStack(spacing: 5) {
                                    Toggle(isOn: Binding(get: { monitor.settings.exposes(model.id) }, set: { enabled in
                                        var ids = monitor.settings.modelIDs ?? Set(monitor.models.map(\.id))
                                        if enabled { ids.insert(model.id) } else { ids.remove(model.id) }
                                        monitor.publish(ids)
                                    })) {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(model.displayName).font(.callout).lineLimit(1)
                                            if model.displayName != model.entry.id {
                                                Text(model.entry.id).font(.system(.caption2, design: .monospaced))
                                                    .foregroundStyle(.secondary).lineLimit(1)
                                            }
                                        }
                                    }.help([model.id, model.reasoningLevels.isEmpty ? nil : "推理档位 " + model.reasoningLevels.joined(separator: " / ")]
                                        .compactMap { $0 }.joined(separator: "\n")).disabled(!editable)
                                        .accessibilityIdentifier("gateway-model-" + model.id)
                                    Spacer(minLength: 4)
                                    if channels != nil, canEditChannels {
                                        Menu {
                                            Button("修改显示名…") { modelEdit = ModelEdit(provider: model.provider, model: model) }
                                            Button("移除模型…", role: .destructive) { pendingRemoval = model }
                                        } label: { Image(systemName: "ellipsis.circle") }
                                            .menuStyle(.borderlessButton).fixedSize()
                                            .accessibilityLabel("管理 \(model.displayName)")
                                    }
                                    Button { monitor.copy(model.id); copied = "已复制模型 ID" } label: {
                                        Image(systemName: "doc.on.doc").font(.caption)
                                    }.buttonStyle(.borderless).help("复制模型 ID")
                                        .accessibilityLabel("复制 \(model.entry.id) 的模型 ID")
                                }
                            }
                        }
                    }.padding(9)
                }.frame(height: min(162, CGFloat(visible.count * 33 + groups.count * 20 + 14)))
                    .background(TeamTitleSurface())
            }
            Text(monitor.online && !monitor.supportsSelection ? "当前运行的是旧版网关。启用新版网关后即可勾选。" :
                "勾选即时保存。本机 Agent 凭网关密钥可在 /v1/models 发现并调用已发布的模型。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}


private struct TeamGatewayModelEditor: View {
    let provider: TeamAPIProvider
    let model: TeamGatewayModel?
    let root: URL
    let saved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var modelID = ""
    @State private var name = ""
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model == nil ? "新增模型" : "修改模型显示名").font(.headline)
            Text(provider.stepPlan(root) ? "Step Plan" : provider.displayName(root)).foregroundStyle(.secondary)
            if let model {
                LabeledContent("调用 ID") {
                    Text(model.id).font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            } else {
                TextField("服务商模型 ID", text: $modelID)
                    .accessibilityIdentifier("gateway-new-model-id")
            }
            TextField("显示名（可选）", text: $name)
                .accessibilityIdentifier("gateway-model-display-name")
            Text(model == nil ? "新增后，可在发布清单里控制是否向 Agent 开放。" : "留空可恢复默认显示名。")
                .font(.caption).foregroundStyle(.secondary)
            if let issue { Text(issue).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                Button("保存", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model == nil && modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).frame(width: 448).background(TeamPaper()).textFieldStyle(.roundedBorder)
        .onAppear { name = model?.entry.displayNameOverride ?? "" }
    }

    private func save() {
        let id = model?.entry.id ?? modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if model == nil, provider.directory(root).contains(where: { $0.id == id }) {
                throw AppFailure(message: "此模型已经在目录中，可在该行直接修改显示名。")
            }
            try TeamAPIModelEdits.update(root, provider: provider, id: id, name: name, add: model == nil)
            saved()
            dismiss()
        } catch { issue = (error as? AppFailure)?.message ?? "模型设置无法保存。" }
    }
}

private struct TeamGatewayMiniMaxQuota: View {
    @ObservedObject var monitor: RouteMonitor
    @Environment(\.teamSkin) private var skin

    var body: some View {
        ForEach(monitor.apiQuotaChannels.filter { $0.reader == .minimax && $0.enabled }) { channel in
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(channel.name).font(.headline)
                    Spacer()
                    Text(monitor.apiQuotaHeadline(channel)).monospacedDigit()
                }
                Text(TeamAPIQuotaReader.miniMaxQuotaSource)
                    .font(.caption).foregroundStyle(.secondary)
                if let date = monitor.apiQuotaSnapshots[channel.id]?.lines.first?.until {
                    Text(quotaTiming(date, expiry: false))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let error = monitor.apiQuotaError(channel) {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(11).modifier(TeamCard(color: skin.blue))
        }
    }
}
