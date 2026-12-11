import SwiftUI
import AppKit

// The arc ages from the last successful read. A failed read never looks fresh.
struct FreshnessBadge: View {
    var date: Date?
    var busy = false
    var error: String? = nil
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.signalSkin) private var skin
    var body: some View {
        TimelineView(.animation(minimumInterval: busy && !reduceMotion ? 1.0 / 24 : 1)) { timeline in
            let age = date.map { max(0, timeline.date.timeIntervalSince($0)) }
            let stale = error != nil || (age ?? 121) > 120
            let warning = skin == .graphiteCoral ? SignalMaterial.coral : Color.orange
            let refreshing = skin == .graphiteCoral ? SignalMaterial.coral : Color.accentColor
            let tint: Color = stale ? warning : .secondary
            let label = age.map { $0 < 60 ? "\(Int($0))s" : $0 < 3600 ? "\(Int($0 / 60))m" : $0 < 86400 ? "\(Int($0 / 3600))h" : "\(Int($0 / 86400))d" } ?? "—"
            let loginRequired = error == OfficialLoginRequired.message
            HStack(spacing: 4) {
                ZStack {
                    Circle().stroke(tint.opacity(0.16), lineWidth: 1.5)
                    Circle().trim(from: 0, to: busy ? 0.7 : max(0, 1 - (age ?? 60) / 60))
                        .stroke(busy ? refreshing : tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        .rotationEffect(.degrees(busy && !reduceMotion ? timeline.date.timeIntervalSinceReferenceDate * 300 : -90))
                    if stale && !busy { Image(systemName: "exclamationmark").font(.system(size: 7, weight: .bold)).foregroundStyle(tint) }
                }.frame(width: 11, height: 11)
                Text(busy ? "刷新中" : loginRequired ? "需登录" : age == nil ? "—" : label + "前")
                    .font(.system(size: 9).monospacedDigit()).foregroundStyle(tint)
            }
            .help((busy ? "正在刷新\n" : "") + (error.map { $0 + "\n" } ?? "") + (date.map { "上次成功更新：" + $0.formatted(date: .abbreviated, time: .standard) } ?? "尚未取得额度"))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(busy ? "正在刷新" : (error.map { $0 + "，" } ?? (stale ? "额度数据可能过期，" : "")) + (date.map { "更新于 " + $0.formatted(date: .omitted, time: .standard) } ?? "尚未取得额度"))
        }.fixedSize()
    }
}

// One fill layer uses the same remaining fraction for its width and hue.
struct QuotaHealthFill: View, Animatable {
    var remaining: Double

    var animatableData: Double {
        get { remaining }
        set { remaining = newValue }
    }

    var body: some View {
        let hue = 0.35 * min(1, max(0, (remaining - 0.20) / 0.55))
        let highlight = Color(hue: hue, saturation: 0.73, brightness: 0.86)
        let shade = Color(hue: hue, saturation: 0.85, brightness: 0.60)
        GeometryReader { geometry in
            Capsule().fill(Color.primary.opacity(0.09))
                .overlay {
                    Capsule().fill(Color.red.opacity(0.18 * max(0, 1 - remaining / 0.06)))
                }
                .overlay(alignment: .leading) {
                    Capsule().fill(LinearGradient(colors: [highlight, shade], startPoint: .top, endPoint: .bottom))
                        .frame(width: geometry.size.width * min(1, max(0, remaining)))
                }
        }
    }
}

struct CompactQuotaWindow: View {
    var label: String
    var value: QuotaWindow?
    var icon = false
    var showsReset = true
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    var body: some View {
        let text = value.map { String(format: "%.0f%%", $0.remaining) } ?? "—"
        let fraction = value.map { $0.remaining / 100 }
        Group {
            if icon {
                HStack(spacing: 4) {
                    let tint = fraction.map { Color(hue: 0.35 * min(1, max(0, ($0 - 0.20) / 0.55)), saturation: 0.77, brightness: 0.77) } ?? .secondary
                    TeamStatusRing(fraction: fraction, color: tint, size: 32) {
                        Text(text).font(.system(size: 8, weight: .semibold)).monospacedDigit()
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label).font(.system(size: 10)).foregroundStyle(.secondary)
                        reset
                    }
                    Spacer(minLength: 0)
                }
            } else {
                VStack(spacing: 4) {
                    HStack(spacing: 4) {
                        Text(label).foregroundStyle(.secondary)
                        Spacer(minLength: 2)
                        Text(text).fontWeight(.semibold).monospacedDigit().contentTransition(.numericText())
                    }.font(.system(size: 10))
                    Group {
                        if let fraction { QuotaHealthFill(remaining: fraction) }
                        else { Capsule().fill(Color.primary.opacity(0.09)) }
                    }.frame(height: 4)
                    reset
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.55), value: value?.remaining)
        .help(value.map { limit in
            label + "剩余 " + String(format: "%.0f%%", limit.remaining) + (limit.resetsAt.map { "\n重置：" + Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) } ?? "")
        } ?? "官方未提供该窗口额度")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label + (value.map { String(format: "剩余 %.0f%%", $0.remaining) } ?? "额度未知"))
    }

    @ViewBuilder private var reset: some View {
        if showsReset, label == "周", let time = value?.resetsAt { Self.resetLabel(time) }
    }

    static func resetLabel(_ time: Double) -> some View {
        Text(Date(timeIntervalSince1970: time).formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()) + " 周重置")
            .font(.system(size: 8).monospacedDigit()).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct CompactRecoveryBar: View {
    var window: QuotaWindow
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    var body: some View {
        if window.windowDurationMins == 300, window.resetsAt != nil {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                if let clock = window.recovery(now: context.date) {
                    let tint: Color = window.remaining <= 0 ? .orange : .teal
                    VStack(spacing: 4) {
                        HStack(spacing: 4) {
                            Image(systemName: "clock.arrow.circlepath")
                            Text("5h 重置")
                            Spacer(minLength: 4)
                            Text(clock.seconds > 0 ? String(format: "%02d:%02d:%02d", clock.seconds / 3600, clock.seconds % 3600 / 60, clock.seconds % 60) : "到期 · 待刷新")
                                .monospacedDigit().contentTransition(.numericText(countsDown: true))
                        }.font(.system(size: 9)).foregroundStyle(.secondary)
                        GeometryReader { geometry in
                            Capsule().fill(tint.opacity(0.1))
                            Capsule().fill(LinearGradient(colors: [tint.opacity(0.25), tint], startPoint: .leading, endPoint: .trailing))
                                .frame(width: geometry.size.width * clock.progress)
                            if clock.seconds > 0 {
                                Circle().fill(tint).frame(width: 5, height: 5)
                                    .opacity(reduceMotion ? 1 : (Int(context.date.timeIntervalSince1970) % 2 == 0 ? 0.45 : 1))
                                    .position(x: min(geometry.size.width - 2.5, max(2.5, geometry.size.width * clock.progress)), y: 1.5)
                            }
                        }.frame(height: 3)
                    }.animation(reduceMotion ? nil : .linear(duration: 0.9), value: clock.seconds)
                        .help("5 小时窗口恢复时间：" + Date(timeIntervalSince1970: window.resetsAt!).formatted(date: .abbreviated, time: .standard))
                }
            }
        }
    }
}

