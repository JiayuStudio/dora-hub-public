import SwiftUI

struct TeamActivityWheel: View {
    var lanes: [TeamRouteLane]
    var activities: [TeamToolActivity]
    var accountLabels: [String: String]
    var pulses: [TeamDataPulse]
    var events: [RouteEvent]
    var conversationTitles: [String: String]
    var conversationNumbers: [String: String]
    var outputRate: Double
    var animationEnabled = true
    var hostHand = TeamHandSnapshot.idle
    var tint: (TeamRouteLane) -> Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var angle = 0.0
    @State private var previousAngle = 0.0
    @State private var selectedKind = TeamActivityKind.route
    @State private var channels: [String: Int] = [:]
    @State private var nextChannel = 0
    @State private var lastTurnSequence = 0
    @State private var visibleRoutes: Set<String> = []
    @State private var visibleMachines: Set<String> = []
    @State private var dragOrigin: Double?
    @State private var activeRouteID: String?
    @State private var followTick = 0
    @State private var lastFollowAt = Date.distantPast
    @State private var readoutAt = Date()
    @AppStorage("TeamWestworld.followRoutes") private var followRoutes = true

    private var latest: TeamToolActivity? { activities.first }
    private var groups: [TeamRouteGroup] { lanes.map { TeamRouteGroup(id: $0.event.id, members: [$0]) } }
    private var output: Double { lanes.reduce(0) { $0 + ($1.event.estimatedOutputTokens ?? 0) } }
    private func visibleSlots(_ layout: TeamWheelGeometry) -> [Int] {
        let extent = asin(min(0.95, layout.size.height / (2 * layout.radius))) * 180 / .pi + TeamWheelGeometry.slotAngle / 2
        let first = Int(floor((min(angle, previousAngle) - extent) / TeamWheelGeometry.slotAngle))
        let last = Int(ceil((max(angle, previousAngle) + extent) / TeamWheelGeometry.slotAngle))
        return Array(first...last)
    }

