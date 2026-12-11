import SwiftUI

extension RouteMonitor {
    func apiQuotaHeadline(_ channel: TeamAPIQuotaChannel) -> String {
        if !channel.enabled { return "已停用" }
        if channel.scope == nil { return "待配置 Key" }
        if channel.isJuAPIWallet {
            return juapiBalance.map { JuAPIQuotaCard.yuan($0.available * juapiSettings.yuanPerUnit) }
                ?? (juapiRefreshing ? "查询中" : juapiError == nil ? "待查询" : "暂不可读")
        }
        guard channel.reader != nil else { return channel.portal == nil ? "本机用量" : "平台查看" }
        guard let snapshot = apiQuotaSnapshots[channel.id], let reading = snapshot.lines.first else {
            return refreshingAPIQuotas.contains(channel.id) ? "查询中" : apiQuotaErrors[channel.id] == nil ? "待查询" : "暂不可读"
        }
        if let headline = snapshot.headline { return headline }
        let value = reading.title == "可用余额" && reading.unit == .credits
            ? String(format: "%.0f%%", reading.fraction.map { $0 * 100 } ?? 0)
            : reading.unit.text(reading.amount, abbreviated: true)
        return reading.title == "5 小时" ? "5h " + value : ["周", "每周"].contains(reading.title) ? "周 " + value : value
    }

    func apiQuotaError(_ channel: TeamAPIQuotaChannel) -> String? {
        channel.isJuAPIWallet ? juapiError : apiQuotaErrors[channel.id]
    }
}

struct TeamAPIQuotaList: View {
    @ObservedObject var monitor: RouteMonitor
    @Environment(\.teamSkin) private var skin
    @State private var detail: TeamAPIQuotaChannel?
    var compactColumns: Int?

    static func columns(_ width: CGFloat) -> Int {
        if width >= 648 { return 4 }
        if width >= 480 { return 3 }
        return width >= 318 ? 2 : 1
    }

    static func compactHeight(count: Int, width: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        let columns = columns(width)
        let rows = (count + columns - 1) / columns
        return 23 + CGFloat(rows) * (columns > 1 ? 45 : 38)
    }

    var body: some View {
        Group {
            if let compactColumns {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 4), count: compactColumns),
                          spacing: 3) {
                    ForEach(monitor.apiQuotaChannels) { channel in compactRow(channel, wide: compactColumns == 1) }
                }.padding(.horizontal, 3)
            } else {
                expanded
            }
        }.padding(.vertical, 2).modifier(TeamCard(color: skin.violet))
            .popover(item: $detail, arrowEdge: .trailing) { selected in
                if let channel = monitor.apiQuotaChannels.first(where: { $0.id == selected.id }) {
                    TeamAPIQuotaDetail(monitor: monitor, channel: channel)
                }
            }
    }

    private var expanded: some View {
        LazyVStack(spacing: 0) {
            ForEach(monitor.apiQuotaChannels) { channel in
                Button { detail = channel } label: {
                    TeamAPIQuotaReadings(monitor: monitor, channel: channel, showName: true)
                        .padding(.horizontal, 9).padding(.vertical, 8)
                        .contentShape(Rectangle())
                }.buttonStyle(TeamQuotaRowStyle())
                    .help("打开 " + channel.name + " 的详情与刷新")
                if channel.id != monitor.apiQuotaChannels.last?.id {
                    Divider().padding(.horizontal, 9).accessibilityHidden(true)
                }
            }
        }
    }

    private func compactRow(_ channel: TeamAPIQuotaChannel, wide: Bool) -> some View {
        let line = channel.enabled ? monitor.apiQuotaSnapshots[channel.id]?.lines.first : nil
        let summary = monitor.apiQuotaHeadline(channel)
        let usage = monitor.apiUsage[channel.id].map {
            shortTokens($0.totals.total) + " Tok · " + $0.requests.formatted() + "次"
        }
        let timing: String? = line.flatMap { reading -> String? in
            guard let until = reading.until else { return nil }
            return (reading.expiry ? "到期 " : "重置 ") + until.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
        }
        return Button { detail = channel } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(channel.name).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if let problem = monitor.apiQuotaError(channel), channel.enabled {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange).help(problem)
                    }
                    if wide { Text(summary).fontWeight(.semibold).fixedSize() }
                }
                HStack(spacing: 4) {
                    if !wide { Text(summary).fontWeight(.medium).lineLimit(1) }
                    if let fraction = line?.fraction, fraction.isFinite {
                        QuotaHealthFill(remaining: fraction).frame(maxWidth: wide ? 40 : 50).frame(height: 4)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 0)
                    if let timing { Text(timing).font(.system(size: 8)).foregroundStyle(.secondary).lineLimit(1) }
                }
                HStack(spacing: 4) {
                    if let usage { Text(usage).lineLimit(1).foregroundStyle(.secondary) }
                    if channel.reader == .minimax {
                        Spacer(minLength: 0)
                        ResetCardReading(count: nil).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }.font(.system(size: 9).monospacedDigit())
                .padding(.horizontal, 5)
                .frame(height: wide ? 35 : 43)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }.buttonStyle(TeamQuotaRowStyle())
            .accessibilityLabel(channel.name + "，" + summary + (timing.map { "，" + $0 } ?? "") +
                                    (usage.map { "，本机 " + $0 } ?? "") +
                                    (channel.reader == .minimax ? "，可用重置卡数量未回传" : ""))
            .help("打开 " + channel.name + " 的完整额度详情")
    }
}

