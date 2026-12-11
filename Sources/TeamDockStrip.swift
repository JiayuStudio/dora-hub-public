import SwiftUI

enum TeamDockField: String, CaseIterable, Identifiable {
    case allRate, projectRate, weeklyReset, sinceReset, accounts, balance, routing, nextReset
    var id: String { rawValue }
    var title: String {
        switch self {
        case .allRate: return "全部 Token/分钟"
        case .projectRate: return "项目 Token/分钟"
        case .weeklyReset: return "周额度重置倒计时"
        case .sinceReset: return "本周重置至今 Token"
        case .accounts: return "账号额度"
        case .balance: return "API 额度"
        case .routing: return "运行中的任务"
        case .nextReset: return "下次额度重置时间"
        }
    }
}

enum TeamDockFormat {
    static let locale = Locale(identifier: "en_US")
    static func grouped(_ value: Int64) -> String {
        value.formatted(.number.grouping(.automatic).locale(locale))
    }

    static func short(_ value: Int64) -> String {
        guard value >= 10_000 else { return grouped(value) }
        let scales: [(Double, String)] = [(1e18, "E"), (1e15, "P"), (1e12, "T"), (1e9, "B"), (1e6, "M"), (1e3, "K")]
        for (scale, suffix) in scales where Double(value) >= scale - scale / 20_000 {
            let number = Double(value) / scale
            return number.formatted(.number.precision(.fractionLength(0...1)).grouping(.automatic).locale(locale)) + suffix
        }
        return grouped(value)
    }

    static func countdown(_ end: Date?, now: Date, short: Bool) -> String {
        guard let end else { return "—" }
        let seconds = max(0, Int(ceil(end.timeIntervalSince(now))))
        guard seconds > 0 else { return "待刷新" }
        let days = seconds / 86_400, hours = seconds % 86_400 / 3_600, minutes = seconds % 3_600 / 60
        if short && days > 0 { return String(format: "%dd %02dh", days, hours) }
        let clock = String(format: "%02d:%02d:%02d", hours, minutes, seconds % 60)
        return days > 0 ? "\(days)天 " + clock : clock
    }
}

private struct DockValue: Identifiable {
    let field: TeamDockField
    let label: String
    let shortLabel: String
    let value: String
    let condensed: String
    let help: String
    var id: TeamDockField { field }
}

// 按账号区的宽度预算选取完整读数，短账号把剩余空间还给统计栏。
private struct DockAccountLayout: Layout {
    let widthLimit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(.init(width: widthLimit, height: proposal.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: .init(width: widthLimit, height: bounds.height))
    }
}

struct TeamDockStrip<AccountCard: View>: View {
    @ObservedObject var monitor: RouteMonitor
    let numbers: TeamDockReadings
    @ViewBuilder var accountCard: (SavedAccount, Int) -> AccountCard
    let openMachine: () -> Void
    let openRoutes: () -> Void
    let openResets: () -> Void
    @Environment(\.teamSkin) private var skin
    @State private var settingsShown = false
    @State private var dockAccount: String?
    private func shown(_ field: TeamDockField) -> Bool { monitor.dockFields.contains(field.rawValue) }