struct TeamUsagePulse: View {
    var outputStatus: String
    var minute: TeamMinuteUsage?
    var pending: Bool

    var body: some View {
        let usage = minute.map { shortTokens($0.tokens.total) } ?? "—"
        let incomplete = (minute?.unreported ?? 0) > 0
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) { output; Text("·").foregroundStyle(.secondary); amount(usage, incomplete) }
                .fixedSize()
            VStack(alignment: .trailing, spacing: 2) { output; amount(usage, incomplete) }
                .fixedSize()
        }
        .monospacedDigit()
        .help(tooltip)
        .accessibilityElement(children: .combine)
    }

    private var output: some View {
        Text(outputStatus).foregroundStyle(outputStatus.contains("tok/s") ? Color.teal : .secondary)
    }

    private func amount(_ usage: String, _ incomplete: Bool) -> some View {
        HStack(spacing: 3) {
            Text("近60秒 " + usage).foregroundStyle(.secondary)
            if pending { Text("待回传").font(.system(size: 8)).foregroundStyle(Color.teal) }
            if incomplete { Image(systemName: "exclamationmark.circle").foregroundStyle(Color.orange).accessibilityLabel("有请求未报告用量") }
        }
    }

    private var tooltip: String {
        var lines = ["最近 60 秒 · 按回传时间归属实际线路"]
        if let minute {
            lines.append("输入 \(minute.tokens.input.formatted()) · 输出 \(minute.tokens.output.formatted())")
            lines.append("缓存读 \(minute.tokens.cached.formatted()) · 写 \(minute.tokens.cacheWrite.formatted())")
            if minute.unreported > 0 { lines.append("\(minute.unreported) 次请求未报告用量") }
        } else { lines.append("暂无本机用量记录") }
        if pending { lines.append("进行中请求待回传") }
        return lines.joined(separator: "\n")
    }
}

// 紧凑栏先尝试完整并排，宽度不足时给两项读数各留一行。
struct TeamPortraitStatPair<Leading: View, Trailing: View>: View {
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                leading.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
                trailing.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 2) {
                leading
                trailing
            }.fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ResetCardReading: View {
    let count: Int?

    var body: some View {
        Label("重置卡 " + (count?.formatted() ?? "—"), systemImage: "ticket")
            .monospacedDigit()
            .accessibilityLabel(count.map { "可用重置卡 " + $0.formatted() + " 张" } ?? "可用重置卡数量未回传")
    }
}

struct CompactOfficialQuota: View {
    var account: SavedAccount
    var label: String
    var quota: OfficialQuotaSnapshot?
    var error: String?
    var busy: Bool
    var login: Bool
    var running: Bool
    var usage: UsageLedger?
    var profile: OfficialProfileUsage?
    var profileStale: Bool
    var outputStatus: String
    var minute: TeamMinuteUsage?
    var pendingUsage: Bool
    var marker: Color = TeamMarker.mint
    var style = TeamPanelStyle.standard
    var narrow = false
    var resetBusy = false
    var refreshDisabled = false
    var pendingReset = false
    var resetMessage: String? = nil
    var useResetCredit: () -> Void = {}
    var refreshQuota: () -> Void = {}
    @Environment(\.signalSkin) private var skin
    @State private var confirmReset = false
    var body: some View {
        if style != .standard { compactAccount }
        else { expandedAccount }
    }