private struct TeamAPIQuotaReadings: View {
    @ObservedObject var monitor: RouteMonitor
    let channel: TeamAPIQuotaChannel
    var showName = false
    @Environment(\.signalSkin) private var skin

    private var snapshot: TeamAPIQuotaSnapshot? {
        channel.enabled && !channel.isJuAPIWallet ? monitor.apiQuotaSnapshots[channel.id] : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if showName {
                Label(channel.name, systemImage: channel.isJuAPIWallet ? "bolt.horizontal.circle" : "creditcard")
                    .font(.caption.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            if channel.enabled, channel.isJuAPIWallet, let balance = monitor.juapiBalance {
                wallet(balance)
            } else if let snapshot, !snapshot.lines.isEmpty {
                if let plan = snapshot.plan, plan != channel.name {
                    Text(plan).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
                }
                if let headline = snapshot.headline { Text(headline).font(.caption.weight(.medium)) }
                ForEach(Array(snapshot.lines.enumerated()), id: \.offset) { _, line in
                    reading(line.title, value: line.unit.text(line.amount),
                            total: line.total.map { line.unit.text($0) }, fraction: line.fraction,
                            until: line.until, expiry: line.expiry)
                }
                if let detail = snapshot.detail { Text(detail).font(.caption2).foregroundStyle(.secondary) }
            } else {
                Text(monitor.apiQuotaHeadline(channel)).font(.caption).foregroundStyle(.secondary)
            }
            if channel.reader == .minimax {
                ResetCardReading(count: nil).font(.caption2).foregroundStyle(.secondary)
                    .help("MiniMax 官方 API 未返回重置卡数量，可在用量后台核对")
            }
            if let sampled = channel.isJuAPIWallet && channel.enabled ? monitor.juapiBalance?.updatedAt : snapshot?.at {
                Text("更新 " + sampled.formatted(date: .omitted, time: .standard))
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                    .help(sampled.formatted(date: .abbreviated, time: .standard))
            }
            if let issue = monitor.apiQuotaError(channel), channel.enabled {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption2).foregroundStyle(skin == .graphiteCoral ? SignalMaterial.coral : .orange)
            }
            usage
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reading(_ title: String, value: String, total: String? = nil, fraction: Double? = nil,
                         until: Date? = nil, expiry: Bool = false) -> some View {
        let amount = quotaValue(value, fraction: fraction)
        let timing = until.map { quotaTiming($0, expiry: expiry) }
        return VStack(alignment: .leading, spacing: 3) {
            TeamPortraitStatPair {
                Text(title).font(.caption)
            } trailing: {
                Text(amount).font(.caption.weight(.semibold)).monospacedDigit()
            }
            if let total { Text("总额 " + total).font(.caption2).foregroundStyle(.secondary).monospacedDigit() }
            if let fraction, fraction.isFinite {
                QuotaHealthFill(remaining: fraction).frame(height: 5).accessibilityHidden(true)
            }
            if let timing {
                Text(timing).font(.caption2).foregroundStyle(.secondary)
                    .help(timing.hasPrefix("+∞") ? "渠道未提供重置时间" : timing)
            }
        }.accessibilityElement(children: .combine)
    }

    private func wallet(_ balance: BalanceSnapshot) -> some View {
        let rate = monitor.juapiSettings.yuanPerUnit
        let credits = TeamAPIQuotaLine.Unit.credits
        return VStack(alignment: .leading, spacing: 4) {
            reading("余额", value: JuAPIQuotaCard.yuan(balance.available * rate))
            Text(credits.text(balance.available)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            if let used = balance.used {
                Text("渠道累计 " + JuAPIQuotaCard.yuan(used * rate) + " · " + credits.text(used))
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            }
            if balance.keyUnlimited == true { Text("Key 不限额").font(.caption2).foregroundStyle(.secondary) }
            if let detail = balance.detail { Text(detail).font(.caption2).foregroundStyle(.secondary) }
        }
    }

    private var usage: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let capability = channel.capability { Text(capability) }
            if let ledger = monitor.apiUsage[channel.id] {
                Text("本机累计 " + ledger.totals.total.formatted() + " Token · " + ledger.requests.formatted() + " 次")
                if ledger.missingUsage > 0 { Text(ledger.missingUsage.formatted() + " 次未返回 Token") }
            } else {
                Text("暂无本机 Token 回执")
            }
            let status = monitor.routeStatus(account: channel.id)
            if status != "空闲" || monitor.minuteUsage[channel.id] != nil {
                TeamUsagePulse(outputStatus: status, minute: monitor.minuteUsage[channel.id],
                               pending: monitor.waitingForUsage(channel.id))
            }
        }.font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
    }
}

struct TeamAPIQuotaOverview: View {
    @ObservedObject var monitor: RouteMonitor
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("API 额度").font(.headline)
                Spacer()
                Button("刷新") {
                    monitor.refreshJuAPI()
                    monitor.refreshAPIQuotas()
                }.disabled(monitor.juapiRefreshing || !monitor.refreshingAPIQuotas.isEmpty)
            }
            ScrollView { TeamAPIQuotaList(monitor: monitor) }
                .frame(height: min(420, max(100, CGFloat(monitor.apiQuotaChannels.count) * 100)))
        }.padding(12).frame(width: 310).background(TeamPaper())
    }
}