    var body: some View {
        GeometryReader { geo in
            let medium = (600..<880).contains(geo.size.width)
            HStack(spacing: medium ? 4 : 7) {
                SignalStripGrip()
                Button(action: monitor.toggleDock) { Image(systemName: "rectangle.portrait") }
                    .accessibilityLabel("切回竖向浮窗").help("切回竖向浮窗")
                Button { settingsShown.toggle() } label: { Image(systemName: "slider.horizontal.3") }
                    .accessibilityLabel("自定义横条").help("自定义横条和查看完整读数")
                    .popover(isPresented: $settingsShown, arrowEdge: .top) { settings }
                if geo.size.width >= 600 {
                    Button(action: monitor.togglePin) { Image(systemName: monitor.panelPinned ? "pin.fill" : "pin.slash") }
                        .accessibilityLabel("切换置顶").help("切换置顶")
                    Button(action: openMachine) {
                        ViewThatFits(in: .horizontal) {
                            if !medium { Label("本机", systemImage: "gauge.with.dots.needle.50percent").fixedSize() }
                            Image(systemName: "gauge.with.dots.needle.50percent")
                        }
                    }.accessibilityLabel("本机性能与服务调用").help("本机性能与服务调用")
                }
                let hasContext = (shown(.accounts) && !monitor.accounts.isEmpty) || (shown(.balance) && !monitor.apiQuotaChannels.isEmpty)
                if hasContext && geo.size.width >= 600 {
                    let budget = geo.size.width * (medium ? 0.36 : 0.37)
                    DockAccountLayout(widthLimit: budget) {
                        ViewThatFits(in: .horizontal) {
                            accountItems(bars: !medium)
                            if !medium { accountItems(bars: false) }
                            HStack(spacing: 4) {
                                if shown(.accounts), !monitor.accounts.isEmpty { accountSummary }
                                if shown(.balance), !monitor.apiQuotaChannels.isEmpty { apiQuotaButton }
                            }.fixedSize()
                            accountSummary
                        }
                    }
                }
                metricBand
                Spacer(minLength: 0)
                if geo.size.width >= 600 {
                    trailingItems(compact: geo.size.width < 880)
                } else {
                    Menu {
                        accountMenu
                        if shown(.routing) {
                            let active = monitor.lanes.filter(\.running)
                            Button(active.first.map { "\(active.count) 任务 · " + monitor.accountLabel($0.event) + " · " + teamDisplayModel($0.event.model) } ?? "路由回放 · 空闲", action: openRoutes)
                        }
                        if shown(.nextReset) {
                            Button("下次重置　" + (nextReset?.formatted(date: .abbreviated, time: .shortened) ?? "—"), action: openResets)
                        }
                        Button("本机性能与服务调用", action: openMachine)
                        Button(monitor.panelPinned ? "取消置顶" : "置顶", action: monitor.togglePin)
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuIndicator(.hidden).fixedSize().accessibilityLabel("账号与任务详情")
                }
            }.padding(.horizontal, geo.size.width < 600 ? 5 : 9)
                .font(.system(size: 10)).buttonStyle(.plain).frame(height: geo.size.height)
        }
        .popover(item: detailAccount, arrowEdge: .top) { detail in
            if detail.id == "api-quotas" {
                TeamAPIQuotaOverview(monitor: monitor)
            } else if let channel = monitor.apiQuotaChannels.first(where: { $0.id == detail.id }) {
                TeamAPIQuotaDetail(monitor: monitor, channel: channel)
            } else if let index = monitor.accounts.firstIndex(where: { $0.id == detail.id }) {
                accountCard(monitor.accounts[index], index).padding(9).frame(width: 315).background(TeamPaper())
            }
        }
    }

    private struct Detail: Identifiable { let id: String }
    private var detailAccount: Binding<Detail?> {
        Binding(get: { dockAccount.map { Detail(id: $0) } }, set: { dockAccount = $0?.id })
    }

    private var metricBand: some View {
        TimelineView(.periodic(from: .now, by: shown(.weeklyReset) ? 1 : 60)) { tick in
            let items = readings(now: tick.date).filter { shown($0.field) }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    ForEach(items) { item in inlineReading(item) }
                }.fixedSize()
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    ForEach(items) { item in inlineReading(item, compact: true) }
                }.fixedSize()
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 1) {
                    ForEach(Array(stride(from: 0, to: items.count, by: 2)), id: \.self) { first in
                        GridRow {
                            inlineReading(items[first], compact: true)
                            if first + 1 < items.count { inlineReading(items[first + 1], compact: true) }
                        }
                    }
                }.fixedSize()
            }
        }.layoutPriority(1)
    }

    private func inlineReading(_ item: DockValue, compact: Bool = false) -> some View {
        let rate = item.field == .allRate || item.field == .projectRate
        let reading = compact ? item.condensed : item.value + (rate ? " T/m" : "")
        return HStack(alignment: .firstTextBaseline, spacing: 3) {
            Text(compact ? item.shortLabel : item.label).fontWeight(.medium)
            Text(reading).monospacedDigit()
        }.lineLimit(1).fixedSize().help(item.help)
            .accessibilityElement(children: .ignore).accessibilityLabel(item.help)
    }

    private func readings(now: Date) -> [DockValue] {
        func amount(_ field: TeamDockField, _ label: String, _ tag: String, _ value: Int64?, rate: Bool, note: String) -> DockValue {
            let partial = (field == .allRate && numbers.allMinutePartial) || (field == .projectRate && numbers.projectMinutePartial)
            let prefix = value == nil ? "" : partial ? "≥" : (field == .sinceReset && numbers.sinceResetEstimated ? "≈" : "")
            let detail = partial ? note + "\n部分回执缺少用量或项目归属" : note
            let full = prefix + (value.map(TeamDockFormat.grouped) ?? "—")
            let short = prefix + (value.map(TeamDockFormat.short) ?? "—") + (rate ? " T/m" : "")
            return DockValue(field: field, label: label, shortLabel: tag, value: full, condensed: short, help: "\(field.title)　\(full)\n\(detail)")
        }
        let reset = TeamDockFormat.countdown(numbers.resetAt, now: now, short: false)
        let resetHint = numbers.resetAt?.formatted(date: .abbreviated, time: .standard) ?? "尚无周额度重置时间"
        return [
            amount(.allRate, "全部", "All", numbers.allPerMinute, rate: true, note: "本机 Team 所有线路最近 60 秒已回传的 Token"),
            amount(.projectRate, "项目", "Proj", numbers.projectPerMinute, rate: true, note: numbers.projectPath ?? "尚未确定项目"),
            DockValue(field: .weeklyReset, label: "周重置", shortLabel: "周", value: reset, condensed: TeamDockFormat.countdown(numbers.resetAt, now: now, short: true),
                      help: "周额度重置倒计时　" + reset + "\n" + resetHint),
            amount(.sinceReset, "本周", "本周", numbers.sinceReset, rate: false, note: numbers.sinceResetSource ?? "等待本机周窗口用量")
        ]
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("横条显示").font(.headline)
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let values = readings(now: tick.date)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(TeamDockField.allCases) { field in
                        Toggle(isOn: Binding(get: { shown(field) }, set: { enabled in
                            if enabled { monitor.dockFields.insert(field.rawValue) }
                            else { monitor.dockFields.remove(field.rawValue) }
                            monitor.savePreferences()
                        })) {
                            HStack {
                                Text(field.title)
                                Spacer()
                                if let item = values.first(where: { $0.field == field }) {
                                    Text(item.value).monospacedDigit().foregroundStyle(.secondary).help(item.help)
                                }
                            }
                        }.toggleStyle(.checkbox)
                    }
                }
            }
            Picker("统计项目", selection: Binding(get: { monitor.dockProjectPath }, set: { monitor.selectDockProject($0) })) {
                Text("跟随活动项目").tag(nil as String?)
                ForEach(projectChoices, id: \.self) { path in
                    Text((path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.head).tag(Optional(path))
                }
            }
            if let path = numbers.projectPath {
                Text(path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }.padding(12).frame(width: 310)
    }

    private var projectChoices: [String] {
        let paths = monitor.dockProjects
        if let pinned = monitor.dockProjectPath, !paths.contains(pinned) { return [pinned] + paths }
        return paths
    }

    private func accountTitle(_ account: SavedAccount, _ index: Int) -> String {
        monitor.accountLabel(account, index: index)
    }

    private func limits(_ account: SavedAccount) -> [QuotaWindow] {
        (monitor.quotas[account.id]?.limits.windows ?? []).filter { $0.windowDurationMins == 300 || $0.windowDurationMins == 10080 }
    }

    private func remaining(_ window: QuotaWindow) -> String {
        String(format: window.windowDurationMins == 300 ? "5h %.0f%%" : "周 %.0f%%", window.remaining)
    }

    private var apiQuotaButton: some View {
        let title: String
        if monitor.apiQuotaChannels.count == 1, let channel = monitor.apiQuotaChannels.first {
            title = channel.name + " " + monitor.apiQuotaHeadline(channel)
        } else {
            title = "API \(monitor.apiQuotaChannels.count)"
        }
        return Button(title) { dockAccount = "api-quotas" }
            .accessibilityLabel("API 额度，\(monitor.apiQuotaChannels.count) 个渠道")
            .help("查看 API 余额、套餐和本机用量")
    }

    @ViewBuilder private var accountMenu: some View {
        if shown(.accounts) {
            ForEach(Array(monitor.accounts.enumerated()), id: \.element.id) { index, account in
                Button(accountTitle(account, index) + " " + limits(account).map(remaining).joined(separator: " · ")) { dockAccount = account.id }
            }
        }
        if shown(.balance), !monitor.apiQuotaChannels.isEmpty {
            Button("全部 API 额度") { dockAccount = "api-quotas" }
            ForEach(monitor.apiQuotaChannels) { channel in
                Button(channel.name + "  " + monitor.apiQuotaHeadline(channel)) { dockAccount = channel.id }
            }
        }
    }

    private var accountSummary: some View {
        Menu { accountMenu } label: {
            Text(shown(.accounts) && !monitor.accounts.isEmpty ? "\(monitor.accounts.count) 账号" : "API 额度")
        }.menuIndicator(.hidden).fixedSize().help("查看账号额度和余额")
    }

    private func accountItems(bars: Bool) -> some View {
        HStack(spacing: bars ? 8 : 5) {
            if shown(.accounts) {
                ForEach(Array(monitor.accounts.enumerated()), id: \.element.id) { index, account in
                    Button { dockAccount = account.id } label: {
                        HStack(spacing: 4) {
                            Text(accountTitle(account, index)).fontWeight(.medium)
                            ForEach(Array(limits(account).enumerated()), id: \.offset) { _, window in
                                Text(remaining(window)).monospacedDigit()
                                if bars { QuotaHealthFill(remaining: window.remaining / 100).frame(width: 18, height: 3) }
                            }
                        }
                    }
                }
            }
            if shown(.balance), !monitor.apiQuotaChannels.isEmpty { apiQuotaButton }
        }.fixedSize()
    }

    private var nextReset: Date? {
        monitor.quotas.values.flatMap { $0.limits.windows }.compactMap(\.resetsAt)
            .filter { $0 > Date().timeIntervalSince1970 }.min().map(Date.init(timeIntervalSince1970:))
    }

    @ViewBuilder private func trailingItems(compact: Bool) -> some View {
        if shown(.routing) {
            let running = monitor.lanes.filter(\.running)
            let title = running.first.map { "\(running.count) 任务 · " + monitor.accountLabel($0.event) + " · " + teamDisplayModel($0.event.model) } ?? "空闲"
            Button(action: openRoutes) {
                ViewThatFits(in: .horizontal) {
                    if !compact {
                        Text(title).fixedSize()
                        if let first = running.first {
                            Text("\(running.count) 任务 · " + teamDisplayModel(first.event.model)).fixedSize()
                        }
                    }
                    Text(running.isEmpty ? "空闲" : "\(running.count) 任务").fixedSize()
                }
            }.layoutPriority(0.2).help(title + " · 路由回放")
        }
        if shown(.nextReset) {
            let date = nextReset
            Button(action: openResets) {
                Text(date.map { compact ? $0.formatted(date: .omitted, time: .shortened) : $0.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()) } ?? "重置 —")
                    .fixedSize().monospacedDigit()
            }.help("额度重置时间轴")
        }
    }
}
