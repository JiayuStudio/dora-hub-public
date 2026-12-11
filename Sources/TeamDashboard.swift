import SwiftUI
import AppKit

struct CodePlanLoginMenu: View {
    var body: some View {
        Menu {
            Section("编程套餐") {
                ForEach(CodePlanPortal.plans) { portal in
                    Link(portal.name + (portal.action == "查询套餐额度" ? " · 额度查询" : ""), destination: portal.destination)
                }
            }
            Section("其他平台账号") {
                ForEach(CodePlanPortal.platforms) { portal in
                    Link(portal.name, destination: portal.destination)
                }
            }
        } label: {
            Label("Code Plan 登录", systemImage: "key.fill")
        }
        .fixedSize()
        .accessibilityIdentifier("code-plan-login")
        .help("在默认浏览器打开服务商官网。Bridge 调用模型时使用渠道里保存的 API Key。")
    }
}

private struct SelectedPortalLink: View {
    let address: String?
    var body: some View {
        if let portal = CodePlanPortal.forEndpoint(address) {
            Link(destination: portal.destination) {
                Label(portal.action, systemImage: "arrow.up.right.square")
            }
            .font(.caption)
            .accessibilityLabel(portal.name + " · " + portal.action)
            .help(portal.destination.absoluteString)
        }
    }
}

struct TeamAPISettingsView: View {
    @ObservedObject var monitor: RouteMonitor
    @Environment(\.dismiss) private var dismiss
    @State private var provider = TeamAPIProvider.juapi
    @State private var settings = TeamJuAPISettings()
    @State private var networkKey = ""
    @State private var showQuotaDetail = false
    @State private var error: String?
    @State private var showServices = false
    @State private var modelQuery = ""
    @State private var selection = TeamAPIModelSelection()
    @State private var initialSelection = TeamAPIModelSelection()
    @State private var editingProvider: TeamAPIProvider?
    @State private var endpointRevision = 0

    private var changedProviders: [TeamAPIProvider] {
        TeamAPIProvider.providers(monitor.root).filter { selection.models(for: $0) != initialSelection.models(for: $0) }
    }

