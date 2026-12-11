import SwiftUI

func reviewProviderLabel(_ provider: String) -> String {
    ["codex": "Codex 旧版独立审核订阅", "codex-subscription": "Codex 订阅", "juapi": "JuAPI", "cehwa": "词花", "nowcoding": "NowCoding", "step-plan": "Step Plan 订阅", "deepseek": "DeepSeek 官方按量",
     "gguf": "本机 GGUF", "local": "本机规则"][provider] ?? provider
}

func reviewUsesExternalAPI(_ provider: String) -> Bool {
    ["juapi", "cehwa", "nowcoding"].contains(provider) || provider.hasPrefix("custom-")
}

func reviewUsesExactModel(_ provider: String) -> Bool {
    provider == "codex-subscription" || reviewUsesExternalAPI(provider)
}

extension ReviewModelRow {
    var subscription: ReviewSubscriptionModel? {
        provider == "codex-subscription" ? ReviewSubscriptionModel(id) : nil
    }
    var providerLabel: String { channelName ?? subscription?.shortAccount ?? reviewProviderLabel(provider) }
    var modelLabel: String {
        let modelID = subscription?.slug ?? id
        let display = name.flatMap { $0.isEmpty || $0 == modelID ? nil : $0 }
        return display.map { $0 + " (" + modelID + ")" } ?? modelID
    }
    var selectionLabel: String { providerLabel + " / " + modelLabel }
    var selector: ReviewSelector {
        ReviewSelector(provider: provider, family: family == "other" ? "" : family, model: id)
    }

    func canSelect(for role: String, mode: String) -> Bool {
        if mode == "Offline" && !["gguf", "local"].contains(provider) { return false }
        if reviewUsesExactModel(provider) { return reviewWorkRoles.contains(role) || reviewReviewerRoles.contains(role) }
        return provider != "local" || (role == "L0" && family == "policy")
            || (role == "L5" && ["human", "tests"].contains(family))
    }
}

private struct ReviewDraft {
    let id: String
    var name: String
    var enabled: Bool
    var level: Int
    let mode: String
    let revision: String
    var roles: [String: ReviewRole]
    var contextTokens: Int
    var maxTokens: Int
    var allowMetered: Bool
    var maxUSD: Double
    var arbitration: String
    var workConfigured: Bool
    private let source: ReviewJSON

    init(_ profile: ReviewModelProfile, policy: ReviewJSON) {
        id = profile.id
        name = profile.name
        enabled = profile.enabled || profile.revision.isEmpty
        level = profile.level
        mode = profile.mode
        revision = profile.revision
        roles = profile.config.roles
        contextTokens = policy["contextTokens"] as? Int ?? 4096
        let cost = policy["cost"] as? ReviewJSON ?? [:]
        maxTokens = cost["maxTokens"] as? Int ?? 160000
        allowMetered = cost["allowMetered"] as? Bool ?? false
        maxUSD = cost["maxUSD"] as? Double ?? 0
        arbitration = (policy["workflow"] as? ReviewJSON)?["arbitration"] as? String ?? "conflict"
        workConfigured = profile.workConfigured ?? false
        source = policy
    }

    func payload() throws -> ReviewJSON {
        var policy = source
        policy["roles"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(roles))
        policy["contextTokens"] = contextTokens
        var cost = policy["cost"] as? ReviewJSON ?? [:]
        cost["maxTokens"] = maxTokens
        cost["allowMetered"] = allowMetered
        cost["maxUSD"] = allowMetered ? maxUSD : 0
        policy["cost"] = cost
        var workflow = policy["workflow"] as? ReviewJSON ?? [:]
        workflow["arbitration"] = arbitration
        policy["workflow"] = workflow
        return ["id": id, "name": name, "enabled": enabled, "level": level, "mode": mode,
                "previous": revision, "policy": policy, "workConfigured": workConfigured]
    }
}

private struct ReviewCombination: Decodable, Identifiable {
    let id: String
    let name: String
    let enabled: Bool
}

private struct ReviewProfileVersion: Decodable, Identifiable {
    let revision: String
    let name: String
    let updatedAt: Double
    var id: String { revision }
}

