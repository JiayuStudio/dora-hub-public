import AppKit
import SwiftUI

@MainActor final class SignalTeamRuntime {
    let launcher = Launcher()
    let monitor = RouteMonitor()
    let gateway = TeamGatewayMonitor()
    let home = HomeLayoutStore()

    init(online: Bool) {
        monitor.networkPermitted = online
        monitor.launcher = launcher
        launcher.onCatalogChange = { [weak monitor] in monitor?.refreshModelCatalog(localOnly: true) }
    }
    func shutdown() {
        launcher.cancelLogin()
    }
}

enum SignalTeamCommand: String, CaseIterable, Identifiable {
    case accounts = "accounts.select"
    case models = "models.order"
    case channels = "api.channels"
    case gateway = "gateway.configure"
    case workspace = "workspace.open"
    case quota = "quota.inspect"

    var id: Self { self }
    var title: String {
        switch self {
        case .accounts: return "主账号、账号管理与启动 Codex"
        case .models: return "模型顺序与目录"
        case .channels: return "API 渠道"
        case .gateway: return "API 本地网关"
        case .workspace: return "本地工作区"
        case .quota: return "额度浮窗"
        }
    }
    var requiresOnline: Bool { self == .accounts || self == .channels || self == .gateway }
}

struct SignalLaunchButton: View {
    @ObservedObject var launcher: Launcher
    var offline = false
    var body: some View {
        Button(offline ? "打开离线 Codex" : launcher.launchTitle) {
            if offline { launcher.openOffline() }
            else { launcher.openSelected() }
        }
            .buttonStyle(TeamButton(prominent: true))
            .disabled(launcher.busy)
            .help(offline ? "在终端启动官方 Codex 离线会话，使用独立记录。"
                  : "按所选账号打开 Codex。接入新版 Dora Hub Public 时会重开当前窗口。")
    }
}

struct SignalLaunchNotice: View {
    @ObservedObject var launcher: Launcher
    @Environment(\.signalSkin) private var skin
    var body: some View {
        if launcher.failed && !launcher.status.isEmpty {
            Label(launcher.status, systemImage: "exclamationmark.circle").font(.caption)
                .foregroundStyle(SignalMaterial.warning(for: skin))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SignalTeamPresentation: ViewModifier {
    @Binding var sheet: SignalTeamCommand?
    let online: Bool
    let getRuntime: () -> SignalTeamRuntime
    func body(content: Content) -> some View {
        content.onChange(of: online) { _, allowed in if !allowed, sheet?.requiresOnline == true { sheet = nil } }
        .sheet(item: $sheet) { command in
            let runtime = getRuntime()
            SignalTeamSheet(command: command, runtime: runtime, online: online, dismiss: { sheet = nil })
        }
    }
}

struct SignalTeamSheet: View {
    let command: SignalTeamCommand
    let runtime: SignalTeamRuntime
    let online: Bool
    let dismiss: () -> Void
    @Environment(\.signalSkin) private var skin
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(command.title).font(.headline)
                Spacer()
                if command == .accounts { SignalLaunchButton(launcher: runtime.launcher) }
                Button("完成", action: dismiss).keyboardShortcut(.cancelAction)
            }.padding(10)
            Divider()
            switch command {
            case .accounts:
                TeamLauncherView(launcher: runtime.launcher, monitor: runtime.monitor, gateway: runtime.gateway, accountPanel: true)
            case .models: SignalCatalogPane(monitor: runtime.monitor, online: online)
            case .channels: TeamAPISettingsView(monitor: runtime.monitor)
            case .gateway: TeamGatewayView(monitor: runtime.gateway, channels: runtime.monitor, canEditChannels: online)
            case .workspace: LocalWorkspaceView(launcher: runtime.launcher)
            case .quota: EmptyView()
            }
        }.padding(10).background(SignalMaterial.color(for: skin)).buttonStyle(SoftButton())
    }
}

struct SignalManagementLinks: View {
    let online: Bool
    let open: (SignalTeamCommand) -> Void
    static let items: [(SignalTeamCommand, String, String)] = [
        (.accounts, "账号管理", "person.crop.circle"),
        (.models, "模型排序", "list.number"),
        (.channels, "API 渠道", "point.3.connected.trianglepath.dotted"),
        (.workspace, "本地工作区", "folder")
    ]

    var body: some View {
        ForEach(Self.items, id: \.0) { command, label, icon in
            Button { open(command) } label: {
                Label(label, systemImage: icon)
                    .font(.callout).lineLimit(1).minimumScaleFactor(0.74)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 7).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(command.requiresOnline && !online)
            .accessibilityLabel(command.title)
            .help(command.requiresOnline && !online ? "切换到 Online 或 Hybrid 后打开" : command.title)
        }
    }
}

private struct SignalCatalogPane: View {
    @ObservedObject var monitor: RouteMonitor
    let online: Bool
    @Environment(\.signalSkin) private var skin
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(monitor.modelCatalogRefreshing ? "正在刷新…" : "刷新官方与渠道目录") {
                monitor.refreshModelCatalog(force: true)
            }.padding(.horizontal, 12).disabled(!online || monitor.modelCatalogRefreshing)
            if let problem = monitor.modelCatalogState.issues.first {
                Text(problem).font(.caption).foregroundStyle(SignalMaterial.accent(for: skin) ?? .orange).padding(.horizontal, 16)
            }
            TeamModelOrderView(monitor: monitor)
        }
    }
}