    var body: some View {
        let _ = endpointRevision
        let root = monitor.root
        let channel = provider.channel(root)
        let usesDefaultAddress = channel?.selected?.base == provider.origin
        let entries = provider.entries(monitor.root, juapiSettings: settings)
        let fullDirectory = provider.directory(monitor.root)
        let configured = provider.configured(monitor.root)
        let channelName = provider.displayName(root)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("API 渠道", systemImage: "point.3.connected.trianglepath.dotted").font(.title2.bold())
                Spacer()
                CodePlanLoginMenu()
            }
            HStack {
                Picker("渠道", selection: $provider) {
                    ForEach(TeamAPIProvider.providers(root)) { Text($0.displayName(root)).tag($0) }
                }.accessibilityIdentifier("api-provider-picker")
                Spacer()
                Button("添加自定义渠道…") { editingProvider = .custom() }
                    .accessibilityIdentifier("api-channel-add")
            }
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Label(channel == nil ? "地址未配置" : channel?.selected?.id == channel?.primary?.id ? "当前使用主地址" : "当前使用备用地址",
                          systemImage: "link")
                    Spacer()
                    Label(configured ? "已保存密钥" : "待输入密钥", systemImage: configured ? "lock.fill" : "lock.open")
                        .foregroundStyle(.secondary)
                }.font(.caption.weight(.semibold))
                if let endpoint = channel?.selected {
                    HStack {
                        Text(endpoint.base).textSelection(.enabled).font(.caption).lineLimit(2)
                            .accessibilityIdentifier("api-channel-active-address")
                        Spacer()
                        SelectedPortalLink(address: endpoint.base)
                    }
                }
                HStack {
                    let backups = max(0, (channel?.endpoints.count ?? 1) - 1)
                    Text(backups == 0 ? "未添加备用地址" : "\(backups) 个备用地址")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("编辑地址与密钥…") { editingProvider = provider }
                        .accessibilityIdentifier("api-endpoint-edit")
                }
            }.padding(10).background(TeamTitleSurface())
            if provider == .juapi {
                Toggle("在 Team 中启用 JuAPI", isOn: $settings.enabled)
                Toggle("每天同步模型目录", isOn: Binding(
                    get: { settings.autoDiscoverModels != false },
                    set: { settings.autoDiscoverModels = $0 }))
                Toggle("目录纳入全部 JuAPI 对话模型", isOn: Binding(
                    get: { settings.allConversationModels == true },
                    set: { settings.allConversationModels = $0 }))
                if usesDefaultAddress {
                    SecureField("DeepSeek 联网分组密钥（可选）", text: $networkKey).textFieldStyle(.roundedBorder)
                        .help("JuAPI 联网工具可使用 DeepSeek 分组的专用密钥。")
                    if FileManager.default.isReadableFile(atPath: TeamJuAPISettings.networkPaths(root).secret.path) {
                        Toggle("联网使用已保存的专用密钥", isOn: Binding(get: { settings.dedicatedNetworkKey == true },
                            set: { settings.dedicatedNetworkKey = $0 }))
                    }
                }
                HStack {
                    TextField("充值额度", value: $settings.rechargeUnits, format: .number).frame(width: 95)
                    Text("额度")
                    TextField("实付金额", value: $settings.rechargeYuan, format: .number).frame(width: 80)
                    Text("元")
                }.textFieldStyle(.roundedBorder)
                Toggle("官方 Auto 可使用同模型的 JuAPI 付费兜底", isOn: $settings.paidFallback)
                    .disabled(!settings.enabled)
            }
            Divider()
            HStack {
                let count = entries.filter { selection.shows($0.id, for: provider) }.count
                Label("Codex 模型 · 已启用 \(count)/\(entries.count)", systemImage: "checklist").font(.subheadline.bold())
                Spacer()
                if provider == .cehwa {
                    Text("使用手填模型").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("刷新模型") { monitor.refreshModelCatalog(provider: provider) }
                        .disabled(!configured || monitor.modelCatalogRefreshing)
                        .help("向当前地址查询一次模型目录。")
                }
            }
            if entries.isEmpty {
                Text(configured ? "当前渠道没有可选对话模型。" : "保存当前地址的 API Key 后可勾选模型。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                modelChecklist(entries)
            }
            if provider == .juapi && !fullDirectory.isEmpty {
                DisclosureGroup("JuAPI 完整服务目录 · \(fullDirectory.count) 项", isExpanded: $showServices) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(fullDirectory, id: \.id) { model in
                                HStack {
                                    Text(model.id).textSelection(.enabled)
                                    Spacer(minLength: 5)
                                    Text(provider.interfaces(model).map(\.rawValue).joined(separator: " · "))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }.font(.caption)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 98)
                }.font(.caption)
            }
            if let issue = monitor.modelCatalogState.issues.first(where: { $0.hasPrefix(channelName + " ") }) {
                Text(issue).font(.caption).foregroundStyle(.orange)
            }
            if let meter = monitor.apiQuotaChannels.first(where: { $0.provider == provider }) {
                HStack {
                    Button("额度与用量…") {
                        if meter.isJuAPIWallet { monitor.refreshJuAPI() }
                        else if meter.reader != nil { monitor.refreshAPIQuotas(meter.provider) }
                        showQuotaDetail = true
                    }.popover(isPresented: $showQuotaDetail) { TeamAPIQuotaDetail(monitor: monitor, channel: meter) }
                    Text(monitor.apiQuotaHeadline(meter)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("关闭", role: .cancel) { dismiss() }.buttonStyle(TeamButton())
                Button("保存") { save() }.buttonStyle(TeamButton(prominent: true)).keyboardShortcut(.defaultAction)
                    .disabled(monitor.modelCatalogRefreshing || (provider != .juapi && changedProviders.isEmpty))
            }
        }.padding(24).frame(width: 530).background(TeamPaper())
            .onAppear {
                monitor.reloadAPIQuotaChannels()
                settings = monitor.juapiSettings
                selection = TeamAPIModelSelection.read(monitor.root)
                initialSelection = selection
            }
            .onChange(of: provider) { _, _ in
                networkKey = ""; showQuotaDetail = false; error = nil; showServices = false; modelQuery = ""
            }
            .sheet(item: $editingProvider) { editing in
                TeamAPIEndpointEditor(provider: editing, root: root) {
                    provider = editing
                    endpointRevision += 1
                    monitor.reloadAPIQuotaChannels()
                    error = nil
                    monitor.refreshModelCatalog(localOnly: true)
                }
            }
    }

    private func modelChecklist(_ entries: [TeamAPIModelDirectory.Entry]) -> some View {
        let ids = Set(entries.map(\.id))
        let query = modelQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = entries.filter { query.isEmpty || $0.id.localizedCaseInsensitiveContains(query) ||
            $0.name?.localizedCaseInsensitiveContains(query) == true }.sorted { $0.id < $1.id }
        return VStack(alignment: .leading, spacing: 7) {
            HStack {
                TextField("搜索模型", text: $modelQuery).textFieldStyle(.roundedBorder)
                Button("全部启用") { selection.setModels(nil, for: provider) }.fixedSize()
                    .disabled(selection.models(for: provider) == nil)
                Button("清空勾选") { selection.setModels([], for: provider) }.fixedSize()
                    .disabled(selection.models(for: provider)?.isEmpty == true)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if rows.isEmpty { Text("没有匹配的模型").foregroundStyle(.secondary) }
                    ForEach(rows, id: \.id) { model in
                        HStack(spacing: 6) {
                            Toggle(model.id, isOn: Binding(
                                get: { selection.shows(model.id, for: provider) },
                                set: { enabled in
                                    var models = selection.models(for: provider) ?? ids
                                    if enabled { models.insert(model.id) }
                                    else { models.remove(model.id) }
                                    selection.setModels(models, for: provider)
                                }
                            )).toggleStyle(.checkbox).font(.system(.caption, design: .monospaced))
                                .accessibilityIdentifier("api-model-" + model.id)
                            Spacer(minLength: 5)
                            if provider.supportsImages(model) {
                                Image(systemName: "photo").foregroundStyle(.secondary)
                                    .help("Team 允许附加图片，识图能力取决于当前 API 线路。")
                                    .accessibilityLabel("允许附加图片")
                            }
                        }.padding(.vertical, 2)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(7)
            }.frame(height: min(130, max(27, CGFloat(rows.count) * 21 + 10)))
                .background(TeamTitleSurface())
            Text(selection.models(for: provider) == nil
                 ? "全部启用时，新模型随目录加入。"
                 : "仅显示已勾选模型。保存后重开 Codex 加载。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func save() {
        let networkValue = networkKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !networkValue.contains(where: \.isWhitespace) else {
            error = "联网分组密钥须为单行且不能含空格。"; return
        }
        if provider == .juapi {
            guard settings.rechargeUnits > 0, settings.rechargeUnits.isFinite,
                  settings.rechargeYuan > 0, settings.rechargeYuan.isFinite else {
                error = "请填写有效的充值额度和实付金额。"; return
            }
            if settings.enabled && !provider.configured(monitor.root) {
                error = "请在「编辑地址与密钥」中填写当前地址的 JuAPI Key。"; return
            }
        }
        do {
            if !changedProviders.isEmpty {
                var saved = TeamAPIModelSelection.read(monitor.root)
                for changed in changedProviders {
                    saved.setModels(selection.models(for: changed), for: changed)
                }
                try saved.save(monitor.root)
            }
            if provider == .juapi {
                let usesDefaultAddress = (try? provider.activeEndpoint(monitor.root).base) == provider.origin
                if usesDefaultAddress && !networkValue.isEmpty {
                    let paths = TeamJuAPISettings.networkPaths(monitor.root)
                    try paths.prepare()
                    try privateWrite(Data(networkValue.utf8), to: paths.secret)
                    let cache = TeamJuAPISettings.networkCatalog(monitor.root)
                    if FileManager.default.fileExists(atPath: cache.path) { try FileManager.default.removeItem(at: cache) }
                    settings.dedicatedNetworkKey = true
                }
                settings.approvedModels = monitor.juapiSettings.approvedModels
                if settings.approvedModels.isEmpty { settings.approvedModels = TeamJuAPISettings.qualifiedModels }
                let needsDirectory = usesDefaultAddress && (!networkValue.isEmpty ||
                    (settings.dedicatedNetworkKey == true && monitor.juapiSettings.dedicatedNetworkKey != true) ||
                    (settings.enabled && TeamAPIModelDirectory.read(monitor.root, provider: .juapi) == nil))
                try monitor.saveJuAPI(settings, refreshDirectory: needsDirectory)
            } else {
                monitor.refreshModelCatalog(localOnly: true)
            }
            dismiss()
        } catch { self.error = (error as? AppFailure)?.message ?? "渠道设置保存失败。" }
    }

}

struct TeamAPIEndpointEditor: View {
    let provider: TeamAPIProvider
    let root: URL
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var channel: TeamAPIChannel
    @State private var keys: [UUID: String] = [:]
    @State private var selectedID: UUID
    @State private var modelIDs: String
    @State private var issue: String?
    @FocusState private var addressFocused: Bool

    init(provider: TeamAPIProvider, root: URL, saved: @escaping () -> Void) {
        self.provider = provider
        self.root = root
        self.saved = saved
        let empty = TeamAPIEndpoint(base: "")
        let channel = provider.channel(root) ?? TeamAPIChannel(name: "", endpoints: [empty], active: empty.id)
        _channel = State(initialValue: channel)
        _selectedID = State(initialValue: channel.active)
        _modelIDs = State(initialValue: channel.manualModels.joined(separator: "\n"))
    }

    private var selectedIndex: Int { channel.endpoints.firstIndex { $0.id == selectedID } ?? 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(provider.isCustom && provider.channel(root) == nil ? "添加自定义渠道" : provider.displayName(root),
                  systemImage: "point.3.connected.trianglepath.dotted").font(.title2.bold())
            if provider.isCustom {
                VStack(alignment: .leading, spacing: 5) {
                    Text("渠道名称").font(.subheadline.weight(.semibold))
                    TextField("填写易辨认的名称", text: $channel.name).textFieldStyle(.roundedBorder)
                        .accessibilityLabel("渠道名称").accessibilityIdentifier("api-channel-name")
                }
            }
            addresses
            if provider.manualSyncOnly { models }
            if let issue {
                Text(issue).font(.caption).foregroundStyle(.orange).accessibilityIdentifier("api-channel-error")
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.buttonStyle(TeamButton())
                Button("保存渠道") { save() }.buttonStyle(TeamButton(prominent: true))
                    .accessibilityIdentifier("api-channel-save")
            }
        }.padding(24).frame(width: 486).background(TeamPaper())
    }

    private var addresses: some View {
        let index = selectedIndex
        let endpoint = channel.endpoints[index]
        let normalized = try? TeamAPIEndpoint.normalize(endpoint.base)
        let hasKey = normalized.map { base in
            FileManager.default.isReadableFile(atPath: TeamAPIEndpoint(base: base).keyFile(provider, root).path)
        } ?? false
        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("接口地址").font(.subheadline.weight(.semibold))
                SelectedPortalLink(address: normalized)
                Spacer()
                Button {
                    let endpoint = TeamAPIEndpoint(base: "")
                    channel.endpoints.append(endpoint)
                    selectedID = endpoint.id
                    addressFocused = true
                } label: { Label("添加备用地址", systemImage: "plus") }
                    .disabled(channel.endpoints.count >= 16)
                    .accessibilityIdentifier("api-endpoint-add")
            }
            Picker("编辑地址", selection: $selectedID) {
                ForEach(Array(channel.endpoints.enumerated()), id: \.element.id) { offset, item in
                    let role = offset == 0 ? "主地址" : "备用地址 \(offset)"
                    let host = URLComponents(string: item.base)?.host
                    Text(role + (host.map { " · " + $0 } ?? "") + (item.id == channel.active ? " （当前使用）" : ""))
                        .tag(item.id)
                }
            }.accessibilityIdentifier("api-endpoint-picker")
            TextField("https://api.example.com/v1", text: Binding(
                get: { channel.endpoints.first { $0.id == endpoint.id }?.base ?? "" },
                set: { value in
                    guard let current = channel.endpoints.firstIndex(where: { $0.id == endpoint.id }) else { return }
                    if (try? TeamAPIEndpoint.normalize(value)) != normalized { keys.removeValue(forKey: endpoint.id) }
                    channel.endpoints[current].base = value
                }))
                .textFieldStyle(.roundedBorder).focused($addressFocused)
                .accessibilityLabel("接口基础地址").accessibilityIdentifier("api-endpoint-address")
            SecureField(hasKey ? "替换 API Key（留空沿用）" : "填写此地址的 API Key", text: Binding(
                get: { keys[endpoint.id, default: ""] }, set: { keys[endpoint.id] = $0 }))
                .textFieldStyle(.roundedBorder).disabled(normalized == nil)
                .accessibilityLabel("此地址的 API Key").accessibilityIdentifier("api-endpoint-key")
            HStack {
                if endpoint.id == channel.active {
                    Label("当前使用", systemImage: "checkmark.circle.fill").font(.caption)
                } else {
                    Button("设为当前使用") { channel.active = endpoint.id }
                        .disabled(normalized == nil).accessibilityIdentifier("api-endpoint-activate")
                }
                Spacer()
                if index > 0 {
                    Button("设为主地址") { channel.endpoints.swapAt(0, index) }
                        .disabled(normalized == nil)
                }
                if channel.endpoints.count > 1 {
                    Button("移除此地址", role: .destructive) {
                        channel.endpoints.removeAll { $0.id == endpoint.id }
                        keys.removeValue(forKey: endpoint.id)
                        selectedID = channel.endpoints[0].id
                        if channel.active == endpoint.id { channel.active = selectedID }
                    }
                }
            }
            Text("请求只发到当前地址。备用地址由你切换。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(10).background(TeamTitleSurface())
    }

    private var models: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("模型 ID（每行一个）").font(.subheadline.weight(.semibold))
                Spacer()
                Picker("接口协议", selection: Binding(
                    get: { channel.anthropic == true ? "messages" : channel.responses ? "responses" : "chat" },
                    set: { channel.responses = $0 == "responses"; channel.anthropic = $0 == "messages" ? true : nil }
                )) {
                    Text("Chat Completions").tag("chat")
                    Text("Responses").tag("responses")
                    if provider.isCustom { Text("Anthropic Messages").tag("messages") }
                }.fixedSize().accessibilityIdentifier("api-channel-protocol")
            }
            TextEditor(text: $modelIDs).font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(4).frame(height: 61)
                .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
                .accessibilityLabel("模型 ID，每行一个").accessibilityIdentifier("api-channel-models")
            Text(provider == .cehwa ? "手填模型即可使用，Team 不请求模型目录。" : "填写服务商提供的模型 ID，可直接使用，无需刷新目录。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func save() {
        channel.manualModels = modelIDs.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
        do {
            try channel.save(root, provider: provider, keys: keys)
            saved()
            dismiss()
        } catch { issue = (error as? AppFailure)?.message ?? "地址与密钥未能保存，请重试。" }
    }
}