@MainActor private final class ReviewStudioState: ObservableObject {
    @Published var draft: ReviewDraft?
    @Published var preview: ReviewModelProfile?
    @Published var combinations: [ReviewCombination] = []
    @Published var models: [ReviewModelRow] = []
    @Published var versions: [ReviewProfileVersion] = []
    @Published var busy = false
    @Published var status = ""
    @Published var fault = ""
    @Published var pendingRevision: String?

    init() { load() }

    func perform(_ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        fault = ""
        Task {
            defer { busy = false }
            do { try await action() }
            catch { fault = error.localizedDescription }
        }
    }

    private func request(_ op: String, _ args: ReviewJSON = [:]) async throws -> Any {
        try await Task.detached { try ReviewDesk.request(op, args) }.value
    }

    private func take(_ response: Any) throws -> ReviewModelProfile {
        guard let profile = reviewDecode(ReviewModelProfile.self, response),
              let policy = (response as? ReviewJSON)?["policy"] as? ReviewJSON else {
            throw ReviewClientError.failure("审核配置格式无法读取。")
        }
        draft = ReviewDraft(profile, policy: policy)
        preview = profile
        return profile
    }

    func load(_ mode: String? = nil, route: String? = nil) {
        perform {
            let id = route ?? self.draft?.id ?? ReviewModelProfile.modelID
            var args: ReviewJSON = ["id": id]
            args["mode"] = mode
            let profile = try self.take(await self.request("signalReviewModel", args))
            if profile.id != ReviewModelProfile.modelID, profile.revision.isEmpty, mode == nil {
                self.draft?.name = "审核组合 " + String(self.combinations.count + 1)
            }
            self.status = mode == nil
                ? (profile.revision.isEmpty ? "尚未发布" : "已保存 · " + String(profile.revision.prefix(8)))
                : "正在编辑 " + profile.mode + " 路由"
            try await self.loadDirectory()
        }
    }

    private func loadProfiles() async throws {
        combinations = reviewDecode([ReviewCombination].self, try await request("signalReviewModels")) ?? []
        versions = reviewDecode([ReviewProfileVersion].self,
            try await request("signalReviewModelVersions", ["id": draft?.id ?? ReviewModelProfile.modelID])) ?? []
    }

    private func loadDirectory() async throws {
        let args: ReviewJSON = draft.map { ["catalogMode": $0.mode] } ?? [:]
        let data = try await request("signalInventory", args) as? ReviewJSON
        models = reviewDecode([ReviewModelRow].self, data?["models"]) ?? []
        try await loadProfiles()
    }

    func readInventory() {
        perform {
            try await self.loadDirectory()
        }
    }

    func refreshDirectory() {
        perform {
            let report = try await self.request("refresh") as? ReviewJSON
            try await self.loadDirectory()
            let failures = (report?["errors"] as? [String: String] ?? [:]).values.sorted()
            self.status = failures.isEmpty ? "已刷新模型目录" : "可用模型已刷新 · " + failures.joined(separator: "；")
        }
    }

    func previewDraft() {
        perform {
            guard let args = try self.draft?.payload() else { return }
            let response = try await self.request("signalReviewModelPreview", args)
            self.preview = reviewDecode(ReviewModelProfile.self, response)
            self.status = "预览校验已通过。"
        }
    }

    func save(activeMode: String, restoring revision: String? = nil) {
        perform {
            guard let draft = self.draft else { return }
            let response: Any
            if let revision {
                response = try await self.request("signalReviewModelRollback", ["id": draft.id, "revision": revision, "previous": draft.revision])
            } else {
                if draft.enabled, ["Online", "Hybrid"].contains(activeMode), draft.mode != "Offline",
                   !self.models.contains(where: { !["local", "gguf"].contains($0.provider) }) {
                    self.status = "正在核对已配置渠道的模型"
                    _ = try await self.request("refresh")
                    try await self.loadDirectory()
                }
                response = try await self.request("signalReviewModelSave", draft.payload())
            }
            let profile = try self.take(response)
            self.pendingRevision = profile.revision
            try await self.publish(profile, activeMode: activeMode)
            try await self.loadProfiles()
        }
    }

    func retry(activeMode: String) {
        perform {
            let response = try await self.request("signalReviewModel", ["id": self.draft?.id ?? ReviewModelProfile.modelID])
            let profile = try self.take(response)
            try await self.publish(profile, activeMode: activeMode)
        }
    }