    private var compactAccount: some View {
        let windows = quota?.limits.windows ?? []
        let five = windows.first { $0.windowDurationMins == 300 }
        let week = windows.first { $0.windowDurationMins == 10080 }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 3) {
                Image(systemName: running ? "bolt.fill" : "person.crop.circle")
                    .foregroundStyle(running ? TeamMarker.orange : .secondary)
                Text(label).fontWeight(.semibold).lineLimit(1)
                if login { Image(systemName: "checkmark.circle.fill").font(.system(size: 8)).foregroundStyle(.blue) }
                Spacer(minLength: 0)
                if let count = quota?.limits.resetCredits?.availableCount {
                    ResetCardReading(count: max(0, count)).font(.system(size: 8))
                }
                FreshnessBadge(date: quota?.at, busy: busy, error: error)
            }.font(.system(size: 9))
            HStack(spacing: 5) {
                compactWindow("5h", five)
                compactWindow("周", week)
                credits
            }
            HStack(spacing: 4) {
                Text((profile.map { "官网 " + shortTokens($0.lifetimeTokens) }) ?? "官网 —")
                Spacer(minLength: 0)
                Text(usage.map { "本机 " + shortTokens($0.totals.total) } ?? "本机 —")
            }.font(.system(size: 8).monospacedDigit()).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                if let time = week?.resetsAt {
                    Text("周重置 " + Self.compactDate(time))
                }
                Spacer(minLength: 0)
                Text(usage.map { $0.requests.formatted() + "次" } ?? "—次")
            }.font(.system(size: 8).monospacedDigit()).foregroundStyle(.secondary)
        }.padding(6).modifier(TeamCard(color: marker, emphasized: running))
            .contextMenu {
                Button(resetBusy ? "重置处理中…" : "使用 1 张重置卡…", systemImage: "ticket") { confirmReset = true }
                    .disabled(resetBusy || (quota?.limits.resetCredits?.availableCount ?? 0) <= 0)
                Button("刷新额度与重置卡", systemImage: "arrow.clockwise", action: refreshQuota).disabled(refreshDisabled)
            }
            .confirmationDialog("为 \(label) 使用重置卡？", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("使用 1 张重置卡", role: .destructive, action: useResetCredit)
                Button("取消", role: .cancel) {}
            } message: { Text("将消耗这个账号的 1 张重置卡，重置官方允许的额度窗口。") }
    }

    private func compactWindow(_ title: String, _ window: QuotaWindow?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 2) {
                Text(title).font(.system(size: 8))
                Spacer(minLength: 0)
                Text(window.map { "\(Int($0.remaining.rounded()))%" } ?? "—")
                    .font(.system(size: 10, weight: .semibold)).monospacedDigit()
            }
            if let window {
                QuotaHealthFill(remaining: window.remaining / 100).frame(height: 3).accessibilityHidden(true)
            }
        }.frame(maxWidth: .infinity)
    }

    private static func compactDate(_ timestamp: Double) -> String {
        Date(timeIntervalSince1970: timestamp).formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
    }

    private var expandedAccount: some View {
        let graphiteAccent = skin == .graphiteCoral ? SignalMaterial.coral : nil
        return VStack(spacing: style == .standard ? 7 : 4) {
            TeamPortraitStatPair {
                HStack(spacing: 4) {
                    Image(systemName: running ? "bolt.fill" : "person.crop.circle")
                        .foregroundStyle(running ? (graphiteAccent ?? TeamMarker.orange) : .secondary)
                    Text(label).fontWeight(.medium).fixedSize(horizontal: false, vertical: true).help(login ? "主账号" : account.name)
                    if login { Image(systemName: "checkmark.circle.fill").font(.system(size: 9)).foregroundStyle(graphiteAccent ?? .blue).help("当前窗口登录账号") }
                }
            } trailing: {
                HStack(spacing: 5) {
                    if let count = quota?.limits.resetCredits?.availableCount {
                        ResetCardReading(count: max(0, count))
                            .font(.system(size: 10)).foregroundStyle(resetBusy ? (graphiteAccent ?? .orange) : .secondary)
                            .help(resetBusy ? "正在处理重置请求" : "可用重置卡，右键选择是否使用")
                    }
                    FreshnessBadge(date: quota?.at, busy: busy, error: error)
                }
            }.font(.system(size: 11))
            if narrow && style == .icon {
                VStack(spacing: 4) {
                    if let five = quota?.limits.windows.first(where: { $0.windowDurationMins == 300 }) {
                        CompactQuotaWindow(label: "5h", value: five, icon: true)
                    }
                    HStack {
                        CompactQuotaWindow(label: "周", value: quota?.limits.windows.first { $0.windowDurationMins == 10080 }, icon: true)
                        credits
                    }
                }
            } else {
                HStack(alignment: .top, spacing: style == .standard ? 12 : 6) {
                    if let five = quota?.limits.windows.first(where: { $0.windowDurationMins == 300 }) {
                        CompactQuotaWindow(label: "5h", value: five, icon: style == .icon)
                    }
                    CompactQuotaWindow(label: "周", value: quota?.limits.windows.first { $0.windowDurationMins == 10080 }, icon: style == .icon, showsReset: !narrow)
                    credits
                }
                if narrow, let time = quota?.limits.windows.first(where: { $0.windowDurationMins == 10080 })?.resetsAt {
                    CompactQuotaWindow.resetLabel(time)
                }
            }
            if let five = quota?.limits.windows.first(where: { $0.windowDurationMins == 300 }) {
                CompactRecoveryBar(window: five)
            }
            TeamPortraitStatPair {
                Label(profile.map { (profileStale ? "官网上次 " : "官网累计 ") + shortTokens($0.lifetimeTokens) } ?? "官网累计 —",
                      systemImage: "person.text.rectangle")
                    .labelStyle(TeamPortraitReadingLabel())
                    .help(profile.map { $0.lifetimeTokens.formatted() + " Tokens · " + $0.at.formatted(date: .abbreviated, time: .shortened) }
                          ?? (profileStale ? "暂未读到官方个人资料用量" : "等待官方个人资料用量"))
            } trailing: {
                TeamUsagePulse(outputStatus: outputStatus, minute: minute, pending: pendingUsage)
            }.font(.system(size: 10)).monospacedDigit()
            TeamPortraitStatPair {
                Label(usage.map { "本机累计 " + shortTokens($0.totals.total) } ?? "本机暂无 Token 记录", systemImage: "sum")
                    .labelStyle(TeamPortraitReadingLabel())
            } trailing: {
                if let usage { Text("本机 · " + usage.requests.formatted() + " 次").foregroundStyle(.secondary) }
            }.font(.system(size: 10)).monospacedDigit()
                .help(usage.map { $0.totals.total.formatted() + " Tokens · 按该账号本机账本统计" } ?? "仅统计官方响应返回的用量")
            if let resetMessage { Text(resetMessage).font(.caption2).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
        }.padding(style == .standard ? 10 : 7).modifier(TeamCard(color: marker, emphasized: running))
            .contextMenu {
                Button(resetBusy ? "重置处理中…" : pendingReset ? "重试上次重置…" : "使用 1 张重置卡…", systemImage: "ticket") { confirmReset = true }
                    .disabled(resetBusy || (!pendingReset && (quota?.limits.resetCredits?.availableCount ?? 0) <= 0))
                Button("刷新额度与重置卡", systemImage: "arrow.clockwise", action: refreshQuota).disabled(resetBusy || refreshDisabled)
            }
            .confirmationDialog("为 \(label) 使用重置卡？", isPresented: $confirmReset, titleVisibility: .visible) {
                Button("使用 1 张重置卡", role: .destructive, action: useResetCredit)
                Button("取消", role: .cancel) {}
            } message: {
                Text("将消耗这个账号的 1 张重置卡，重置官方允许的额度窗口。")
            }
    }

    @ViewBuilder private var credits: some View {
        if let credits = quota?.limits.credits, credits.hasCredits {
            Label(credits.unlimited ? "∞" : credits.balance.flatMap(Double.init).map { $0.formatted(.number.precision(.fractionLength(0))) } ?? "—", systemImage: "sparkles")
                .font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                .help("官方积分：" + (credits.unlimited ? "不限额" : credits.balance ?? "未知"))
        }
    }
}