struct JuAPIQuotaCard: View {
    @ObservedObject var monitor: RouteMonitor
    @Environment(\.teamSkin) private var skin

    var body: some View {
        HStack(spacing: 6) {
            if monitor.panelStyle == .icon {
                let fraction = monitor.juapiBalance.flatMap { balance in
                    let units = monitor.juapiSettings.rechargeUnits
                    return units > 0 ? balance.available / units : nil
                }
                TeamStatusRing(fraction: fraction, color: skin.violet, size: 32) {
                    Image(systemName: "bolt.horizontal").font(.system(size: 11, weight: .semibold)).foregroundStyle(skin.violet)
                }.help("余额相对一档充值额度")
            }
            readings
        }.padding(monitor.panelStyle == .standard ? 10 : 7).modifier(TeamCard(color: skin.violet))
            .contextMenu {
                Button("刷新 JuAPI 余额", action: monitor.refreshJuAPI).disabled(monitor.juapiRefreshing)
            }
    }

    private var readings: some View {
        VStack(spacing: monitor.panelStyle == .standard ? 6 : 4) {
            HStack(spacing: 5) {
                if monitor.panelStyle == .icon { Text("JuAPI").fontWeight(.semibold) }
                else { Label("JuAPI", systemImage: "bolt.horizontal.circle").fontWeight(.semibold) }
                Spacer()
                FreshnessBadge(date: monitor.juapiBalance?.updatedAt, busy: monitor.juapiRefreshing, error: monitor.juapiError)
            }.font(.system(size: 11))
            TeamPortraitStatPair {
                Text(monitor.juapiBalance.map { Self.yuan($0.available * monitor.juapiSettings.yuanPerUnit) } ?? "余额 —")
                    .fontWeight(.semibold).monospacedDigit()
            } trailing: {
                TeamUsagePulse(outputStatus: monitor.routeStatus(account: TeamJuAPISettings.providerID),
                               minute: monitor.minuteUsage[TeamJuAPISettings.providerID],
                               pending: monitor.waitingForUsage(TeamJuAPISettings.providerID))
            }.font(.system(size: 11))
            TeamPortraitStatPair {
                Text(monitor.juapiBalance?.used.map { "渠道累计 " + Self.yuan($0 * monitor.juapiSettings.yuanPerUnit) } ?? "渠道累计 —")
                    .help("JuAPI 账单口径，按实付充值折算")
            } trailing: {
                Text("本机 " + (monitor.juapiUsage.map { shortTokens($0.totals.total) } ?? "—"))
                    .help("只统计 Team 收到的 JuAPI Token")
            }.font(.system(size: 10)).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    static func yuan(_ value: Double) -> String { "¥" + value.formatted(.number.precision(.fractionLength(2))) }
}

struct TeamResetTimeline: View {
    @Environment(\.teamSkin) private var skin
    @ObservedObject var monitor: RouteMonitor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let now = Date()
        let entries = monitor.accounts.enumerated().flatMap { index, account in
            (monitor.quotas[account.id]?.limits.windows ?? []).compactMap { window -> ResetEntry? in
                guard let at = window.resetsAt, at > now.timeIntervalSince1970 else { return nil }
                guard window.windowDurationMins == 300 || window.windowDurationMins == 10080 else { return nil }
                return ResetEntry(account: monitor.accountLabel(account, index: index),
                                  window: window.windowDurationMins == 300 ? "5h" : "周", remaining: window.remaining,
                                  time: Date(timeIntervalSince1970: at), color: skin.accountColor(index))
            }
        }.sorted { $0.time < $1.time }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("额度重置", systemImage: "calendar.badge.clock").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.buttonStyle(TeamButton())
            }
            if entries.isEmpty { Text("等待官方返回重置时间").foregroundStyle(.secondary) }
            ForEach(Array(entries.enumerated()), id: \.offset) { index, item in
                HStack {
                    Circle().fill(item.color).frame(width: 7, height: 7)
                    Text(item.account).fontWeight(.medium)
                    Text(item.window + " " + String(format: "%.0f%%", item.remaining)).foregroundStyle(.secondary)
                    Spacer()
                    if index == 0 { Text("最近").font(.caption).foregroundStyle(.secondary) }
                    Text(item.time.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()))
                        .monospacedDigit()
                }
            }
        }.padding(20).frame(minWidth: 370).background(TeamPaper())
    }

    private struct ResetEntry {
        var account: String
        var window: String
        var remaining: Double
        var time: Date
        var color: Color
    }
}

