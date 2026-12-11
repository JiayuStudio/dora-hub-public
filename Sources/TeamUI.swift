import SwiftUI
import AppKit

struct CodexTeamApp: App {
    @StateObject private var launcher = Launcher()
    @StateObject private var monitor = RouteMonitor()
    @StateObject private var gateway = TeamGatewayMonitor()
    @Environment(\.openWindow) private var openWindow
    @State private var didApplyLaunchWindows = false

    var body: some Scene {
        Window("Dora Hub Public", id: "launcher") {
            TeamLauncherView(launcher: launcher, monitor: monitor, gateway: gateway)
                .teamSkinScope()
                .onAppear {
                    monitor.launcher = launcher
                    launcher.onCatalogChange = { [weak routeMonitor = monitor] in routeMonitor?.refreshModelCatalog(localOnly: true) }
                    monitor.reload()
                    gateway.refresh()
                    guard !didApplyLaunchWindows else { return }
                    didApplyLaunchWindows = true
                    let requested = CommandLine.arguments
                    if requested.contains("--restore-quota-window") { monitor.showPanel() }
                }
        }.defaultSize(width: 560, height: 510)
            .windowResizability(.contentMinSize)
            .commands {
                CommandGroup(replacing: .newItem) {}
                CommandMenu("模型") {
                    Button("模型顺序…", action: openModelOrder).keyboardShortcut("m", modifiers: [.command, .shift])
                    Button("刷新模型") { monitor.refreshModelCatalog(force: true) }
                        .keyboardShortcut("r", modifiers: [.command, .shift])
                        .disabled(monitor.modelCatalogRefreshing || launcher.busy)
                }
                CommandMenu("外观") { TeamSkinPicker() }
            }
        Window("Dora Hub Public · 本地工作区", id: "local-workspace") {
            LocalWorkspaceView(launcher: launcher).teamSkinScope()
        }.windowResizability(.contentMinSize)
        MenuBarExtra("Dora Hub Public", systemImage: "person.2.fill") {
            Button("模型顺序…", action: openModelOrder)
            Button("刷新模型") { monitor.refreshModelCatalog(force: true) }
                .disabled(monitor.modelCatalogRefreshing || launcher.busy)
            Divider()
            Button("官方账号额度", action: monitor.showPanel)
            Button("Team Monitor"){TeamReviewWindow.shared.show()}
            Button("打开 Dora Hub Public", action: openLauncher)
            Menu("皮肤") { TeamSkinPicker() }
            Divider()
            Button("退出 Dora Hub Public") { launcher.cancelLogin(); NSApp.terminate(nil) }
        }
    }

    private func openLauncher() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "launcher")
    }

    private func openModelOrder() {
        openLauncher()
        monitor.showsModelOrder = true
    }
}

struct TeamLauncherView: View {
    @ObservedObject var launcher: Launcher
    @ObservedObject var monitor: RouteMonitor
    @ObservedObject var gateway: TeamGatewayMonitor
    var accountPanel = false
    @Environment(\.teamSkin) private var skin
    @Environment(\.openWindow) private var openWindow
    @State private var firstPinned: String?
    @State private var showAccounts = false
    @State private var showAPI = false
    @State private var showGateway = false
    @State private var showLogin = false
    @State private var showRename = false
    @State private var alias = ""