    init(lanes: [TeamRouteLane], activities: [TeamToolActivity], pulses: [TeamDataPulse] = [], events: [RouteEvent] = [],
         conversationTitles: [String: String] = [:], accountLabels: [String: String],
         conversationNumbers: [String: String], outputRate: Double, animationEnabled: Bool = true, hostHand:TeamHandSnapshot = .idle,
         tint: @escaping (TeamRouteLane) -> Color) {
        self.lanes = lanes
        self.pulses = pulses
        self.hostHand = hostHand
        self.events = events
        self.conversationTitles = conversationTitles
        self.activities = activities
        self.accountLabels = accountLabels
        self.conversationNumbers = conversationNumbers
        self.outputRate = outputRate
        self.animationEnabled = animationEnabled
        self.tint = tint
        _angle = State(initialValue: TeamWheelGeometry.nextAngle(current: 0, kind: activities.first?.kind ?? .route))
        _previousAngle = State(initialValue: TeamWheelGeometry.nextAngle(current: 0, kind: activities.first?.kind ?? .route))
        _selectedKind = State(initialValue: activities.first?.kind ?? .route)
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = TeamWheelGeometry(size: geometry.size)
            let compact = geometry.size.height < 420
            let routesHeight = min(max(84, geometry.size.height * 0.45), max(84, geometry.size.height - 142))
            let receipts = TeamCircuitSignal.latest(pulses, now: readoutAt)
            ZStack(alignment: .topLeading) {
                TeamWheelDial(size: geometry.size).equatable()
                TeamMovingScale(layout:layout, angle:angle)
                ForEach(visibleSlots(layout), id: \.self) { index in
                    let count = TeamActivityKind.allCases.count
                    let kind = TeamActivityKind.allCases[(index % count + count) % count]
                    slot(kind, layout: layout)
                        .frame(width: layout.cardSize.width, height: layout.cardSize.height)
                        .modifier(TeamWheelOrbit(angle: Double(index) * TeamWheelGeometry.slotAngle - angle, geometry: layout))
                        .accessibilityHidden(abs(Double(index) * TeamWheelGeometry.slotAngle - angle) > 20)
                }
                Color.clear.frame(width: layout.wheelWidth, height: geometry.size.height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 3).onChanged { value in
                        if dragOrigin == nil { dragOrigin = angle }
                        angle = dragOrigin! - Double(value.translation.height / layout.radius) * 180 / .pi
                    }.onEnded { _ in dragOrigin = nil; previousAngle = angle })
                    .accessibilityLabel("工具轮盘")
                    .accessibilityValue(latest?.kind.title ?? "等待工具活动")
                    .accessibilityAdjustableAction { direction in
                        let step = direction == .increment ? TeamWheelGeometry.slotAngle : -TeamWheelGeometry.slotAngle
                        if reduceMotion { angle += step }
                        else { withAnimation(.easeOut(duration: 0.25)) { angle += step } }
                    }
                VStack(spacing: 5) {
                    if geometry.size.height >= 110 {
                        HStack(spacing: 6) {
                            Text("会话线路").font(.system(size: 10, weight: .semibold))
                            Spacer(minLength: 0)
                            TeamHandHeader(hand:hostHand, channel:hostHand.routeID.flatMap { channels[$0] }, compact:layout.routeWidth < 220)
                            Button { followRoutes.toggle() } label: {
                                Image(systemName: followRoutes ? "arrow.down.to.line.compact" : "pause")
                                    .foregroundStyle(followRoutes ? TeamInstrumentTheme.amber : .secondary)
                            }.buttonStyle(.borderless).help(followRoutes ? "暂停线路跟随" : "跟随活动线路")
                                .accessibilityLabel("跟随活动线路").accessibilityValue(followRoutes ? "开启" : "关闭")
                        }.padding(.horizontal, 5)
                    }
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(spacing: 5) {
                                ForEach(groups) { group in
                                    route(group, width: layout.routeWidth, receipt: receipts[group.id]).id(group.id)
                                        .transformAnchorPreference(key: TeamWheelAnchors.self, value: .bounds) { value, anchor in value["route/" + group.id] = anchor }
                                }
                            }.padding(.trailing, 5)
                            if groups.isEmpty { Text("等待模型请求").font(.caption).foregroundStyle(TeamInstrumentTheme.annotation).padding(10) }
                        }.scrollIndicators(.automatic)
                            .onChange(of: followTick) { _, _ in
                                guard followRoutes, let id = activeRouteID, !visibleRoutes.contains(id) else { return }
                                if reduceMotion { scroll.scrollTo(id, anchor: .center) }
                                else { withAnimation(.easeOut(duration: 0.24)) { scroll.scrollTo(id, anchor: .center) } }
                            }
                    }.frame(height: routesHeight)
                        .transformAnchorPreference(key: TeamWheelAnchors.self, value: .bounds) { value, anchor in value["viewport"] = anchor }
                    if geometry.size.height >= 190 {
                        outputStrip(width: layout.routeWidth, height: max(38, geometry.size.height - routesHeight - (compact ? 89 : 108)),
                                    compact: compact, receipts: receipts)
                    }
                    else {
                        TeamOutputRegister(rate: outputRate, tokens: TeamOutputRegister.total(for: lanes), compact: true, moving: animationEnabled)
                            .padding(.horizontal, 3)
                    }
                }.frame(width: layout.routeWidth, height: geometry.size.height, alignment: .top)
                    .position(x: layout.routeX, y: geometry.size.height / 2)
            }
            .overlayPreferenceValue(TeamWheelAnchors.self) { anchors in
                GeometryReader { resolver in
                    let frames = Dictionary(uniqueKeysWithValues: groups.compactMap { group -> (String, CGRect)? in
                        anchors["route/" + group.id].map { (group.id, resolver[$0]) }
                    })
                    let machines = Dictionary(uniqueKeysWithValues: groups.compactMap { group -> (String, CGRect)? in
                        anchors["machine/" + group.id].map { (group.id, resolver[$0]) }
                    })
                    let gears = Dictionary(uniqueKeysWithValues: groups.compactMap { group -> (String, CGRect)? in
                        anchors["gear/" + group.id].map { (group.id, resolver[$0]) }
                    })
                    let viewport = anchors["viewport"].map { resolver[$0] } ?? .zero
                    let core = anchors["core"].map { resolver[$0] } ?? .zero
                    let shownRoutes = Set(frames.compactMap { viewport.intersection($0.value).height >= $0.value.height * 0.9 ? $0.key : nil })
                    let rack = TeamInstrumentGeometry(frame: core).rack
                    let shownMachines = Set(machines.compactMap { rack.intersection($0.value).height >= $0.value.height * 0.9 ? $0.key : nil })
                    TeamWheelFlowLayer(scene: TeamWheelFlowScene(layout: layout, packets: pulses, groups: groups,
                        channels: channels, routeFrames: frames, viewport: viewport, coreFrame: core,
                        machineFrames: machines, hostFrame: anchors["host-port"].map { resolver[$0] }, tint: tint), moving: animationEnabled,
                        mechanism: TeamMechanismScene(groups: groups, numbers: channels, gearBoxes: gears, machines: machines,
                            viewport: viewport, core: core, packets: pulses, tint: tint, host:hostHand, port:anchors["host-port"].map { resolver[$0] }))
                        .onAppear { visibleRoutes = shownRoutes; visibleMachines = shownMachines }
                        .onChange(of: shownRoutes) { _, value in visibleRoutes = value }
                        .onChange(of: shownMachines) { _, value in visibleMachines = value }
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
            .clipped()
            .onAppear { registerChannels(); focus(latest?.kind ?? .route); followTool() }
            .onChange(of: lanes.map(\.id)) { _, _ in registerChannels() }
            .onChange(of: pulses.last?.id) { _, _ in followTool() }
            .onChange(of: animationEnabled) { _, active in
                if active { lastTurnSequence = 0 }
            }
            .task(id: TeamReadoutSchedule(pulses, monitoring:animationEnabled)) {
                await TeamReadoutSchedule(pulses, monitoring:animationEnabled).advance { readoutAt = $0 }
            }
            .onChange(of: pulses.last(where: { $0.turnsWheel && $0.startsAt <= Date() })?.id) { _, _ in
                let now = Date()
                guard followRoutes, now.timeIntervalSince(lastFollowAt) >= 0.5,
                      let pulse = pulses.last(where: { $0.turnsWheel && $0.startsAt <= now && matchedGroup($0) != nil }),
                      let group = matchedGroup(pulse) else { return }
                activeRouteID = group.id
                followTick += 1
                lastFollowAt = now
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func registerChannels() {
        let ids = Set(groups.map(\.id))
        channels = channels.filter { ids.contains($0.key) }
        for group in groups where channels[group.id] == nil {
            nextChannel += 1
            channels[group.id] = nextChannel
        }
    }

    private func followTool() {
        guard animationEnabled else { return }
        if let next = TeamWheelBeat.latest(pulses, after: lastTurnSequence, now: Date()) {
            focus(next.stage == .request ? .route : next.toolKind)
        }
        lastTurnSequence = max(lastTurnSequence, pulses.last?.sequence ?? 0)
    }

    private func matchedGroup(_ pulse: TeamDataPulse) -> TeamRouteGroup? {
        if let route = pulse.routeID { return groups.first { $0.id == route } }
        return nil
    }

    private func focus(_ kind: TeamActivityKind) {
        previousAngle = angle
        let next = TeamWheelGeometry.nextAngle(current: angle, kind: kind)
        selectedKind = kind
        if reduceMotion || !animationEnabled { angle = next }
        else { withAnimation(.interpolatingSpring(mass: 0.55, stiffness: 540, damping: 21.5, initialVelocity: 0)) { angle = next } }
    }

    private func slot(_ kind: TeamActivityKind, layout: TeamWheelGeometry) -> some View {
        let items = activities.filter { $0.kind == kind }
        let selected = selectedKind == kind
        let h = layout.typeHeight
        let tiny = h < 64 || layout.cardWidth < 150
        let font: CGFloat = tiny ? 8 : min(12, max(9.0, h / 10.4))
        let rows = min(5, max(1, Int((h - (tiny ? 26 : 35)) / (font + 2.5))))
        let count = kind == .route ? groups.count : kind == .output ? Int(output) : items.count
        var targets: [String] = []
        for item in items where targets.count < 5 {
            for target in item.targets where !targets.contains(target) && targets.count < 5 { targets.append(target) }
        }
        let recent = items.first
        let elapsed = recent.map { max(0, Int(Date().timeIntervalSince($0.at))) }
        let ink = selected ? TeamInstrumentTheme.amber : TeamInstrumentTheme.quiet
        let shape = TeamWheelSlotShape(radius: layout.radius, halfAngle: layout.halfSlot)
        return VStack(alignment: .leading, spacing: tiny ? 0 : 1) {
            HStack(alignment: .firstTextBaseline, spacing: tiny ? 4 : 8) {
                Text(kind.label).font(.system(size: font + 2.2, weight: .bold, design: .monospaced)).fixedSize()
                Text((kind == .output ? "≈" : "×") + shortTokens(Int64(count)))
                if let recent {
                    Text(recent.status).lineLimit(1)
                        .foregroundStyle(recent.failure != nil ? TeamInstrumentTheme.stop : Color.secondary)
                        .help(elapsed.map { "\($0) 秒前" } ?? "")
                }
            }.font(.system(size: font - 1, weight: .medium, design: .monospaced)).foregroundStyle(.primary)
            Canvas { ctx, size in
                let now = Date()
                var bars = Path()
                for bucket in 0..<16 {
                    let amount = items.reduce(0) { n, item in
                        let age = now.timeIntervalSince(item.at)
                        return n + (age >= Double(15 - bucket) * 4 && age < Double(16 - bucket) * 4 ? 1 : 0)
                    }
                    if amount > 0 {
                        let v = min(size.height, 1.3 + CGFloat(amount) * 1.7)
                        bars.addRect(CGRect(x: size.width - CGFloat(16 - bucket) * 3.3, y: size.height - v, width: 2.1, height: v))
                    }
                }
                ctx.fill(Path(CGRect(x: 0, y: size.height - 0.45, width: size.width, height: 0.45)), with: .color(TeamInstrumentTheme.quiet.opacity(0.65)))
                ctx.fill(bars, with: .color(ink))
            }.frame(width: min(layout.cardWidth * 0.64, 136), height: tiny ? 4 : 7).accessibilityHidden(true)
            if kind == .route {
                Text(lanes.isEmpty ? "等待连接" : "\(lanes.filter(\.running).count) 路活跃").foregroundStyle(TeamInstrumentTheme.annotation)
            } else if kind == .output {
                Text(outputRate > 0 ? "≈ \(outputRate.formatted(.number.precision(.fractionLength(0)))) tok/s" : "等待输出").foregroundStyle(TeamInstrumentTheme.annotation)
            } else if targets.isEmpty {
                Text(recent?.name ?? kind.title).lineLimit(1).truncationMode(.middle).foregroundStyle(TeamInstrumentTheme.annotation)
            } else {
                ForEach(Array(targets.prefix(rows).enumerated()), id: \.offset) { i, target in
                    HStack(spacing: tiny ? 4 : 7) {
                        Text(String(format: "%02d", i + 1)).font(.system(size: font - 1, design: .monospaced)).foregroundStyle(TeamInstrumentTheme.annotation)
                        Text(target).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(selected && i == 0 ? Color.primary : TeamInstrumentTheme.annotation)
                            .fontWeight(selected && i == 0 ? .semibold : .regular)
                    }.overlay(alignment: .leading) {
                        if selected && i == 0 { Rectangle().fill(ink).frame(width: 1.6).offset(x: -4) }
                    }
                }
            }
        }
        .font(.system(size: font, design: .monospaced)).lineLimit(1)
        .padding(.horizontal, tiny ? 8 : 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxHeight: .infinity, alignment: .center)
        .background {
            shape.fill(LinearGradient(colors: [TeamInstrumentTheme.face, TeamInstrumentTheme.metal],
                startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: TeamInstrumentTheme.shadow.opacity(selected ? 0.36 : 0.21), radius: selected ? 4 : 2, x: 1.2, y: 2.2)
                .overlay {
                    if selected {
                        shape.fill(LinearGradient(colors: [ink.opacity(0.05), ink.opacity(0.20)], startPoint: .leading, endPoint: .trailing))
                    }
                }
        }
        .overlay {
            shape.stroke(ink.opacity(selected ? 0.87 : 0.38), lineWidth: selected ? 1.2 : 0.6)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(kind.title + "，已观察 " + String(count) + (kind == .output ? " Token" : " 次"))
        .help(([kind.title, "本机最近观察记录", String(count) + " 次"] + targets).joined(separator: " · "))
    }

    private func route(_ group: TeamRouteGroup, width: CGFloat, receipt: TeamDataPulse?) -> some View {
        let lane = group.lane
        let color = tint(lane)
        let driveState = TeamDriveState(lane), gearSize: CGFloat = width < 178 ? 13 : 16
        let signal = driveState.isFault ? TeamInstrumentTheme.stop : lane.running ? color : TeamInstrumentTheme.quiet
        let current = receipt.flatMap { TeamCircuitSignal.allowed($0, driveState) ? $0 : nil }
        let phase = current.flatMap { TeamCircuitSignal($0.stage) }
        let phaseColor = current?.api != nil && phase == .dispatch ? TeamInstrumentTheme.externalAPI : phase?.color
        let channel = channels[group.id] ?? (groups.firstIndex(where: { $0.id == group.id }) ?? 0) + 1
        let chat = lane.event.parentID ?? lane.event.taskID ?? ""
        let title = lane.event.isGatewayCall ? "API 网关" : conversationTitles[chat] ?? lane.conversationNumber(conversationNumbers) ?? "当前对话"
        return HStack(alignment: .top, spacing: 6) {
                Text(String(format: "%02d", channel)).font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(signal).padding(.horizontal, 4).padding(.vertical, 3)
                    .background(signal.opacity(lane.running ? 0.15 : 0.08), in: RoundedRectangle(cornerRadius: 2))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .top, spacing: 3) {
                        Text(title).font(.system(size: 11, weight: .semibold)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        if hostHand.engaged, hostHand.routeID == group.id {
                            Image(systemName: hostHand.action == .observe ? "eye" : "cursorarrow")
                                .font(.system(size: 8,weight:.semibold)).foregroundStyle(TeamHandInk.tint(hostHand.action))
                                .accessibilityLabel(hostHand.label)
                        }
                        Color.clear.frame(width: gearSize, height: gearSize)
                            .anchorPreference(key: TeamWheelAnchors.self, value: .bounds) { ["gear/" + group.id: $0] }
                            .accessibilityHidden(true)
                    }
                    Text((lane.event.accountID.flatMap { accountLabels[$0] } ?? compactAccountName(lane.account)) + " · " + teamDisplayModel(lane.event.model) + (lane.event.reasoningEffort.map { " · " + $0 } ?? ""))
                        .font(.system(size: 9)).foregroundStyle(TeamInstrumentTheme.annotation).lineLimit(1).minimumScaleFactor(0.8)
                    HStack {
                        Label(current.map { TeamCircuitSignal.caption($0.stage) } ?? (driveState == .working ? lane.state : driveState.title),
                              systemImage: phase?.symbol ?? driveState.symbol)
                            .foregroundStyle(phaseColor ?? signal)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        let stage = phase == .dispatch || driveState == .connecting ? 0 :
                            phase == .reply || phase == .cache || driveState == .complete ? 2 : driveState == .working ? 1 : -1
                        HStack(spacing: 3) {
                            ForEach(0..<3) { index in
                                Capsule().fill(index == stage ? (phaseColor ?? (index == 2 ? TeamInstrumentTheme.blue : signal)) : TeamInstrumentTheme.quiet.opacity(0.23))
                                    .frame(width: 10, height: 2.5)
                            }
                        }
                        .accessibilityLabel("请求、执行、回传")
                    }.font(.system(size: 8.5)).foregroundStyle(TeamInstrumentTheme.annotation)
                }
            }.padding(.vertical, 6).padding(.horizontal, 8).frame(maxWidth: .infinity, alignment: .leading)
                .modifier(TeamInstrumentPanel(tint: signal, engaged: lane.running))
                .overlay(alignment: .leading) { RoundedRectangle(cornerRadius: 1).fill(signal).frame(width: 4, height: 7).offset(x: -2) }
                .overlay(alignment: .trailing) { RoundedRectangle(cornerRadius: 1).fill(lane.running ? TeamInstrumentTheme.blue : TeamInstrumentTheme.quiet).frame(width: 4, height: 7).offset(x: 2) }
                .accessibilityElement(children: .combine)
                .accessibilityValue(driveState.title)
                .help([title, driveState.title, lane.conversationNumber(conversationNumbers), lane.event.gatewaySummary,
                       "线路 " + String(channel)].compactMap { $0 }.joined(separator: " · "))
    }

    private func outputStrip(width: CGFloat, height: CGFloat, compact: Bool, receipts: [String: TeamDataPulse]) -> some View {
        let states = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, TeamDriveState($0.lane)) })
        let marks = receipts.filter { key, p in
            states[key].map { TeamCircuitSignal.allowed(p,$0) } ?? false
        }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 3) {
                Image(systemName: "waveform.path")
                Text("数据处理核心")
                Spacer(minLength: 0)
                if width >= 173 {
                    TeamCoreKey(channels:channels, receipts:marks)
                }
                let unassigned = pulses.filter { $0.routeID == nil }.count
                if unassigned > 0 {
                    Text("?\(unassigned)").foregroundStyle(.orange)
                        .help("缺少明确请求归属的工具活动，保留本机工具记录")
                }
            }.font(.system(size: 10, weight: .semibold))
            TeamWheelInstruments(connections: lanes.filter { TeamDriveState($0) == .working }.count, outputRate: outputRate,
                groups: groups, activities: activities, events: events, receipts: marks, titles: conversationTitles, channels: channels, tint: tint,
                activeRouteID: activeRouteID, followTick: followTick, followRoutes: followRoutes, visibleMachines: visibleMachines,
                moving: animationEnabled).frame(height: height)
                .transformAnchorPreference(key: TeamWheelAnchors.self, value: .bounds) { value, anchor in value["core"] = anchor }
            TeamOutputRegister(rate: outputRate, tokens: TeamOutputRegister.total(for: lanes), compact: compact, moving: animationEnabled)
            if !compact {
                HStack(spacing:6) {
                    Text("工具 \(activities.count)")
                    if width>=240 { Text("文件 \(Set(activities.flatMap(\.targets)).count)") }
                }
                .font(.system(size: 8, design: .monospaced)).foregroundStyle(TeamInstrumentTheme.annotation).monospacedDigit()
            }
        }.padding(compact ? 4 : 6).frame(width: max(0, width - 5), alignment: .leading)
            .accessibilityElement(children: .contain)
    }
}