    private func publish(_ profile: ReviewModelProfile, activeMode: String) async throws {
        status = "已保存 · 正在刷新 Codex 目录"
        let runtime = SignalWindows.shared.teamRuntime(["Online", "Hybrid"].contains(activeMode))
        try await runtime.monitor.publishReviewModel(profile.revision, route: profile.id)
        pendingRevision = nil
        runtime.launcher.refresh()
        if !profile.enabled {
            status = "审核路由已从 Codex 模型菜单隐藏。"
        } else if !runtime.launcher.teamRuntimeCurrent {
            status = "审核路由已保存。用 Dora Hub Public 重新打开 Codex 后可选择。"
        } else if !runtime.launcher.liveCatalogConnected {
            status = "目录已写入。当前 Codex 使用静态模型目录。"
        } else if activeMode != profile.mode {
            status = "目录已更新。调用前切换到 \(profile.mode)。"
        } else {
            status = "Codex 目录已更新。重新打开模型菜单即可选择。"
        }
    }
}

struct SignalReviewStudio: View {
    @ObservedObject var data: SignalData
    @ObservedObject var desk: ReviewDesk
    @Environment(\.signalSkin) private var skin
    @StateObject private var state = ReviewStudioState()
    @State private var advanced = false
    @State private var history = false
    @State private var scopeSettings = false
    @State private var teamSettings = false
    @State private var selection = ""
    @State private var editingReviewer = "L3"
    @State private var localModelsExpanded = false

    private var activeMode: String { data.mode }
    private var localModels: [(id: String, name: String)] {
        SignalLocalCatalog.entries(root: AppPaths().root, template: nil).compactMap { entry in
            guard let id = entry["slug"] as? String, let name = entry["display_name"] as? String else { return nil }
            return (id, name)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            if let draft = Binding($state.draft) {
                combinationPicker(draft)
                masthead(draft)
                if !state.fault.isEmpty {
                    Label(state.fault, systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(SignalMaterial.warning(for: skin)).textSelection(.enabled)
                    if state.pendingRevision != nil { Button("重试目录更新") { state.retry(activeMode: activeMode) } }
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("审核流程").font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if ["Online", "Hybrid"].contains(activeMode) {
                        Button("刷新模型目录") {
                            if ["Online", "Hybrid"].contains(activeMode) && draft.wrappedValue.mode != "Offline" {
                                state.refreshDirectory()
                            } else {
                                state.readInventory()
                            }
                        }.disabled(state.busy)
                    }
                }
                ReviewFlowDiagram(level: draft.level,
                    arbitration: draft.wrappedValue.arbitration, selectedRole: $editingReviewer)
                role(editingReviewer, draft).id(editingReviewer)
                DisclosureGroup("审核预算与调度", isExpanded: $advanced) {
                    VStack(alignment: .leading, spacing: 12) {
                        budgets(draft)
                        Text("调度与规划").font(.subheadline.weight(.semibold))
                        ForEach(["L0", "L1"], id: \.self) { role($0, draft) }
                    }.padding(.top, 10)
                }
                DisclosureGroup("版本历史", isExpanded: $history) { historyView }
            } else if !state.fault.isEmpty {
                Text(state.fault).foregroundStyle(SignalMaterial.warning(for: skin))
                Button("重新载入") { state.load() }
            } else {
                ProgressView("正在读取审核路由")
            }
            localDialogue
            DisclosureGroup("范围策略与工作流", isExpanded: $scopeSettings) {
                if scopeSettings {
                    VStack(alignment: .leading, spacing: 12) {
                        SignalStudio(data: data)
                        Button("原 Team 岗位与策略") { teamSettings = true }.disabled(desk.config == nil)
                    }.padding(.top, 8)
                }
            }
        }
        .onChange(of: state.draft?.id) {
            selection = ""
            editingReviewer = "L3"
        }
        .onChange(of: activeMode) { oldMode, _ in
            if !oldMode.isEmpty { state.readInventory() }
        }
        .sheet(isPresented: $teamSettings) {
            if let configuration = desk.config {
                TeamReviewSettings(desk: desk, config: configuration)
                    .background(SignalSurface()).buttonStyle(SoftButton())
            }
        }
    }

    private func combinationPicker(_ draft: Binding<ReviewDraft>) -> some View {
        let current = draft.wrappedValue
        let rows = state.combinations
        return HStack(spacing: 12) {
            Picker("审核组合", selection: Binding(get: { current.id }, set: { state.load(route: $0) })) {
                if !rows.contains(where: { $0.id == ReviewModelProfile.modelID }) {
                    Text("默认组合").tag(ReviewModelProfile.modelID)
                }
                ForEach(rows) { item in
                    Text(item.name + (item.enabled ? "" : "（已隐藏）")).tag(item.id)
                }
                if current.id != ReviewModelProfile.modelID, !rows.contains(where: { $0.id == current.id }) {
                    Text(current.name + "（草稿）").tag(current.id)
                }
            }
            .accessibilityIdentifier("review-combination-picker")
            Spacer()
            Button {
                state.load(route: "signal-review/" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
            } label: {
                Label("添加审核组合", systemImage: "plus")
            }.accessibilityIdentifier("review-combination-add")
        }.disabled(state.busy)
    }

    private func masthead(_ draft: Binding<ReviewDraft>) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 14) {
                    identity(draft)
                    publishButtons.fixedSize()
                }
                VStack(alignment: .leading, spacing: 11) {
                    identity(draft)
                    publishButtons
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { selectors(draft) }.fixedSize()
                VStack(alignment: .leading, spacing: 9) { selectors(draft) }
            }
            Divider()
            workModel(draft)
            Text("Codex 中选择此路由可直接审核选区或 Git 变更。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !state.status.isEmpty {
                Text(state.status).font(.callout.weight(.medium)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("review-publication-status")
            }
        }
        .padding(16).modifier(SoftFace(radius: 18))
    }