    var body: some View {
        Group {
            if accountPanel {
                VStack(alignment: .leading, spacing: 14) {
                    Text(launcher.activeText).font(.callout.monospaced()).foregroundStyle(.secondary)
                    account
                    Divider()
                    footer
                }.padding(18).frame(minWidth: 445)
            } else {
                VStack(spacing: 0) {
                    header.padding(.horizontal, 22).padding(.vertical, 17)
                    Divider()
                    ScrollView { VStack(alignment: .leading, spacing: 18) { models; account; tools }.padding(.horizontal, 22).padding(.vertical, 16) }
                    Divider()
                    footer.padding(.horizontal, 22).padding(.vertical, 12)
                }.frame(minWidth: 530, minHeight: 422).background(TeamPaper())
            }
        }
            .disabled(launcher.busy || launcher.loginBusy)
            .onAppear(perform: updateFirstPinned)
            .onChange(of: monitor.modelCatalogState.changedAt) { _, _ in updateFirstPinned() }
            .sheet(isPresented: $monitor.showsModelOrder) { TeamModelOrderView(monitor: monitor) }
            .sheet(isPresented: $showGateway) { TeamGatewayView(monitor: gateway, channels: monitor) }
            .sheet(isPresented: $showAccounts) { OfficialAccountsView(launcher: launcher) }
            .sheet(isPresented: $showAPI) { TeamAPISettingsView(monitor: monitor) }
            .sheet(isPresented: $showLogin) { AccountLoginView(launcher: launcher) }
            .alert("账号名称", isPresented: $showRename) {
                TextField("名称", text: $alias)
                Button("保存") { launcher.renameAccount(alias) }
                Button("取消", role: .cancel) {}
            }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApplication.shared.applicationIconImage).resizable()
                .frame(width: 44, height: 44).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Dora Hub Public").font(.system(.title2, design: skin.headingDesign).bold())
                Text(launcher.activeText).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 4) {
                Menu { TeamSkinPicker() } label: { Label("皮肤", systemImage: "swatchpalette") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help("当前皮肤：\(skin.title)").accessibilityValue(skin.title)
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    private var models: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("模型").font(.system(.headline, design: skin.headingDesign))
                        .accessibilityAddTraits(.isHeader)
                    Text(firstPinned.map { "首个置顶  " + $0 } ?? "按默认顺序显示")
                        .font(.callout).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 14)
                HStack(spacing: 7) {
                    Button { monitor.showsModelOrder = true } label: {
                        Label("模型顺序…", systemImage: "line.3.horizontal.decrease")
                    }.buttonStyle(TeamButton(prominent: true))
                    Button { monitor.refreshModelCatalog(force: true) } label: {
                        Label("刷新模型", systemImage: "arrow.clockwise")
                    }.buttonStyle(TeamButton()).disabled(monitor.modelCatalogRefreshing)
                }
            }
            HStack(spacing: 7) {
                let state = monitor.modelCatalogState
                let apiCount = state.apiCounts?.values.reduce(0, +) ?? state.juapiCount
                Text("主账号 \(state.officialCount)  /  API \(apiCount)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 6)
                if monitor.modelCatalogRefreshing { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Text(modelStatus).font(.caption).foregroundStyle(state.issues.isEmpty ? Color.secondary : .orange)
                    .multilineTextAlignment(.trailing)
                    .help(state.issues.joined(separator: "\n"))
            }
        }.padding(13).modifier(TeamCard(color: skin.blue, emphasized: true))
    }

    private var modelStatus: String {
        let state = monitor.modelCatalogState
        if monitor.modelCatalogRefreshing { return "正在刷新目录…" }
        if !state.issues.isEmpty { return "目录有 \(state.issues.count) 项待重试" }
        if launcher.liveCatalogConnected { return "Codex 已接入实时目录" }
        if let start = launcher.managedLaunchDate, let changed = state.changedAt, changed > start {
            return "当前 Codex 使用启动时目录"
        }
        if let at = state.at { return "同步于 " + at.formatted(date: .omitted, time: .shortened) }
        return "本机目录"
    }

    private var account: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("账号与渠道").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Menu("账号管理") {
                    Button("添加官方账号…") { showLogin = true }
                    Button("保存当前官方登录", action: launcher.saveCurrent)
                    Button("重命名所选账号…") {
                        alias = launcher.accounts.first { $0.id == launcher.selectedAccount }?.name ?? ""
                        showRename = true
                    }.disabled(launcher.selectedAccount.isEmpty)
                    Button("移除所选账号", role: .destructive, action: launcher.removeAccount)
                        .disabled(launcher.selectedAccount.isEmpty)
                    if launcher.canUndoRemoval { Button("撤销移除", action: launcher.undoRemoveAccount) }
                    if launcher.officialOnlyActive {
                        Divider()
                        Button("恢复纯官方", action: launcher.restorePureOfficial)
                    }
                }.menuStyle(.borderlessButton).fixedSize()
            }
            HStack(spacing: 7) {
                Picker("主账号", selection: $launcher.selectedAccount) {
                    Text("当前官方登录").tag("")
                    ForEach(launcher.accounts) { Text(launcher.displayName($0)).tag($0.id) }
                }.lineLimit(1)
                if launcher.officialRouting.enabled {
                    Button("Auto 账号顺序…") { showAccounts = true }.buttonStyle(TeamButton())
                        .help("查看已有账号设置。")
                }
                Button("API 渠道…") { showAPI = true }.buttonStyle(TeamButton())
            }
        }
    }

    private var tools: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("工作区与监控").font(.headline).accessibilityAddTraits(.isHeader)
            HStack(spacing: 7) {
                Button("本地工作区") { openWindow(id: "local-workspace") }
                Button("额度浮窗", action: monitor.showPanel)
                Button("Team Monitor"){TeamReviewWindow.shared.show()}
                Button { showGateway = true } label: {
                    Label("API 网关", systemImage: gateway.online ? "link.circle.fill" : "link")
                }
                Spacer(minLength: 0)
            }.buttonStyle(TeamButton())
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if launcher.busy { ProgressView().controlSize(.small) }
            Text(launcher.status.isEmpty ? launcher.topology : launcher.status)
                .font(.caption).foregroundStyle(launcher.failed ? .orange : .secondary)
                .lineLimit(2)
            Spacer(minLength: 8)
            if !accountPanel {
                Button(launcher.launchTitle, action: launcher.openSelected)
                    .buttonStyle(TeamButton(prominent: true))
                    .help("打开 Codex。切换主账号或启用新版 Team 时会重开官方窗口。")
            }
        }
    }

    private func updateFirstPinned() {
        let order = (try? TeamModelOrder.read(monitor.root))?.pinned ?? []
        let models = (try? TeamCatalogModel.visible(in: monitor.root)) ?? []
        firstPinned = order.lazy.compactMap { id in models.dropFirst().first { $0.id == id }?.name }.first
    }
}