private struct TeamGaugeLiquid: View, Animatable {
    var fraction: Double
    var shape: Path
    var bounds: CGRect
    var color: Color
    var animatableData: Double { get { fraction } set { fraction = newValue } }

    var body: some View {
        Canvas { context, _ in
            guard fraction > 0 else { return }
            context.clip(to: shape)
            let top = bounds.maxY - bounds.height * min(0.96, fraction)
            var water = Path()
            water.move(to: CGPoint(x: bounds.minX, y: bounds.maxY))
            for step in 0...36 {
                let x = bounds.minX + bounds.width * CGFloat(step) / 36
                let wave = sin(Double(step) * 0.32 + fraction * 17) * 0.6
                water.addLine(to: CGPoint(x: x, y: top + wave))
            }
            water.addLine(to: CGPoint(x: bounds.maxX, y: bounds.maxY))
            water.closeSubpath()
            context.fill(water, with: .linearGradient(Gradient(colors: [color.opacity(0.42), color.opacity(0.78)]),
                startPoint: CGPoint(x: 0, y: top), endPoint: CGPoint(x: 0, y: bounds.maxY)))
            for index in 0..<3 {
                let x = bounds.minX + CGFloat(index + 1) * bounds.width / 4
                var reflection = Path()
                reflection.move(to: CGPoint(x: x, y: bounds.minY))
                reflection.addLine(to: CGPoint(x: x - 2, y: bounds.maxY))
                context.stroke(reflection, with: .color(.white.opacity(index == 0 ? 0.34 : 0.12)), lineWidth: index == 0 ? 2 : 1)
            }
        }
    }
}

