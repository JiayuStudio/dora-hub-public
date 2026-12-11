import SwiftUI
import UniformTypeIdentifiers

private struct HomeDrop: Codable, Transferable {
    let id: String

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "app.dorahub.public.home-item"))
    }
}

struct SignalHomeView: View {
    @ObservedObject var monitor: RouteMonitor
    @ObservedObject var preferences: HomeLayoutStore
    let online: Bool
    let openChannels: () -> Void
    @Environment(\.signalSkin) private var skin
    @State private var todayTokens: Int64?
    @State private var dropTarget: String?
    @State private var layoutError: String?
    private static let endTarget = "home-append-slot"
    private static let fixedReaders: [(String, TeamAPIQuotaReader)] = [
        ("step5", .step), ("zcode", .glm), ("minimax", .minimax)
    ]

    private var tint: Color { SignalMaterial.accent(for: skin) ?? Color(.sRGB, red: 0.0, green: 0.48, blue: 1.0) }

    private var refreshing: Bool {
        monitor.refreshing || monitor.refreshingAccount != nil || monitor.juapiRefreshing || !monitor.refreshingAPIQuotas.isEmpty
    }

    var body: some View {
        let all = MenuQuotaLine.read(monitor, includeDisabled: true, abbreviated: false)
        let groups = Dictionary(grouping: all, by: Self.groupID)
        var seen = Set<String>()
        let officialIDs = all.filter { !$0.id.hasPrefix("api/") }.map(Self.groupID).filter { seen.insert($0).inserted }
        let now = Date()
        let options = preferences.options
        let names = Dictionary(options.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let rows = preferences.layout.rows
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 10) {
                ViewThatFits(in: .horizontal) {
                    HStack { homeHeading; Spacer(minLength: 16); actions }
                    VStack(alignment: .leading, spacing: 10) { homeHeading; actions }
                }
                VStack(spacing: 0) {
                    ForEach(rows, id: \.self) { id in
                        if id != rows.first { Divider() }
                        homeRow(id, name: names[id] ?? id, groups: groups, officialIDs: officialIDs, now: now)
                    }
                    if rows.count < HomeLayout.maximumRows {
                        Divider()
                        Label("拖到这里添加", systemImage: "plus")
                            .font(.callout).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 11)
                            .modifier(HomeDropZone(id: Self.endTarget, target: $dropTarget, tint: tint,
                                                           receive: { place($0, at: nil) }))
                    }
                }.padding(.horizontal, 14)
                    .modifier(TeamCard(color: tint, emphasized: true))
                Text(rows.count == HomeLayout.maximumRows
                     ? "拖动行把手排序，或从下方拖到某一行替换。"
                     : "拖动行把手排序，或从下方拖入备选项。")
                    .font(.caption).foregroundStyle(.secondary)
                if let layoutError { Text(layoutError).font(.caption).foregroundStyle(.secondary) }
                let aliases = Set(Self.fixedReaders.compactMap { fixedChannel(for: $0.1) })
                let available = options.filter { !rows.contains($0.id) && !aliases.contains($0.id) }
                if !available.isEmpty {
                    Text("备选项目").font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 142), spacing: 12)], alignment: .leading, spacing: 8) {
                        ForEach(available) { option in
                            candidate(option.title, id: option.id, inline: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                title("Codex 账号")
                ForEach(officialIDs, id: \.self) { id in
                    if let rows = groups[id], let first = rows.first {
                        account(first.group, item: id == "main" ? "main" : id == officialIDs.dropFirst().first ? "secondary" : nil, rows: rows, now: now)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    title("API 账号")
                    Spacer()
                    Button("管理渠道", action: openChannels)
                }
                if monitor.apiQuotaChannels.isEmpty {
                    Text("配置 API 渠道后，额度和重置时间会显示在这里。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                ForEach(monitor.apiQuotaChannels) { channel in
                    if let rows = groups["api/" + channel.id] {
                        account(channel.name, item: homeItem(for: channel), rows: rows, now: now,
                                detail: monitor.apiQuotaSnapshots[channel.id]?.detail, miniMax: channel.reader == .minimax)
                    }
                }
            }
        }
        .task(id: preferences.layout.rows.contains("tokens")) {
            guard preferences.layout.rows.contains("tokens") else { return }
            let root = monitor.root
            while !Task.isCancelled {
                let count = await Task.detached(priority: .utility) {
                    let providers = (try? LibraryStore(root: root).load().providers) ?? []
                    let now = Date()
                    let overview = UsageOverview.read(root: root, providers: providers, savedAccounts: teamAccounts(root), now: now)
                    return overview.activitySnapshot(scope: .all, now: now).tokens(on: now)
                }.value
                guard !Task.isCancelled else { return }
                todayTokens = count
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .accessibilityIdentifier("signal-home")
    }

    private var homeHeading: some View {
        HStack(spacing: 8) {
            title("首页额度")
            Text("\(preferences.layout.rows.count)/\(HomeLayout.maximumRows)")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    private func homeItem(for channel: TeamAPIQuotaChannel) -> String {
        Self.fixedReaders.first { fixedChannel(for: $0.1) == channel.id }?.0 ?? channel.id
    }

    private func fixedChannel(for reader: TeamAPIQuotaReader) -> String? {
        monitor.apiQuotaChannels.first { $0.enabled && $0.reader == reader }?.id
    }

    @discardableResult
    private func place(_ item: String, at target: String?) -> Bool {
        guard let rows = preferences.layout.placing(item, at: target) else { return false }
        return save(rows)
    }

    @discardableResult
    private func save(_ rows: [String]) -> Bool {
        do {
            try preferences.save(rows)
            layoutError = nil
            return true
        } catch {
            layoutError = error.localizedDescription
            return false
        }
    }

    private func homeRow(_ id: String, name: String, groups: [String: [MenuQuotaLine]], officialIDs: [String], now: Date) -> some View {
        HStack(alignment: .top, spacing: 9) {
            grip(for: id, name: name).padding(.top, 11)
            featured(id, alias: name, groups: groups, officialIDs: officialIDs, now: now)
            Button {
                save(preferences.layout.rows.filter { $0 != id })
            } label: {
                Image(systemName: "minus.circle")
            }.buttonStyle(.plain).padding(.top, 11).foregroundStyle(.secondary)
                .disabled(preferences.layout.rows.count <= 1)
                .accessibilityLabel("从首页移除\(name)").help("从首页移除")
        }.modifier(HomeDropZone(id: id, target: $dropTarget, tint: tint, receive: { place($0, at: id) }))
            .accessibilityAction(named: Text("上移")) { move(id, by: -1) }
            .accessibilityAction(named: Text("下移")) { move(id, by: 1) }
    }

    private func move(_ item: String, by direction: Int) {
        let rows = preferences.layout.rows
        guard let index = rows.firstIndex(of: item), rows.indices.contains(index + direction) else { return }
        place(item, at: rows[index + direction])
    }

    @ViewBuilder
    private func candidate(_ name: String, id: String, inline: Bool = false) -> some View {
        if !preferences.layout.rows.contains(id) {
            HStack(spacing: 7) {
                grip(for: id, name: name)
                if inline {
                    Text(name).font(.callout).lineLimit(1).help(name)
                        .draggable(HomeDrop(id: id))
                }
                Button {
                    place(id, at: nil)
                } label: {
                    Image(systemName: "plus.circle")
                }.buttonStyle(.plain).foregroundStyle(tint)
                    .disabled(preferences.layout.rows.count == HomeLayout.maximumRows)
                    .accessibilityLabel("添加\(name)到首页").help("添加到首页")
            }
        }
    }

    private func grip(for id: String, name: String) -> some View {
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            ForEach(0..<3) { _ in
                GridRow {
                    Circle().frame(width: 2.5, height: 2.5)
                    Circle().frame(width: 2.5, height: 2.5)
                }
            }
        }
            .foregroundStyle(.secondary).frame(width: 19, height: 18).contentShape(Rectangle())
            .draggable(HomeDrop(id: id))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("拖动\(name)").help("拖动\(name)")
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button(refreshing ? "正在刷新…" : "刷新额度") { monitor.refreshMenuQuotas() }
                .disabled(!online || refreshing)
                .help(online ? "从已配置的渠道读取最新额度" : "离线模式显示本机缓存")
        }.fixedSize()
    }

    private func title(_ text: String) -> some View {
        Text(text).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
    }

    private static func groupID(_ row: MenuQuotaLine) -> String {
        row.id.split(separator: "/").prefix(row.id.hasPrefix("main/") ? 1 : 2).joined(separator: "/")
    }

    private func featured(_ id: String, alias: String, groups: [String: [MenuQuotaLine]], officialIDs: [String], now: Date) -> some View {
        var group: String?
        switch id {
        case "main": group = "main"
        case "secondary": group = officialIDs.first { $0 != "main" }
        case "step5", "zcode", "minimax":
            group = Self.fixedReaders.first { $0.0 == id }.flatMap { fixedChannel(for: $0.1) }.map { "api/" + $0 }
        default: group = "api/" + id
        }
        let rows = group.flatMap { groups[$0] } ?? []
        let measured = rows.filter { $0.value != "—" }
        let selected = id == "step5" ? measured.first :
            measured.filter { $0.fraction != nil }.min { ($0.fraction ?? 0) < ($1.fraction ?? 0) } ?? measured.first
        let line: MenuQuotaLine
        switch id {
        case "tokens":
            line = MenuQuotaLine(id: id, group: alias, title: "", compact: alias,
                                 value: todayTokens.map { $0.formatted() + " Token" } ?? "—")
        case "routes":
            let gateway = readTeamRouteSnapshot(monitor.root, port: Int(TeamGatewaySettings.port), profile: TeamGatewaySettings.profile)
            let gatewayCount = gateway.flatMap { now.timeIntervalSince($0.updatedAt) < 20 ? $0 : nil }?.events
                .filter { ["connecting", "streaming"].contains($0.phase) }.count ?? 0
            let count = monitor.lanes.filter(\.running).count + gatewayCount
            line = MenuQuotaLine(id: id, group: alias, title: "", compact: alias, value: "\(count) 条")
        default:
            line = selected ?? rows.first ?? MenuQuotaLine(id: id, group: alias, title: "", compact: alias,
                                                           issue: "未配置或尚无读数")
        }
        return VStack(alignment: .leading, spacing: 5) {
            reading(alias, line, now: now, showWindow: true)
            if rows.first?.resetCards != nil || id == "minimax" && group != nil {
                ResetCardReading(count: rows.first?.resetCards).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 9)
    }

    private func account(_ name: String, item: String?, rows: [MenuQuotaLine], now: Date, detail: String? = nil, miniMax: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                if let item, !preferences.layout.rows.contains(item) {
                    candidate(name, id: item)
                    Text(name).font(.headline).draggable(HomeDrop(id: item))
                        .accessibilityAddTraits(.isHeader)
                } else {
                    Text(name).font(.headline).textSelection(.enabled).accessibilityAddTraits(.isHeader)
                }
                Spacer(minLength: 0)
                if rows.first?.resetCards != nil || miniMax {
                    ResetCardReading(count: rows.first?.resetCards).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 10)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).padding(.bottom, 8) }
            ForEach(rows) { row in
                Divider()
                reading(row.title, row, now: now, showWindow: false).padding(.vertical, 8)
            }
        }.padding(.horizontal, 14).modifier(TeamCard(color: tint))
    }

    private func reading(_ name: String, _ line: MenuQuotaLine, now: Date, showWindow: Bool) -> some View {
        let value = quotaValue(line.value, fraction: line.fraction)
        let quota = line.id == "routes" || line.id == "tokens" || line.resets == nil && !line.expires
            ? nil : quotaTiming(line.resets, expiry: line.expires, now: now)
        let stale = line.stale(now)
        return VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text(name).fontWeight(.medium)
                    Spacer(minLength: 10)
                    amount(value)
                    if let quota { Text(quota).font(.caption).foregroundStyle(.secondary).help(quota.hasPrefix("+∞") ? "渠道未提供重置时间" : quota).fixedSize() }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).fontWeight(.medium)
                    amount(value)
                    if let quota { Text(quota).font(.caption).foregroundStyle(.secondary).help(quota.hasPrefix("+∞") ? "渠道未提供重置时间" : quota) }
                }
            }
            if let fraction = line.fraction, fraction.isFinite {
                SignalQuotaFill(fraction: fraction, color: tint).frame(height: 6)
                    .accessibilityHidden(true)
            }
            let detail = [showWindow && !line.title.isEmpty ? line.title : nil,
                          stale ? "缓存读数" : nil, line.issue].compactMap { $0 }.joined(separator: " · ")
            if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }.frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
    }

    private func amount(_ value: String) -> some View {
        Text(value)
            .font(.callout.weight(.semibold)).monospacedDigit().fixedSize()
    }
}

private struct HomeDropZone: ViewModifier {
    let id: String
    @Binding var target: String?
    let tint: Color
    let receive: (String) -> Bool

    func body(content: Content) -> some View {
        content.background {
            if target == id {
                RoundedRectangle(cornerRadius: 6).fill(tint.opacity(0.13))
            }
        }.contentShape(Rectangle())
            .dropDestination(for: HomeDrop.self) { items, _ in
                guard items.count == 1, let item = items.first else { return false }
                return receive(item.id)
            } isTargeted: { active in
                if active { target = id }
                else if target == id { target = nil }
            }
    }
}

struct SignalQuotaFill: View {
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { geometry in
            let progress = fraction.isFinite ? min(1, max(0, fraction)) : 0
            Capsule().fill(Color.primary.opacity(0.12))
                .overlay(alignment: .leading) {
                    Capsule().fill(color).frame(width: geometry.size.width * progress)
                }
        }
    }
}