private struct TeamPortraitReadingLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon.foregroundStyle(.teal); configuration.title }
    }

}

struct TeamQuotaPanel: View {
    @ObservedObject var monitor: RouteMonitor
    @ObservedObject var launcher: Launcher
    @Environment(\.teamSkin) private var skin
    @State private var firstCardHeights: [TeamPane: CGFloat] = [:]
    @State private var showAccounts = false
    @State private var receiptPresentation: TeamReceiptPresentation?
    @State private var showResets = false
    @State private var showAPISettings = false
    @State private var showAPIQuotas = false
    @State private var selectedModel: TeamModelTotal?
    @State private var modelSource = "全部"
    @State private var sortByCost = false
    @State private var showMachinePopover = false

    private var modelRows: [TeamModelTotal] {
        let rows = modelSource == "官方" ? monitor.officialModelTotals : modelSource == "全部" ? monitor.modelTotals
            : monitor.apiModelTotals[modelSource] ?? []
        if sortByCost { return rows.sorted { ($0.estimatedUSD ?? -1) > ($1.estimatedUSD ?? -1) } }
        return rows
    }

    var body: some View {
        Group {
            if monitor.panelDock {
                dockStrip
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 5) {
                        let title = monitor.apiQuotaChannels.isEmpty ? "官方账号额度" : "账号与 API 额度"
                        ViewThatFits(in: .horizontal) {
                            Label(title, systemImage: "person.2").fixedSize()
                            Text("账号额度").fixedSize()
                        }.font(.system(.subheadline, design: skin.headingDesign).bold())
                            .help(title).accessibilityLabel(title)
                        TeamPaneToggle(pane: .quota, shown: monitor.visibility(.quota))
                        Spacer(minLength: 0)
                        controls
                    }
                    HStack(spacing: 4) {
                        if skin == .marker {
                            ViewThatFits(in: .horizontal) {
                                TeamSwatches().fixedSize()
                                Color.clear.frame(width: 0, height: 4)
                            }
                            Spacer(minLength: 0)
                        }
                        TeamPerformanceStrip(monitor: monitor.performance, open: { showMachinePopover.toggle() })
                            .popover(isPresented: $showMachinePopover) { machinePopover }
                        Spacer(minLength: 0)
                        if !monitor.hiddenPanes.contains(.quota), !monitor.apiQuotaChannels.isEmpty {
                            Button("API 额度 \(monitor.apiQuotaChannels.count)") { showAPIQuotas.toggle() }
                                .font(.caption).buttonStyle(.link)
                                .popover(isPresented: $showAPIQuotas) {
                                    TeamAPIQuotaOverview(monitor: monitor)
                                }
                        }
                    }
                    GeometryReader { geometry in portraitPanes(size: geometry.size) }
                }.padding(.horizontal, 13).padding(.bottom, 10).padding(.top, 26)
            }
        }.background(TeamPaper())
            .onChange(of: monitor.accounts.first?.id) { _, _ in firstCardHeights[.quota] = nil }
            .onChange(of: monitor.apiQuotaChannels.map(\.id)) { _, ids in
                if !["全部", "官方"].contains(modelSource), !ids.contains(modelSource) { modelSource = "全部" }
            }
            .onChange(of: showMachinePopover) { _, shown in monitor.showPerformancePopover(shown) }
            .sheet(isPresented: $showAccounts) { OfficialAccountsView(launcher: launcher) }
            .sheet(item: $receiptPresentation) { sheet in TeamRouteInspector(monitor: monitor, initial: sheet.event) }
            .sheet(isPresented: $showResets) { TeamResetTimeline(monitor: monitor) }
            .sheet(isPresented: $showAPISettings) { TeamAPISettingsView(monitor: monitor) }
            .sheet(item: $selectedModel) { model in
                TeamModelCard(model: model, official: monitor.officialModelTotals.first { $0.id == model.id },
                              juapi: monitor.juapiModelTotals.first { $0.id == model.id }, receipts: monitor.receipts)
            }
    }

    @ViewBuilder private func portraitPanes(size: CGSize) -> some View {
        let style = monitor.panelStyle
        let narrow = size.width < 300
        let machineColumns = style.performanceColumns(width: size.width)
        let columns = TeamPanelSplit.modelColumns(width: size.width)
        let modelCount = modelRows.count
        let rows = (modelCount + columns - 1) / columns
        let machineHeight = TeamPerformanceBoard.height(columns: machineColumns, style: style)
        let dividerHeight = min(17, max(9, (size.height - 280) / 28 + 9))
        let reviewHeight = TeamEmbeddedWestworld.preferredHeight(width: size.width) + 27
        let minimums = paneMinimums(size: size, machineHeight: machineHeight, reviewHeight: reviewHeight, modelCount: modelCount)
        let split = TeamPanelSplit(height: size.height, performanceHeight: machineHeight, reviewHeight: reviewHeight,
                                   quotaHeight: quotaCardsHeight(size.width),
                                   routeHeight: CGFloat(min(8, TeamRouteGroup.make(monitor.lanes).count)) * TeamRouteGraphLayout(size: size, count: monitor.lanes.count, offset: 0).preferredRow + 62,
                                   modelHeight: max(65, min(154, 22 + CGFloat(rows) * 43)), saved: monitor.panelPreferences,
                                   readingMinimums: minimums, dividerHeight: dividerHeight)
        let panes = VStack(spacing: 0) {
            if !monitor.hiddenPanes.contains(.quota) { quotaCards(width: size.width).frame(height: split[.quota], alignment: .topLeading) }
            divider(after: .quota, split: split)
            TeamRouteFlow(lanes: monitor.lanes, accounts: monitor.accounts,
                accountLabels: Dictionary(uniqueKeysWithValues: monitor.accounts.enumerated().map { index, account in
                    (account.id, monitor.accountLabel(account, index: index))
                }), conversationNumbers: monitor.visibleConversationNumbers, narrow: narrow, shown: monitor.visibility(.route), select: { event in
                    receiptPresentation = TeamReceiptPresentation(event: event)
                })
                .padding(.top, 3).frame(height: split[.route], alignment: .topLeading)
            divider(after: .route, split: split)
            TeamPerformanceBoard(monitor: monitor.performance, columns: machineColumns,
                                 sectionHeight: split[.performance], shown: monitor.visibility(.performance), style: style)
                .id(machineColumns).frame(height: split[.performance], alignment: .topLeading).clipped()
            divider(after: .performance, split: split)
            DoraCallBoard(monitor: monitor.performance, shown: monitor.visibility(.calls), style: style)
                .frame(height: split[.calls], alignment: .topLeading)
            divider(after: .calls, split: split)
            reviewPane(width: size.width, height: split[.review])
            divider(after: .review, split: split)
            modelBreakdown(columns: columns, narrow: narrow).frame(height: split[.models], alignment: .topLeading)
        }.coordinateSpace(name: "team-panel-split")
        ScrollView(.vertical) {
            panes.frame(height: split.contentHeight)
        }.scrollIndicators(split.contentHeight > size.height + 0.5 ? .automatic : .hidden)
            .accessibilityLabel("浮窗分区")
            .onPreferenceChange(TeamFirstCardHeights.self) { values in
            for (pane, height) in values where height > 0 && abs((firstCardHeights[pane] ?? 0) - height) > 1 {
                firstCardHeights[pane] = height
            }
        }
    }

    private func paneMinimums(size: CGSize, machineHeight: CGFloat, reviewHeight: CGFloat, modelCount: Int) -> [TeamPane: CGFloat] {
        let compact = monitor.panelStyle != .standard
        let firstCard = firstCardHeights[.quota]
        let baseQuota: CGFloat = monitor.accounts.isEmpty ? 65 : (firstCard ?? 120) + 8
        let quota = compact ? min(quotaCardsHeight(size.width), max(baseQuota, size.height * 0.77)) : baseQuota
        let routeRows = min(4, TeamRouteGroup.make(monitor.lanes).count)
        let routeMin: CGFloat = routeRows == 0 ? 42 : 24 + CGFloat(routeRows) * (size.width < 300 ? 30 : 25)
        return [
            .quota: quota,
            .route: routeMin,
            .performance: machineHeight,
            .calls: DoraCallBoard.height(style: monitor.panelStyle),
            .review: reviewHeight,
            .models: modelCount == 0 ? 54 : (firstCardHeights[.models] ?? 39) + 33
        ]
    }

    var dockStrip: some View {
        TeamDockStrip(monitor: monitor, numbers: monitor.dockReadings, accountCard: { account, index in
            officialCard(account, index: index)
        }, openMachine: { showMachinePopover.toggle() },
           openRoutes: { receiptPresentation = TeamReceiptPresentation(event: monitor.lanes.first(where: \.running)?.event) },
           openResets: { showResets = true })
            .popover(isPresented: $showMachinePopover, arrowEdge: .top) { machinePopover }
    }

    var machinePopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            TeamPerformanceBoard(monitor: monitor.performance, columns: monitor.panelStyle.performanceColumns(width: 300), style: monitor.panelStyle)
            DoraCallBoard(monitor: monitor.performance, style: monitor.panelStyle)
        }.padding(10).frame(width: 320).background(TeamPaper())
    }

    @ViewBuilder private func divider(after pane: TeamPane, split: TeamPanelSplit) -> some View {
        if let next = split.next(after: pane) {
            TeamPanelDivider(height: split.dividerHeight, label: "调整\(pane.title)与\(next.title)高度", position: split.position(after: pane),
                             share: Double(split[pane] / max(1, split.available)), resize: { position in
                if let sizes = split.resized(after: pane, position: position) { monitor.paneShares = sizes }
            }, save: monitor.savePreferences, reset: monitor.resetPanelSizing)
        } else {
            Divider().frame(height: split.dividerHeight).accessibilityHidden(true)
        }
    }

    private func reviewPane(width: CGFloat, height: CGFloat) -> some View {
        VStack(spacing: 3) {
            HStack(spacing: 5) {
                Label("迷你 Westworld", systemImage: "waveform.path")
                    .font(.system(size: 10, weight: .semibold))
                TeamPaneToggle(pane: .review, shown: monitor.visibility(.review))
                Spacer(minLength: 0)
                if monitor.visibility(.review).wrappedValue {
                    Button(action: monitor.showWestworld) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 26, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("打开 Westworld 放大窗口")
                    .help("放大 Westworld")
                }
            }.frame(height: 24)
            if monitor.visibility(.review).wrappedValue {
                TeamEmbeddedWestworld(monitor: monitor, width: width, height: max(0, height - 27))
            }
        }.frame(height: height, alignment: .topLeading)
            .accessibilityElement(children: .contain)
    }

    func modelBreakdown(columns: Int, narrow: Bool) -> some View {
        let shown = !monitor.hiddenPanes.contains(.models)
        let heading = HStack(spacing: 4) {
            Label(narrow ? "模型 Token" : "各模型累计 Token", systemImage: "chart.bar.xaxis")
                .font(.system(.caption, design: skin.headingDesign).bold()).fixedSize()
                .accessibilityLabel("各模型累计 Token")
            TeamPaneToggle(pane: .models, shown: monitor.visibility(.models))
        }
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                heading
                Spacer(minLength: 0)
                if shown { modelControls(narrow: narrow) }
            }
            if shown, modelRows.isEmpty {
                Text("暂无可归属到模型的用量").font(.caption2).foregroundStyle(.secondary)
            } else if shown {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 8), count: columns), spacing: 5) {
                        ForEach(modelRows) { model in
                            Button { selectedModel = model } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 3) {
                                    if monitor.panelStyle == .icon { Image(systemName: "cpu").foregroundStyle(.teal) }
                                    Text(model.name).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                                }
                                TeamPortraitStatPair {
                                    Text(shortTokens(model.tokens)).foregroundStyle(.secondary)
                                } trailing: {
                                    Text(model.estimatedUSD.map {
                                        "≈ " + $0.formatted(.currency(code: "USD").locale(Locale(identifier: "en_US")))
                                    } ?? "—").foregroundStyle(model.estimatedUSD == nil ? Color.secondary : skin.blue)
                                }.monospacedDigit()
                            }.font(.system(size: 10))
                                .padding(.horizontal, 6).padding(.vertical, 4)
                                .modifier(TeamCard(color: skin.blue))
                                .help(model.name + " · " + model.tokens.formatted() + " Tokens · " + (model.estimatedUSD == nil
                                      ? "缺少公开单价或所需用量明细"
                                      : "标准短上下文参考价，含输入、缓存读取与输出，已记录的缓存写入按 30 分钟估算"))
                                .accessibilityElement(children: .combine)
                            }.buttonStyle(.plain)
                                .teamMeasureFirstCard(narrow && model.id == modelRows.first?.id ? .models : nil)
                        }
                    }
                }.scrollIndicators(.automatic)
            }
        }.padding(.top, 2).frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func modelControls(narrow: Bool) -> some View {
        HStack(spacing: 5) {
            Menu {
                Picker("统计范围", selection: $modelSource) {
                    Text("全部").tag("全部")
                    Text("官方").tag("官方")
                    ForEach(monitor.apiQuotaChannels) { channel in Text(channel.name).tag(channel.id) }
                }
                Toggle("按美元排序", isOn: $sortByCost)
            } label: {
                Text(monitor.apiQuotaChannels.first { $0.id == modelSource }?.name ?? modelSource)
                    .font(.caption2).lineLimit(1).truncationMode(.middle)
            }.frame(maxWidth: 125)
            Text(narrow ? "USD" : "等价 API · USD").font(.caption2).foregroundStyle(.secondary).fixedSize()
                .accessibilityLabel("等价 API 费用，美元")
                .help("本机记录 · 跨账号合计 · OpenAI 标准短上下文单价估算")
        }
    }

    func officialCard(_ account: SavedAccount, index: Int, narrow: Bool = false) -> some View {
        CompactOfficialQuota(account: account,
            label: monitor.accountLabel(account, index: index),
            quota: monitor.quotas[account.id], error: monitor.quotaErrors[account.id],
            busy: monitor.refreshingAccount == account.id, login: monitor.loginAccountID == account.id,
            running: monitor.runningAccounts.contains(account.id), usage: monitor.accountUsage[account.id],
            profile: monitor.profileUsage[account.id], profileStale: monitor.profileErrors.contains(account.id),
            outputStatus: monitor.routeStatus(account: account.id), minute: monitor.minuteUsage[account.id],
            pendingUsage: monitor.waitingForUsage(account.id), marker: skin.accountColor(index), style: monitor.panelStyle, narrow: narrow,
            resetBusy: monitor.resettingAccounts.contains(account.id), refreshDisabled: monitor.refreshing,
            pendingReset: FileManager.default.fileExists(atPath: monitor.root.appendingPathComponent("switcher/reset-attempt-" + account.id + ".json").path),
            resetMessage: monitor.resetMessages[account.id],
            useResetCredit: { monitor.useResetCredit(account) }, refreshQuota: { monitor.refreshQuota(account) })
    }

    func quotaCards(width: CGFloat) -> some View {
        // 列数取自可用宽度；每列仍允许随系统滚动条缩窄。
        let compact = monitor.panelStyle != .standard
        let accountColumns = quotaColumns(width)
        let gap = min(9, max(4, (width - 230) / 50 + 4))
        let accountWidth = (width - CGFloat(accountColumns - 1) * gap) / CGFloat(accountColumns)
        return ScrollView {
            if monitor.accounts.isEmpty {
                Text("从 Dora Hub Public 添加官方账号。").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: gap), count: accountColumns), spacing: gap) {
                ForEach(Array(monitor.accounts.enumerated()), id: \.element.id) { index, account in
                    officialCard(account, index: index, narrow: accountWidth < 270)
                        .teamMeasureFirstCard(index == 0 ? .quota : nil)
                }
            }
            if !monitor.apiQuotaChannels.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Label("API 渠道", systemImage: "link").font(.caption.weight(.semibold))
                        .padding(.top, 4).accessibilityAddTraits(.isHeader)
                    TeamAPIQuotaList(monitor: monitor, compactColumns: compact ? TeamAPIQuotaList.columns(width) : nil)
                }
            }
        }.scrollIndicators(.automatic)
    }

    func quotaCardsHeight(_ width: CGFloat) -> CGFloat {
        let style = monitor.panelStyle
        let columns = quotaColumns(width)
        let rows = (monitor.accounts.count + columns - 1) / columns
        if style != .standard {
            let apiHeight = TeamAPIQuotaList.compactHeight(count: monitor.apiQuotaChannels.count, width: width)
            let officialHeight = rows == 0 ? 22 : CGFloat(rows) * ((firstCardHeights[.quota] ?? 110) + 9)
            return max(58, officialHeight + apiHeight + 8)
        }
        let apiHeight: CGFloat = monitor.apiQuotaChannels.isEmpty ? 0 : 22 + monitor.apiQuotaChannels.reduce(0) { height, channel in
            let periods = monitor.apiQuotaSnapshots[channel.id]?.lines.count ?? 0
            return height + 56 + CGFloat(periods) * 44
        }
        let hasFiveHour = monitor.quotas.values.contains { $0.limits.windows.contains { $0.windowDurationMins == 300 } }
        let rowHeight: CGFloat = style == .standard ? (hasFiveHour ? 142 : 115) : (hasFiveHour ? 123 : 98)
        return max(58, CGFloat(rows) * rowHeight + apiHeight)
    }

    private func quotaColumns(_ width: CGFloat) -> Int {
        if monitor.panelStyle != .standard { return TeamAPIQuotaList.columns(width) }
        return max(1, Int((width + 8) / (monitor.panelStyle.cardWidth + 8)))
    }

    var controls: some View {
        ViewThatFits(in: .horizontal) {
            fullControls.fixedSize()
            HStack(spacing: 6) {
                styleMenu
                Menu {
                    Button("Auto 账号顺序…") { showAccounts = true }
                    Button("路由回放…") { receiptPresentation = TeamReceiptPresentation(event: nil) }
                    Button("额度重置时间轴…") { showResets = true }
                    Button("API 渠道设置…") { showAPISettings = true }
                    Button("刷新额度与余额", action: monitor.refresh).disabled(monitor.refreshing)
                    Button(monitor.panelPinned ? "取消置顶" : "置顶", action: monitor.togglePin)
                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("更多工具") }
                    .menuIndicator(.hidden)
                Button(action: monitor.toggleDock) { Image(systemName: "dock.rectangle") }.help("底部横条")
            }.fixedSize()
        }.buttonStyle(.plain).font(.system(size: 11))
    }

    private var fullControls: some View {
        HStack(spacing: 7) {
            Button { showAccounts = true } label: { Image(systemName: "list.number") }.help("Auto 账号顺序")
            Button { receiptPresentation = TeamReceiptPresentation(event: nil) } label: { Image(systemName: "clock.arrow.circlepath") }.help("路由回放")
            Button { showResets = true } label: { Image(systemName: "calendar.badge.clock") }.help("额度重置时间轴")
            Button { showAPISettings = true } label: { Image(systemName: "slider.horizontal.3") }.help("API 渠道设置")
            styleMenu
            Button(action: monitor.refresh) { Image(systemName: "arrow.clockwise") }
                .disabled(monitor.refreshing).help("刷新额度与余额").accessibilityLabel("刷新额度与余额")
            Button(action: monitor.togglePin) { Image(systemName: monitor.panelPinned ? "pin.fill" : "pin.slash") }.help(monitor.panelPinned ? "取消置顶" : "置顶")
            Button(action: monitor.toggleDock) { Image(systemName: monitor.panelDock ? "rectangle.portrait" : "dock.rectangle") }.help(monitor.panelDock ? "切回浮窗" : "底部横条")
        }
    }

    private var styleMenu: some View {
        Menu {
            ForEach(TeamPanelStyle.allCases, id: \.self) { style in
                Button {
                    monitor.panelStyle = style
                    monitor.savePreferences()
                } label: {
                    if style == monitor.panelStyle { Label(style.title, systemImage: "checkmark") }
                    else { Text(style.title) }
                }
            }
        } label: {
            Image(systemName: "circle.grid.2x2").accessibilityLabel("浮窗样式")
        }.menuIndicator(.hidden).help("浮窗样式 · " + monitor.panelStyle.title)
    }
}