private struct TeamWheelInstruments: View {
    var connections: Int
    var outputRate: Double
    var groups: [TeamRouteGroup]
    var activities: [TeamToolActivity]
    var events: [RouteEvent]
    var receipts: [String:TeamDataPulse]
    var titles: [String: String]
    var channels: [String: Int]
    var tint: (TeamRouteLane) -> Color
    var activeRouteID: String?
    var followTick: Int
    var followRoutes: Bool
    var visibleMachines: Set<String>
    var moving: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let work = activities.filter { Date().timeIntervalSince($0.at) < 15 }.reduce(0.0) {
            $0 + $1.workWeight / 3 * exp(-max(0, Date().timeIntervalSince($1.at)) / 6)
        }
        GeometryReader { area in
            let geometry = TeamInstrumentGeometry(frame: CGRect(origin: .zero, size: area.size))
            let circle = CGRect(x: geometry.center.x - geometry.radius, y: geometry.center.y - geometry.radius,
                                width: geometry.radius * 2, height: geometry.radius * 2)
            let coneFrame = geometry.cone
            let cone = TeamReturnChamber(frame: coneFrame).path
            ZStack {
                Canvas { context, _ in TeamVesselInk.draw(context,geometry:geometry,dark:scheme == .dark) }
                TeamGaugeLiquid(fraction: min(1, work / 12), shape: Path(ellipseIn: circle), bounds: circle, color: TeamInstrumentTheme.amber)
                    .animation(reduceMotion || !moving ? nil : .easeOut(duration: 0.5), value: work)
                TeamGaugeLiquid(fraction: min(1, max(0, outputRate) / 500), shape: cone, bounds: coneFrame, color: TeamInstrumentTheme.blue)
                    .animation(reduceMotion || !moving ? nil : .easeOut(duration: 0.75), value: outputRate)
                Canvas { context, size in
                    let height = size.height
                    let center = geometry.center, roundFrame = circle
                    let recent = events.filter { Date().timeIntervalSince($0.at) < 60 }
                    let input = recent.reduce(Int64(0)) { $0 + ($1.tokens?.input ?? 0) }
                    let cached = recent.reduce(Int64(0)) { $0 + ($1.tokens?.cached ?? 0) }
                    let output = recent.reduce(Int64(0)) { $0 + ($1.tokens?.output ?? 0) }
                    let cacheLabel = input > 0 ? "缓存 " + String(Int(min(1, Double(cached) / Double(input)) * 100)) + "%" : "等待用量回执"
                    context.draw(Text(String(connections)).font(.system(size: min(19, max(11, geometry.radius)), weight: .light, design: .monospaced)).foregroundColor(.primary.opacity(0.8)), at: CGPoint(x: center.x, y: center.y - 4))
                    if geometry.radius>=12 { context.draw(Text("执行").font(.system(size: 6.5)).foregroundColor(TeamInstrumentTheme.annotation), at: CGPoint(x: center.x, y: center.y + min(9,geometry.radius*0.43))) }
                    let pending = activities.filter(\.isPending).count
                    if height < 102 {
                        // In shallow panels the now-clear left side can carry the readouts without covering the glass.
                        let cache = input > 0 ? String(Int(min(1, Double(cached)/Double(input))*100)) + "%" : "—"
                        let rows: [(String, Color)] = [
                            ("入 " + (input > 0 ? shortTokens(input) : "—"), TeamInstrumentTheme.amber),
                            ("待返 " + String(pending), TeamInstrumentTheme.annotation),
                            ("缓存 " + cache, TeamInstrumentTheme.annotation),
                            ("60秒出 " + shortTokens(output), TeamInstrumentTheme.annotation)]
                        for (i, row) in rows.enumerated() {
                            context.draw(Text(row.0).font(.system(size: 6.5, design: .monospaced)).foregroundColor(row.1),
                                         at: CGPoint(x: 1, y: height*(0.14 + 0.235*Double(i))), anchor: .leading)
                        }
                    } else {
                        context.draw(Text(cacheLabel).font(.system(size: 6.5, design: .monospaced)).foregroundColor(TeamInstrumentTheme.annotation), at: CGPoint(x: center.x, y: max(10, roundFrame.minY - (geometry.compact ? 10 : 20))))
                        context.draw(Text((geometry.compact ? "入 " : "输入 ") + (input > 0 ? shortTokens(input) : "—")).font(.system(size: 7, design: .monospaced)).foregroundColor(TeamInstrumentTheme.amber), at: CGPoint(x: 3, y: geometry.compact ? 0 : 6), anchor: .topLeading)
                        context.draw(Text((geometry.compact ? "待返 " : "工具待返 ") + String(pending)).font(.system(size: 7, design: .monospaced)).foregroundColor(TeamInstrumentTheme.annotation), at: CGPoint(x: 1, y: height*0.51), anchor: .leading)
                        context.draw(Text(geometry.compact ? "出 " + shortTokens(output) : "近60秒 " + shortTokens(output) + " 输出").font(.system(size: 7, design: .monospaced)).foregroundColor(TeamInstrumentTheme.annotation), at: CGPoint(x: coneFrame.midX, y: min(height - 7, coneFrame.maxY + 12)))
                    }
                }
            }.overlay(alignment: .topLeading) {
                GeometryReader { area in
                    let tower = TeamInstrumentGeometry(frame: CGRect(origin: .zero, size: area.size)).rack
                    ScrollViewReader { scroll in
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                                    let chat = group.lane.event.parentID ?? group.lane.event.taskID ?? ""
                                    let title = group.lane.event.isGatewayCall ? "API 网关" : titles[chat] ?? "线路 " + String(index + 1)
                                    let color = tint(group.lane)
                                    TeamMechanismCassette(number: channels[group.id] ?? index + 1, title: title,
                                        state: TeamDriveState(group.lane), tint: color, receipt: receipts[group.id],
                                        compact: tower.width < 96 || area.size.height < 150)
                                        .id(group.id)
                                        .anchorPreference(key: TeamWheelAnchors.self, value: .bounds) { ["machine/" + group.id: $0] }
                                }
                            }.padding(.horizontal, 1)
                        }.scrollIndicators(.hidden)
                            .onChange(of: followTick) { _, _ in
                                guard followRoutes, let id = activeRouteID, !visibleMachines.contains(id) else { return }
                                if reduceMotion { scroll.scrollTo(id, anchor: .center) }
                                else { withAnimation(.easeOut(duration: 0.24)) { scroll.scrollTo(id, anchor: .center) } }
                            }
                    }.frame(width: tower.width, height: tower.height)
                        .offset(x: tower.minX, y: tower.minY)
                }
            }.accessibilityElement(children: .contain)
                .accessibilityLabel("数据处理核心，正在执行 \(connections) 路，工具待返 \(activities.filter(\.isPending).count) 次，预估输出 \(Int(outputRate)) Token 每秒")
                .help("齿圈只随执行转动。金色顺行代表派发，蓝色逆行代表回传，绿色菱形代表缓存回执；同编号卡片同步指示。圆罐与三角罐分别显示近期工具活跃度与输出速度。\n" + groups.map { group in (group.lane.event.isGatewayCall ? "API 网关" : titles[group.lane.event.parentID ?? group.lane.event.taskID ?? ""] ?? "当前对话") + " · " + group.lane.state }.joined(separator: "\n"))
        }
    }
}