struct TeamReceiptPresentation: Identifiable {
    let id = UUID()
    let event: RouteEvent?
}

struct TeamRouteInspector: View {
    @ObservedObject var monitor: RouteMonitor
    @Environment(\.dismiss) private var dismiss
    var initial: RouteEvent?
    @State private var selection: String?

    init(monitor: RouteMonitor, initial: RouteEvent?) {
        self.monitor = monitor
        self.initial = initial
        _selection = State(initialValue: initial?.id)
    }

    var body: some View {
        let events = monitor.receipts.filter { other in
            guard let initial else { return true }
            return (other.parentID ?? other.taskID ?? other.id) == (initial.parentID ?? initial.taskID ?? initial.id) &&
                other.accountID == initial.accountID && other.providerID == initial.providerID &&
                teamModelSlug(other.model) == teamModelSlug(initial.model)
        }
        let event = events.first { $0.id == selection } ?? (selection == initial?.id ? initial : nil)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("路由回放", systemImage: "clock.arrow.circlepath").font(.headline)
                Spacer()
                Text("最近 \(events.count) 条").font(.caption).foregroundStyle(.secondary)
                Button("关闭") { dismiss() }.buttonStyle(TeamButton())
            }
            HSplitView {
                List(selection: $selection) {
                    ForEach(events) { row in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(monitor.accountLabel(row) + " · " + teamDisplayModel(row.model)).lineLimit(1)
                            Text((number(row) ?? "对话") + " · " + routePhase(row.phase) + " · " + row.at.formatted(date: .omitted, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }.tag(row.id)
                    }
                }.scrollContentBackground(.hidden).background(TeamTitleSurface())
                    .frame(minWidth: 180, idealWidth: 235)
                if let event {
                    TeamRouteReceipt(monitor: monitor, event: event).id(event.id).frame(minWidth: 275)
                } else { Text("选择一条记录查看详情").foregroundStyle(.secondary).frame(minWidth: 275) }
            }.frame(minHeight: 310)
        }.padding(16).frame(minWidth: 560, minHeight: 370).background(TeamPaper())
            .onAppear { if selection == nil { selection = events.first?.id } }
    }

    private func number(_ event: RouteEvent) -> String? {
        event.parentID.flatMap { monitor.conversationNumbers[$0] } ?? event.taskID.flatMap { monitor.conversationNumbers[$0] }
    }
}