private struct TeamFirstCardHeights: PreferenceKey {
    static let defaultValue: [TeamPane: CGFloat] = [:]
    static func reduce(value: inout [TeamPane: CGFloat], nextValue: () -> [TeamPane: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: max)
    }
}

private extension View {
    func teamMeasureFirstCard(_ pane: TeamPane?) -> some View {
        background {
            if let pane {
                GeometryReader { geometry in
                    Color.clear.preference(key: TeamFirstCardHeights.self, value: [pane: ceil(geometry.size.height)])
                }
            }
        }
    }
}

struct TeamPaneToggle: View {
    let pane: TeamPane
    @Binding var shown: Bool
    @Environment(\.teamSkin) private var skin

    private var tint: Color {
        switch skin {
        case .blackOrange: SignalMaterial.orange
        case .graphiteCoral: SignalMaterial.coral
        case .instrument: .accentColor
        default: TeamMarker.mint
        }
    }

    var body: some View {
        Toggle("显示" + pane.title, isOn: $shown)
            .toggleStyle(.switch).controlSize(.mini).labelsHidden().fixedSize()
            .tint(tint)
            .help((shown ? "隐藏" : "显示") + pane.title)
    }
}

private struct TeamPanelDivider: View {
    let height: CGFloat
    let label: String
    let position: CGFloat
    let share: Double
    let resize: (CGFloat) -> Void
    let save: () -> Void
    let reset: () -> Void
    @Environment(\.teamSkin) private var skin
    @State private var origin: CGFloat?
    @State private var hovering = false