private struct TeamQuotaRowStyle: ButtonStyle {
    @Environment(\.isFocused) private var focused
    @Environment(\.signalSkin) private var skin
    func makeBody(configuration: Configuration) -> some View {
        let tint = skin == .graphiteCoral ? SignalMaterial.coral : Color.accentColor
        configuration.label
            .background(focused || configuration.isPressed ? tint.opacity(0.14) : .clear)
    }
}

struct TeamAPIQuotaDetail: View {
    @ObservedObject var monitor: RouteMonitor
    let channel: TeamAPIQuotaChannel
    @Environment(\.teamSkin) private var skin

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(channel.name).font(.system(.headline, design: skin.headingDesign)).lineLimit(2)
                Spacer(minLength: 4)
                if canRefresh { FreshnessBadge(date: updatedAt, busy: busy, error: monitor.apiQuotaError(channel)) }
            }
            ScrollView {
                TeamAPIQuotaReadings(monitor: monitor, channel: channel)
            }.frame(maxHeight: 360)
            HStack {
                if let portal = channel.portal { Link("用量后台", destination: portal).font(.caption) }
                Spacer()
                if canRefresh {
                    Button("刷新额度") {
                        if channel.isJuAPIWallet { monitor.refreshJuAPI() }
                        else { monitor.refreshAPIQuotas(channel.provider) }
                    }.buttonStyle(TeamButton()).disabled(busy)
                }
            }
        }.padding(13).frame(width: 320).background(TeamPaper())
    }

    private var canRefresh: Bool { channel.enabled && channel.scope != nil && (channel.isJuAPIWallet || channel.reader != nil) }
    private var busy: Bool { channel.isJuAPIWallet ? monitor.juapiRefreshing : monitor.refreshingAPIQuotas.contains(channel.id) }
    private var updatedAt: Date? {
        channel.isJuAPIWallet ? monitor.juapiBalance?.updatedAt : monitor.apiQuotaSnapshots[channel.id]?.at
    }
}