struct TeamWheelAnchors: PreferenceKey {
    static var defaultValue: [String: Anchor<CGRect>] = [:]
    static func reduce(value: inout [String: Anchor<CGRect>], nextValue: () -> [String: Anchor<CGRect>]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct TeamWheelOrbit: AnimatableModifier {
    var angle: Double
    let geometry: TeamWheelGeometry
    var animatableData: Double { get { angle } set { angle = newValue } }
    func body(content: Content) -> some View {
        content.rotationEffect(.degrees(angle)).position(geometry.point(angle))
    }
}

private struct TeamWheelSlotShape: Shape {
    let radius: CGFloat
    let halfAngle: Double
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX - radius, y: rect.midY)
        let inner = radius - rect.width / 2 + 3
        let outer = radius + rect.width / 2 - 2
        var p = Path()
        p.addArc(center: center, radius: outer, startAngle: .radians(-halfAngle), endAngle: .radians(halfAngle), clockwise: false)
        p.addArc(center: center, radius: inner, startAngle: .radians(halfAngle), endAngle: .radians(-halfAngle), clockwise: true)
        p.closeSubpath()
        return p
    }
}


private struct TeamWheelDial: View, Equatable {
    var size: CGSize
    @Environment(\.colorScheme) private var scheme
    static func == (left: Self, right: Self) -> Bool { left.size == right.size }
    var body: some View {
        let dark = scheme == .dark
        let layout = TeamWheelGeometry(size: size)
        Canvas { context, _ in
            let inner = layout.radius - layout.cardWidth / 2 - 3
            let cardEdge = layout.radius + layout.cardWidth / 2
            let wheel = layout.center, wall = layout.receiverCenter
            let ink = Color.primary
            let face = TeamInstrumentTheme.face
            let extent = asin(min(0.95, (size.height / 2 + 32) / max(1, inner - 15))) * 180 / .pi + 2
            func arc(_ at: CGPoint, _ radius: CGFloat) -> Path {
                var p = Path()
                p.addArc(center: at, radius: radius, startAngle: .degrees(-extent), endAngle: .degrees(extent), clockwise: false)
                return p
            }
            func ring(_ at: CGPoint, _ r: CGFloat, _ width: CGFloat, _ color: Color) {
                context.stroke(arc(at, r), with: .color(color), lineWidth: width)
            }
            // 同一光源照亮内侧斜面；边缘投影沿法线渐隐，纸面中央透出原有点阵。
            func bevel(_ at: CGPoint, _ r: CGFloat, _ outer: Bool) {
                let sign: CGFloat = outer ? 1 : -1
                let stops: [(CGFloat, Double)] = [(0,0.26),(0.13,0.20),(0.31,0.105),(0.55,0.045),(0.80,0.012),(1,0)]
                let width: CGFloat = 7.0
                let ramp = Gradient(stops: stops.map { pos, alpha in
                    Gradient.Stop(color: .black.opacity(dark ? min(1,alpha * 1.6) : alpha), location: outer ? pos : 1-pos)
                }.sorted { $0.location < $1.location })
                let near = outer ? r : r - width
                context.stroke(arc(at, near + width/2), with: .radialGradient(ramp, center: at, startRadius: near, endRadius: near + width), lineWidth: width)
                ring(at, r, 0.75, ink.opacity(0.44))
                ring(at, r - sign * 0.80, 1.05, .white.opacity(dark ? 0.24 : 0.96))
                ring(at, r - sign * 1.75, 0.55, ink.opacity(0.12))
            }
            ring(wheel, (inner + layout.emitterRadius) / 2, layout.emitterRadius - inner, face)
            ring(wheel, (cardEdge + layout.emitterRadius) / 2, layout.emitterRadius - cardEdge, TeamInstrumentTheme.metal)
            ring(wheel, inner - 6.0, 12, TeamInstrumentTheme.metal)
            bevel(wheel, inner - 12, false)
            for k in 0..<3 { ring(wheel, inner - 7 + CGFloat(k) * 1.2, 0.48, ink.opacity(k == 0 ? 0.38 : 0.18)) }
            var holes=Path()
            for tick in -Int(ceil(extent))...Int(ceil(extent)) where tick.isMultiple(of:3) {
                let p=layout.point(Double(tick),radius:inner-1.3)
                holes.addRoundedRect(in:CGRect(x:p.x-1.3,y:p.y-0.75,width:2.6,height:1.5),cornerSize:CGSize(width:0.4,height:0.4))
            }
            context.stroke(holes,with:.color(ink.opacity(0.30)),lineWidth:0.52)
            ring(wheel, cardEdge + 1.6, 0.7, ink.opacity(0.25))
            bevel(wheel, layout.emitterRadius, true)
            let r = layout.receiverRadius
            ring(wall, r + 2.7, 6.2, TeamInstrumentTheme.metal)
            bevel(wall, r, false)
            ring(wall, r + 2.1, 0.68, TeamInstrumentTheme.blue.opacity(0.67))
            ring(wall, r + 4.1, 0.5, ink.opacity(0.36))
            bevel(wall, r + 5.4, true)
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}