    var body: some View {
        let active = hovering || origin != nil
        let grip: Color = switch skin {
        case .graphiteCoral: SignalMaterial.coral.opacity(active ? 0.42 : 0.16)
        case .blackOrange: SignalMaterial.orange.opacity(active ? 0.52 : 0.21)
        default: active ? TeamMarker.yellow.opacity(0.6) : TeamMarker.orange.opacity(0.24)
        }
        ZStack {
            Rectangle().fill(Color.primary.opacity(active ? 0.28 : 0.12)).frame(height: 1)
            if skin == .instrument {
                RoundedRectangle(cornerRadius: 1).fill((active ? skin.blue : TeamInstrumentTheme.quiet).opacity(0.54))
                    .frame(width: 31, height: 2)
                    .shadow(color: TeamInstrumentTheme.face, radius: 0, x: 0, y: 1)
            } else {
                HStack(spacing: 3) {
                    ForEach(0..<3) { _ in Capsule().fill(Color.primary.opacity(active ? 0.60 : 0.34)).frame(width: 5, height: 2.5) }
                }.padding(.horizontal, 8).padding(.vertical, 3)
                    .background(grip, in: Capsule())
            }
        }.frame(height: height)
            .contentShape(Rectangle())
            .onHover { inside in hovering = inside; if inside { NSCursor.resizeUpDown.set() } else if origin == nil { NSCursor.arrow.set() } }
            .highPriorityGesture(DragGesture(minimumDistance: 3, coordinateSpace: .named("team-panel-split"))
                .onChanged { value in
                    if origin == nil { origin = position }
                    resize((origin ?? position) + value.translation.height)
                }
                .onEnded { _ in
                    origin = nil
                    save()
                    if !hovering { NSCursor.arrow.set() }
                })
            .simultaneousGesture(TapGesture(count: 2).onEnded { reset() })
            .help("上下拖动调整两区高度 · 双击恢复默认")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue("\(Int(share * 100))%")
            .accessibilityAction(named: Text("恢复默认比例"), reset)
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: resize(position + 24)
                case .decrement: resize(position - 24)
                @unknown default: return
                }
                save()
            }
    }
}