private struct TeamRouteReceipt: View {
    @ObservedObject var monitor: RouteMonitor
    var event: RouteEvent
    var thread: String? { (event.parentID ?? event.taskID).flatMap { UUID(uuidString: $0) == nil ? nil : $0 } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(monitor.accountLabel(event) + " · " + teamDisplayModel(event.model)).font(.headline)
                if let thread, let number = monitor.conversationNumbers[thread] { Text("对话 " + number).font(.caption.monospacedDigit()) }
                if let start = event.openedAt { point("开始连接", start) }
                if let start = event.startedAt { point("收到有效响应", start) }
                point(routePhase(event.phase), event.at)
                Text(event.reason).font(.callout).fixedSize(horizontal: false, vertical: true)
                if let tokens = event.tokens { Text("本次 " + shortTokens(tokens.total) + " Tokens").font(.caption) }
                if let billing = event.billing { Text("计费线路 · " + billing).font(.caption).foregroundStyle(.secondary) }
                if let thread, let home = monitor.launcher?.sessions.sharedHome, localThreadExists(home, id: thread) {
                    Button(event.phase == "interrupted" ? "回原对话续接" : "打开原对话", systemImage: "arrow.up.right.square") {
                        if let link = URL(string: "codex://threads/" + thread) { NSWorkspace.shared.open(link) }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
        }
    }

    private func point(_ title: String, _ date: Date) -> some View {
        Label(title + " · " + date.formatted(date: .omitted, time: .standard), systemImage: "circle")
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }
}

func routePhase(_ phase: String) -> String {
    switch phase {
    case "connecting": return "连接中"
    case "streaming": return "传输中"
    case "completed": return "已完成"
    case "failed": return "未接通"
    case "interrupted": return "中断"
    default: return phase
    }
}

struct TeamModelCard: View {
    @Environment(\.teamSkin) private var skin
    let model: TeamModelTotal
    let official: TeamModelTotal?
    let juapi: TeamModelTotal?
    let receipts: [RouteEvent]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let completed = receipts.filter { teamModelSlug($0.model) == model.id && ["completed", "failed", "interrupted"].contains($0.phase) }
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label(model.name, systemImage: "chart.bar.doc.horizontal").font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.buttonStyle(TeamButton())
            }
            row("官方", total: official, events: completed.filter { $0.destination == "official" })
            row("JuAPI", total: juapi, events: completed.filter { $0.providerID == TeamJuAPISettings.providerID })
            Text("完成率以近期请求为样本。美元金额为 OpenAI 标准 API 等价估算。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(20).frame(minWidth: 385).background(TeamPaper())
    }

    private func row(_ name: String, total: TeamModelTotal?, events: [RouteEvent]) -> some View {
        let metric = TeamModelMetrics(events: events)
        return VStack(alignment: .leading, spacing: 5) {
            Text(name).font(.subheadline.bold())
            HStack {
                Text(total.map { shortTokens($0.tokens) + " Tokens" } ?? "Token —")
                Spacer()
                Text(total?.estimatedUSD.map { "≈ " + $0.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US"))) } ?? "美元等价 —")
            }.font(.caption.monospacedDigit())
            Text("首响中位 " + (metric.firstOutputMedian.map { String(format: "%.1fs", $0) } ?? "—") +
                 " · 完成 \(metric.completed)/\(metric.count) 次")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }.padding(9).modifier(TeamCard(color: name == "JuAPI" ? skin.violet : skin.blue))
    }
}
