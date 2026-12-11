import SwiftUI

struct TeamRouteFlow: View {
    var lanes: [TeamRouteLane]
    var accounts: [SavedAccount]
    var accountLabels: [String: String]
    var conversationNumbers: [String: String]
    var narrow: Bool
    @Binding var shown: Bool
    var select: (RouteEvent) -> Void
    @Environment(\.teamSkin) private var skin
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollOffset: CGFloat = 0

    var body: some View {
        let groups = TeamRouteGroup.make(lanes)
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label("实时路由", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.system(.caption, design: skin.headingDesign).bold())
                TeamPaneToggle(pane: .route, shown: $shown)
                Spacer()
                if shown && lanes.isEmpty { Text("等待模型请求").foregroundStyle(.secondary).font(.caption2) }
                else if shown {
                    Text(groups.count == lanes.count ? "\(lanes.count) 路" : "\(lanes.count) 路 · \(groups.count) 组")
                        .foregroundStyle(.secondary).font(.caption2.monospacedDigit())
                        .help("同账号、模型和对话的并行请求合并显示，点击连接查看详情")
                }
            }
            if shown && !lanes.isEmpty {
                GeometryReader { geometry in
                    let layout = graphLayout(groups, size: geometry.size)
                        ZStack(alignment: .topLeading) {
                            TimelineView(.animation(minimumInterval: 1 / 24, paused: reduceMotion || !lanes.contains(where: \.running))) { timeline in
                                Canvas { context, _ in draw(context, groups: groups, layout: layout, time: timeline.date) }.accessibilityHidden(true)
                            }
                            ScrollView {
                                LazyVStack(spacing: 0) {
                                    ForEach(groups) { group in
                                        laneBadge(group, layout: layout)
                                            .frame(height: layout.row - 4).padding(.vertical, 2)
                                    }
                                }.background(GeometryReader { content in
                                    Color.clear.preference(key: TeamRouteScrollOffset.self, value: content.frame(in: .named("team-route-viewport")).minY)
                                })
                            }.coordinateSpace(name: "team-route-viewport")
                                .scrollIndicators(.automatic).padding(.leading, layout.inset).padding(.trailing, 10)
                            Group {
                                if narrow { Image(systemName: "desktopcomputer").accessibilityLabel("本机") }
                                else { Label("本机", systemImage: "desktopcomputer") }
                            }
                                .font(.system(size: 10, weight: .semibold, design: skin.headingDesign))
                                .padding(.horizontal, 6).padding(.vertical, 5)
                                .modifier(TeamCard(color: skin.blue))
                                .position(layout.hub)
                        }
                        .clipped()
                        .onPreferenceChange(TeamRouteScrollOffset.self) { scrollOffset = $0 }
                }
            }
        }.accessibilityElement(children: .contain)
    }

    func tint(_ lane: TeamRouteLane) -> Color {
        if lane.event.externalAPI {
            if lane.event.apiErrorLabel != nil { return TeamInstrumentTheme.jetRed.color }
            if lane.running { return lane.event.phase == "streaming" ? TeamInstrumentTheme.jetBlue.color : TeamInstrumentTheme.externalAPI }
        }
        guard lane.running else { return .gray }
        return accounts.firstIndex { $0.id == lane.event.accountID }.map(skin.accountColor) ?? skin.amber
    }

    func draw(_ context: GraphicsContext, groups: [TeamRouteGroup], layout: TeamRouteGraphLayout, time: Date) {
        let start = CGPoint(x: layout.inset - 16, y: layout.hub.y)
        for (index, group) in groups.enumerated() where layout.visible(index) {
            let lane = group.lane
            let color = tint(lane)
            let external = lane.event.externalAPI
            let fault = external && lane.event.apiErrorLabel != nil
            let end = CGPoint(x: layout.inset + 3, y: layout.center(index))
            let midpoint = (start.x + end.x) / 2
            let one = CGPoint(x: midpoint, y: start.y)
            let two = CGPoint(x: midpoint, y: end.y)
            var path = Path(); path.move(to: start); path.addCurve(to: end, control1: one, control2: two)
            context.stroke(path, with: .color(color.opacity(lane.running || fault ? 0.92 : 0.29)),
                style: StrokeStyle(lineWidth: lane.running ? (external ? 3 : 2.4) : 1.4, lineCap: .round, dash: fault ? [4, 3] : []))
            if lane.running && !reduceMotion {
                let period = external ? 0.95 : 1.65
                let inward = external && lane.event.phase == "streaming"
                let phase = time.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                for dot in 0..<2 {
                    let position = (phase + Double(dot) * 0.5).truncatingRemainder(dividingBy: 1)
                    let t = inward ? 1 - position : position
                    let u = 1 - t
                    let x = u*u*u*start.x + 3*u*u*t*one.x + 3*u*t*t*two.x + t*t*t*end.x
                    let y = u*u*u*start.y + 3*u*u*t*one.y + 3*u*t*t*two.y + t*t*t*end.y
                    context.drawLayer { glow in
                        glow.addFilter(.blur(radius: 3))
                        glow.fill(Path(ellipseIn: CGRect(x: x - 5, y: y - 5, width: 10, height: 10)), with: .color(color))
                    }
                    context.fill(Path(ellipseIn: CGRect(x: x - 2.5, y: y - 2.5, width: 5, height: 5)), with: .color(color))
                }
            }
        }
    }

    private func routeName(_ lane: TeamRouteLane) -> String {
        (lane.event.accountID.flatMap { accountLabels[$0] } ?? compactAccountName(lane.account)) + " · " + teamDisplayModel(lane.event.model)
    }

    private func graphLayout(_ groups: [TeamRouteGroup], size: CGSize) -> TeamRouteGraphLayout {
        var layout = TeamRouteGraphLayout(size: size, count: groups.count, offset: scrollOffset)
        if narrow && layout.stacked {
            // 预留图标、卡片内边距和常显滚动条。第二行随线路行高一起移动端口。
            let nameWidth = max(0, layout.laneWidth - 48)
            let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
            layout.wrapsRouteName = groups.contains { (routeName($0.lane) as NSString).size(withAttributes: [.font: font]).width > nameWidth }
        }
        return layout
    }

    func laneBadge(_ group: TeamRouteGroup, layout: TeamRouteGraphLayout) -> some View {
        let stacked = layout.stacked
        let compact = layout.row < 34
        let lane = group.lane
        let external = lane.event.externalAPI
        let name = HStack(spacing: 4) {
            if external {
                Text(lane.event.isGatewayCall ? "网关" : "API").font(.system(size: 7, weight: .bold, design: .monospaced))
                    .foregroundStyle(TeamInstrumentTheme.externalAPI).padding(.horizontal, 2)
                    .background { RoundedRectangle(cornerRadius: 2).fill(TeamInstrumentTheme.externalAPI.opacity(0.12)) }
                    .fixedSize()
            } else { Image(systemName: "person.crop.circle") }
            Text(routeName(lane))
                .lineLimit(layout.wrapsRouteName ? 2 : 1).minimumScaleFactor(0.85).truncationMode(.middle)
        }
        let activity = HStack(spacing: 4) {
            Text(!external ? lane.state : lane.event.apiErrorLabel ??
                (lane.event.phase == "streaming" ? "回传" : lane.state))
                .foregroundStyle(external ? tint(lane) : Color.primary)
            if let number = lane.conversationNumber(conversationNumbers) { Text(number).monospacedDigit() }
            if group.members.count > 1 { Text("×\(group.members.count)").foregroundStyle(.secondary) }
        }.fixedSize()
        return Button { select(lane.event) } label: {
            Group {
                if stacked {
                    VStack(alignment: .leading, spacing: compact ? 0 : 1) { name; activity }
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    HStack(spacing: 5) { name; Spacer(minLength: 3); activity }
                }
            }.font(.system(size: compact ? 9 : 10, weight: lane.running ? .semibold : .regular, design: skin.headingDesign))
                .foregroundStyle(lane.running ? Color.primary : .secondary)
                .padding(.horizontal, 7).padding(.vertical, stacked ? 1 : 3)
                .modifier(TeamCard(color: tint(lane), emphasized: lane.running))
                .help([lane.account,
                       teamDisplayModel(lane.event.model), lane.conversationNumber(conversationNumbers),
                       "\(group.members.count) 条连接", lane.event.gatewaySummary, lane.event.reason]
                    .compactMap { $0 }.joined(separator: " · "))
                .accessibilityElement(children: .combine)
        }.buttonStyle(.plain)
    }
}

private struct TeamRouteScrollOffset: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