    private func identity(_ draft: Binding<ReviewDraft>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Codex 中的路由名称").font(.caption.weight(.semibold))
            TextField("Codex 中的路由名称", text: draft.name)
                .textFieldStyle(.roundedBorder).font(.system(size: 18, weight: .semibold))
                .accessibilityIdentifier("review-model-name")
        }.frame(minWidth: 155)
    }

    private var publishButtons: some View {
        HStack(spacing: 9) {
            if state.busy { ProgressView().controlSize(.small) }
            Button("预览生效配置") { state.previewDraft() }.disabled(state.busy)
            Button("更新到 Codex") { state.save(activeMode: activeMode) }
                .buttonStyle(SoftButton(selected: true)).disabled(state.busy)
                .accessibilityIdentifier("review-publish")
        }
    }

    @ViewBuilder private func selectors(_ draft: Binding<ReviewDraft>) -> some View {
        Picker("运行模式", selection: Binding(get: { draft.wrappedValue.mode }, set: { state.load($0) })) {
            ForEach(["Online", "Hybrid", "Offline"], id: \.self) { Text($0).tag($0) }
        }.disabled(state.busy)
        Toggle("在 Codex 显示", isOn: draft.enabled).toggleStyle(.switch).controlSize(.small)
    }

    private func slotBinding(_ key: String, _ draft: Binding<ReviewDraft>) -> Binding<ReviewRole> {
        let initial = draft.roles.wrappedValue[key]!
        return Binding(get: { draft.roles.wrappedValue[key] ?? initial }, set: { value in
            guard draft.roles.wrappedValue[key] != value else { return }
            var edited = draft.wrappedValue
            edited.roles[key] = value
            if reviewWorkRoles.contains(key) { edited.workConfigured = true }
            draft.wrappedValue = edited
        })
    }

    private func workModel(_ draft: Binding<ReviewDraft>) -> some View {
        let mode = draft.wrappedValue.mode
        let slot = slotBinding("L2", draft)
        let models = state.models.filter { $0.canSelect(for: "L2", mode: mode) }
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text("工作模型").font(.subheadline.weight(.semibold))
                    ReviewModelPicker(role: "L2", slot: slot, models: models)
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 5) {
                    Text("工作模型").font(.subheadline.weight(.semibold))
                    ReviewModelPicker(role: "L2", slot: slot, models: models)
                }
            }
            Text("保存工作模型后，在 Codex 选择此路由，照常提问或交给 Codex 执行。成稿在后台审核。工作模型自动修订，复审通过后显示最终答复。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            DisclosureGroup("工作推理、限额与替补") {
                VStack(alignment: .leading, spacing: 8) {
                    role("L2", draft, showModel: false)
                    role("L2B", draft)
                }.padding(.top, 8)
            }.font(.callout)
        }
    }

    private func role(_ key: String, _ draft: Binding<ReviewDraft>, showModel: Bool = true) -> some View {
        let slot = slotBinding(key, draft)
        let value = draft.wrappedValue
        let permitted = state.models.filter { $0.canSelect(for: key, mode: value.mode) }
        let inactive: String?
        switch key {
        case "L4" where value.level == 1: inactive = "单审时跳过"
        case "L5" where value.arbitration == "human": inactive = "当前由人工仲裁"
        case "L5" where value.level == 1 && value.arbitration != "always": inactive = "单审时跳过"
        default: inactive = nil
        }
        let preview = state.preview
        let resolved = inactive == nil && preview?.mode == value.mode && preview?.level == value.level
            && preview?.config.roles[key] == slot.wrappedValue ? preview?.resolved[key] ?? [] : []
        return ReviewStudioRole(key: key, slot: slot, models: permitted, resolved: resolved,
                                inactive: inactive, showModel: showModel)
    }

    private var localDialogue: some View {
        let entries = localModels
        return DisclosureGroup(isExpanded: $localModelsExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                Text(entries.isEmpty
                     ? "本机对话模型尚未准备好。可在模型页检查离线准备情况。"
                     : "在已接入的 Codex 桌面模型菜单选择本机模型。也可点「打开离线 Codex」从终端启动官方 Codex，离线记录单独保存。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(entries, id: \.id) { entry in
                    HStack(alignment: .firstTextBaseline) {
                        Text(entry.name).font(.subheadline.weight(.medium))
                        Spacer()
                        Text(entry.id).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if entries.isEmpty { Button("查看离线准备") { data.page = "本地模型" } }
            }.padding(.top, 8)
        } label: {
            HStack {
                Text("本机对话模型").fontWeight(.semibold)
                Spacer()
                Text(entries.isEmpty ? "待准备" : "\(entries.count) 个可选").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(12).modifier(SoftFace(inset: true, radius: 12))
    }

    private func budgets(_ draft: Binding<ReviewDraft>) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack { budgetFields(draft) }.fixedSize()
                VStack(alignment: .leading) { budgetFields(draft) }
            }
            Picker("仲裁", selection: draft.arbitration) {
                Text("按审核等级及分歧").tag("conflict")
                Text("每次仲裁").tag("always")
                Text("转人工").tag("human")
            }.frame(maxWidth: 270)
            if draft.wrappedValue.mode != "Offline" {
                Toggle("允许按量模型进入候选", isOn: draft.allowMetered)
                if draft.allowMetered.wrappedValue {
                    HStack {
                        Text("DeepSeek 官方按量上限 USD")
                        TextField("单任务费用上限", value: draft.maxUSD, format: .number).textFieldStyle(.roundedBorder).frame(width: 105)
                    }
                    Text("包含 DeepSeek 官方按量候选时，在审核浮窗确认。").font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("直接审核返回修正意见。文件修改与重审由下一轮 Codex 审核触发。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(12).modifier(SoftFace(inset: true, radius: 12))
    }

    @ViewBuilder private func budgetFields(_ draft: Binding<ReviewDraft>) -> some View {
        reviewNumber("选区上下文", value: draft.contextTokens)
        reviewNumber("任务 Token 上限", value: draft.maxTokens)
    }

    private var historyView: some View {
        VStack(alignment: .leading, spacing: 8) {
            if state.versions.isEmpty { Text("尚无历史版本。").foregroundStyle(.secondary) }
            else {
                Picker("历史版本", selection: $selection) {
                    Text("选择版本").tag("")
                    ForEach(state.versions) { version in
                        Text(version.name + " · " + Date(timeIntervalSince1970: version.updatedAt).formatted(date: .numeric, time: .shortened) + " · " + String(version.revision.prefix(8))).tag(version.id)
                    }
                }
                Button("恢复并更新到 Codex") {
                    state.save(activeMode: activeMode, restoring: selection)
                    selection = ""
                }.disabled(selection.isEmpty || state.busy)
            }
        }.padding(.vertical, 9)
    }
}

private struct ReviewStudioRole: View {
    let key: String
    @Binding var slot: ReviewRole
    let models: [ReviewModelRow]
    let resolved: [ReviewResolvedRole]
    let inactive: String?
    let showModel: Bool
    @State private var advanced = false

    private var reviewer: Bool { reviewReviewerRoles.contains(key) }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if showModel {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { title; modelPicker }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 7) { title; modelPicker }
                }
            } else {
                title
            }
            if reviewer { ReviewReasoningEditor(role: key, slot: $slot, models: models) }
            if !resolved.isEmpty {
                Text(resolved.map { candidate in
                    let name = models.first { $0.provider == candidate.provider && $0.id == candidate.id }?.selectionLabel
                    let recorded = ReviewModelRow(provider: candidate.provider, id: candidate.id, vendor: candidate.vendor,
                        family: candidate.family, efforts: candidate.efforts, billing: candidate.billing, tools: candidate.tools,
                        name: candidate.name, channelName: candidate.channelName)
                    let version = candidate.version.map { reviewUsesExactModel(candidate.provider) ? String($0.prefix(8)) : $0 }
                    return (name ?? recorded.selectionLabel)
                        + (version.map { " · " + $0 } ?? "")
                }
                    .joined(separator: "  →  "))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled).accessibilityLabel("最近校验的候选模型")
                    .fixedSize(horizontal: false, vertical: true)
            }
            DisclosureGroup(reviewer ? "限额、权限与备用" : "推理、限额与备用", isExpanded: $advanced) { knobs.padding(.top, 8) }
                .font(.caption)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).modifier(SoftFace(radius: 12))
    }

    private var title: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(key).font(.system(.caption, design: .monospaced).weight(.semibold)).foregroundStyle(.secondary)
            Text(reviewNames[key] ?? key).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if let inactive { Text(inactive).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private var modelPicker: some View { ReviewModelPicker(role: key, slot: $slot, models: models) }

    private var knobs: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !reviewer { ReviewReasoningEditor(role: key, slot: $slot, models: models) }
            ViewThatFits(in: .horizontal) {
                HStack { quotaFields }.fixedSize()
                VStack(alignment: .leading) { quotaFields }
            }
            Picker("预算约束", selection: Binding(get: { slot.budgetMode ?? "reserve" }, set: { slot.budgetMode = $0 })) {
                Text("派发前预留").tag("reserve")
                Text("接口硬上限").tag("hard")
            }.frame(maxWidth: 245)
            ForEach(Array(slot.fallbacks.enumerated()), id: \.offset) { index, model in
                HStack {
                    Text(String(index + 1) + "  " + (models.first { $0.provider == model.provider && $0.id == model.model }?.selectionLabel
                         ?? reviewProviderLabel(model.provider) + " / " + (model.model.isEmpty ? model.family : model.model)))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("上移") { slot.fallbacks.swapAt(index, index - 1) }.disabled(index == 0)
                    Button("移除") { slot.fallbacks.remove(at: index) }
                }
            }
            Menu("添加备用模型") {
                ReviewModelOptions(models: models, disabled: { model in
                    slot.fallbacks.contains(model.selector) || (slot.provider == model.provider && slot.model == model.id)
                }) { model in
                    slot.fallbacks.append(model.selector)
                }
            }.disabled(models.isEmpty || slot.fallbacks.count >= 8)
            ViewThatFits(in: .horizontal) {
                HStack { permissionFields }.fixedSize()
                VStack(alignment: .leading) { permissionFields }
            }
        }
    }

    @ViewBuilder private var quotaFields: some View {
        reviewNumber("岗位 Token", value: $slot.budget)
        reviewNumber("单次输出", value: $slot.maxOutput)
        reviewNumber("超时 / 秒", value: $slot.timeout)
        reviewNumber("并发", value: $slot.concurrency)
    }

    @ViewBuilder private var permissionFields: some View {
        ForEach(["snapshot", "evidence", "propose"], id: \.self) { grant in
            if !["L0", "L1"].contains(key), grant != "propose" || ["L2", "L2B"].contains(key) {
                Toggle(["snapshot":"读快照", "evidence":"读证据", "propose":"提交文件"][grant] ?? grant,
                       isOn: Binding(get: { slot.permissions.contains(grant) }, set: { value in
                    slot.permissions.removeAll { $0 == grant }
                    if value { slot.permissions.append(grant) }
                }))
            }
        }
    }
}

private func reviewNumber(_ title: String, value: Binding<Int>) -> some View {
    HStack(spacing: 5) {
        Text(title)
        TextField(title, value: value, format: .number.grouping(.never))
            .textFieldStyle(.roundedBorder).frame(width: 70)
    }.font(.caption)
}
