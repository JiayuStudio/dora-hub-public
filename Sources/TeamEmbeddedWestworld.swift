import SwiftUI
import AppKit

struct TeamFlowTracker {
    private struct ToolState {
        let returned, ended: Bool
    }
    private var initialized = false
    private var tools: [String: ToolState] = [:]
    private var events: [String: RouteEvent] = [:]
    private var texts: [String: Int] = [:]
    private var dispatched: [String: Date] = [:]

    static func owner(_ nextEvents:[RouteEvent],thread: String?, at: Date, turn: String? = nil, request: String? = nil) -> RouteEvent? {
        if let request { return nextEvents.first { $0.id == request } }
        guard let thread else { return nil }
        let eligible = nextEvents.filter {
            ($0.startedAt ?? $0.openedAt ?? $0.at) <= at && !$0.operation.contains("审核") &&
            (!["completed", "failed", "interrupted"].contains($0.phase) || $0.at.addingTimeInterval(1) >= at)
        }
        let exact = eligible.filter { $0.taskID == thread }
        var candidates = exact.isEmpty ? eligible.filter { $0.parentID == thread } : exact
        if let turn { candidates = candidates.filter { $0.turnID == turn } }
        return candidates.count == 1 ? candidates[0] : nil
    }

    mutating func update(tools nextTools: [TeamToolActivity], events nextEvents: [RouteEvent], outputs: [TeamOutputActivity], now: Date = Date()) -> [TeamDataPulse] {
        defer {
            tools = Dictionary(uniqueKeysWithValues: nextTools.map { ($0.id, ToolState(returned: $0.returned, ended: $0.executionEnded)) })
            events = Dictionary(uniqueKeysWithValues: nextEvents.map { ($0.id, $0) })
            texts = Dictionary(uniqueKeysWithValues: outputs.map { ($0.id, $0.bytesReceived ?? $0.text.utf8.count) })
            initialized = true
        }
        guard initialized else { return [] }
        dispatched = dispatched.filter { $0.value > now }
        var pulses: [TeamDataPulse] = []
        for tool in nextTools {
            let previous = tools[tool.id]
            let began = previous == nil && now.timeIntervalSince(tool.at) < 8
            let apiReceipt = tool.apiHTTP != nil && previous?.returned != true &&
                now.timeIntervalSince(tool.returnedAt ?? tool.at) < 8
            let returned = tool.returned && (began || previous?.returned == false || apiReceipt)
            let ended = tool.executionEnded && !tool.returned && (began || previous?.ended == false)
            guard began || returned || ended else { continue }
            let route = Self.owner(nextEvents,thread: tool.threadID, at: tool.at, turn: tool.turnID, request: tool.routeID)
            if began {
                pulses.append(TeamDataPulse(stage: .toolCall, threadID: tool.threadID, routeID: route?.id, toolKind: tool.kind, at: now, hostAction: tool.hostAction))
            }
            if returned || ended {
                let at = began ? now.addingTimeInterval(0.55) : now
                let success = returned && tool.failure == nil
                pulses.append(TeamDataPulse(stage: success ? .toolReturn : .failed, threadID: tool.threadID, routeID: route?.id,
                                          toolKind: tool.kind, at: at, writtenFiles: success ? tool.writtenFiles : [],
                                          detail: success ? nil : tool.status))
            }
            for path in tool.apiPaths {
                // 原生日志未记录 JuAPI 审批之后的发出时刻。收到 HTTP 回执后再补播派发。
                if began || apiReceipt {
                    dispatched[path.id] = now.addingTimeInterval(0.55)
                    pulses.append(TeamDataPulse(stage: .toolCall, threadID: tool.threadID, toolKind: tool.kind, at: now, api: path))
                }
                if returned || ended {
                    let at = max(now, dispatched[path.id] ?? now)
                    let success = returned && tool.failure == nil && (tool.apiHTTP.map { (200..<300).contains($0) } ?? true)
                    pulses.append(TeamDataPulse(stage: success ? .toolReturn : .failed, threadID: tool.threadID, toolKind: tool.kind, at: at, api: path))
                }
            }
        }
        for event in nextEvents {
            let previous = events[event.id]
            let thread = event.parentID ?? event.taskID
            let path = event.externalAPIPath
            if previous == nil, now.timeIntervalSince(event.openedAt ?? event.at) < 8, !event.apiFailureWithoutReceipt {
                if let path { dispatched[path.id] = now.addingTimeInterval(0.55) }
                pulses.append(TeamDataPulse(stage: .request, threadID: thread, routeID: event.id, at: now, api: path))
            }
            let receipt = max(now, path.flatMap { dispatched[$0.id] } ?? now)
            if (previous?.phase == "connecting" || (path != nil && previous == nil)),
               event.phase == "streaming", now.timeIntervalSince(event.at) < 8 {
                pulses.append(TeamDataPulse(stage: .connected, threadID: thread, routeID: event.id, at: receipt, api: path))
            }
            if previous?.phase != event.phase, RouteEvent.terminalPhases.contains(event.phase), now.timeIntervalSince(event.at) < 8 {
                pulses.append(TeamDataPulse(stage: event.phase == "completed" ? .completed : .failed,
                    threadID: thread, routeID: event.id, at: receipt, api: path))
            }
            if let usage = event.tokens, previous?.tokens != usage, now.timeIntervalSince(event.at) < 8 {
                let inputDelta = usage.input - (previous?.tokens?.input ?? 0)
                if inputDelta > 0 { pulses.append(TeamDataPulse(stage: .input, threadID: thread, routeID: event.id, amount: inputDelta, at: now)) }
                let cacheDelta = usage.cached - (previous?.tokens?.cached ?? 0)
                if cacheDelta > 0 { pulses.append(TeamDataPulse(stage: .cache, threadID: thread, routeID: event.id, amount: cacheDelta, at: now.addingTimeInterval(0.25))) }
            }
        }
        for output in outputs where now.timeIntervalSince(output.at) < 8 {
            let delta = (output.bytesReceived ?? output.text.utf8.count) - (texts[output.id] ?? 0)
            if delta > 0 {
                let exact = nextEvents.first { $0.id == output.id }
                let route = exact ?? Self.owner(nextEvents,thread: output.threadID, at: output.at)
                let path = exact?.externalAPIPath
                let at = max(now, path.flatMap { dispatched[$0.id] } ?? now)
                pulses.append(TeamDataPulse(stage: .text, threadID: output.threadID, routeID: route?.id, amount: Int64(delta), at: at, api: path))
            }
        }
        return pulses
    }
}

@MainActor final class TeamActivityMonitor: ObservableObject {
    @Published private(set) var activities: [TeamToolActivity] = []
    @Published private(set) var outputs: [TeamOutputActivity] = []
    @Published private(set) var active = false
    @Published private(set) var lanes: [TeamRouteLane] = []
    @Published private(set) var outputRate = 0.0
    @Published private(set) var rateHistory: [Double] = []
    @Published private(set) var streamingAvailable = false
    @Published private(set) var pulses: [TeamDataPulse] = []
    @Published private(set) var events: [RouteEvent] = []
    @Published private(set) var apiActivity: [TeamAPIActivity] = []
    @Published private(set) var hostHand = TeamHandSnapshot.idle
    private var handTracker = TeamHandTracker()
    private var flow = TeamFlowTracker()
    private var buffer = TeamFlowBuffer()
    private let reader = TeamActivityReader()
    private weak var routes: RouteMonitor?
    private var timer: Timer?
    private var polling: Task<Void, Never>?
    private var generation = UUID()
    private var paths: [String: URL] = [:]
    private var lastPathRead = Date.distantPast
    private var lastStreamRead = Date.distantPast
    private var feed = TeamRouteFeed()
    private var gatewayFeed = TeamRouteFeed(profile: TeamGatewaySettings.profile)
    private var rates = TeamOutputRates()
    private var stopRequest: URLRequest?
    private var session: URLSession?

    init(routes: RouteMonitor) { self.routes = routes }
    deinit { timer?.invalidate(); polling?.cancel(); session?.invalidateAndCancel() }

    func start() {
        guard timer == nil else { return }
        generation = UUID()
        flow = TeamFlowTracker()
        handTracker = TeamHandTracker(); hostHand = .idle
        buffer = TeamFlowBuffer()
        pulses = []
        active = true
        session = URLSession(configuration: .ephemeral)
        let value = Timer(timeInterval: ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        timer = value
        RunLoop.main.add(value, forMode: .common)
        poll()
    }

    func stop() {
        active = false
        hostHand = .idle; handTracker = TeamHandTracker()
        generation = UUID()
        timer?.invalidate(); timer = nil
        polling?.cancel(); polling = nil
        session?.invalidateAndCancel(); session = nil
        if let request = stopRequest {
            Task { _ = try? await URLSession.shared.data(for: request) }
        }
        stopRequest = nil
    }

    private func poll() {
        guard active, polling == nil, let routes, let launcher = routes.launcher else { return }
        let now = Date()
        let home = launcher.sessions.sharedHome
        let port = managedRoutePort(routes.root)
        let reading = port.flatMap { readTeamRouteSnapshot(routes.root, port: $0) }
        _ = feed.update(port: port, reading: reading, now: now)
        let gatewayPort = Int(TeamGatewaySettings.port)
        let gateway = readTeamRouteSnapshot(routes.root, port: gatewayPort, profile: TeamGatewaySettings.profile)
        _ = gatewayFeed.update(port: gatewayPort, reading: gateway, now: now)
        lanes = (feed.connections(now: now) + gatewayFeed.connections(now: now)).sorted {
            ($0.event.openedAt ?? $0.event.at, $0.id) < ($1.event.openedAt ?? $1.event.at, $1.id)
        }
        let measured = lanes.filter(\.running)
        outputRate = rates.measure(measured.map(\.event), now: now).values.reduce(0, +)
        rateHistory.append(outputRate)
        rateHistory = Array(rateHistory.suffix(ProcessInfo.processInfo.isLowPowerModeEnabled ? 60 : 240))
        let ids = Set(feed.receipts.filter { now.timeIntervalSince($0.at) < 180 || ["connecting", "streaming"].contains($0.phase) }
            .flatMap { [$0.taskID, $0.parentID].compactMap { $0 } })
        let refreshPaths = Set(paths.keys) != ids || now.timeIntervalSince(lastPathRead) > 10
        let knownPaths = paths
        let epoch = generation
        var request: URLRequest?
        if let port, streamingAvailable || now.timeIntervalSince(lastStreamRead) >= 5,
           let token = try? String(contentsOf: launcher.sessions.library.paths(officialMultiProfile).bridgeToken, encoding: .utf8),
           let url = URL(string: "http://127.0.0.1:\(port)/v1/activity-output") {
            var value = URLRequest(url: url, timeoutInterval: 0.7)
            value.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request = value
            value.httpMethod = "DELETE"
            stopRequest = value
            lastStreamRead = now
        }
        let session = self.session
        polling = Task { [weak self] in
            let found = refreshPaths ? await Task.detached(priority: .utility) { localActivityPaths(home, ids: ids) }.value : knownPaths
            guard let self, !Task.isCancelled, epoch == generation else { return }
            defer { if epoch == generation { polling = nil } }
            paths = found
            if refreshPaths { lastPathRead = now }
            let tools = await reader.poll(paths: found)
            let recorded = await reader.outputs
            var streamed: [TeamOutputActivity] = []
            if let request, let session, let (data, response) = try? await session.data(for: request) {
                streamingAvailable = (response as? HTTPURLResponse)?.statusCode == 200
                if streamingAvailable { streamed = (try? JSONDecoder().decode([TeamOutputActivity].self, from: data)) ?? [] }
            }
            guard !Task.isCancelled, active, epoch == generation else { return }
            if activities != tools { activities = tools }
            let unique = recorded.filter { message in
                !streamed.contains { $0.threadID == message.threadID && abs($0.at.timeIntervalSince(message.at)) < 30 &&
                    ($0.text.contains(message.text) || message.text.hasSuffix($0.text)) }
            }
            let observed = Array((unique + streamed).sorted { $0.at < $1.at }.suffix(20))
            let routeEvents = (feed.receipts + gatewayFeed.receipts).sorted { ($0.openedAt ?? $0.at) > ($1.openedAt ?? $1.at) }
            let observedTools = tools.filter { found[$0.threadID] != nil }
            let clock = Date()
            let additions = flow.update(tools: observedTools, events: routeEvents, outputs: observed, now: clock)
            let hand = handTracker.update(observedTools, now: clock,
                                          deployAfterJet: additions.contains { $0.hostAction == .operate }) { call in
                TeamFlowTracker.owner(routeEvents,thread:call.threadID,at:call.at,turn:call.turnID,request:call.routeID)?.id
            }
            if hand != hostHand { hostHand = hand }
            let nextPulses = buffer.update(additions, now: clock)
            if pulses != nextPulses { pulses = nextPulses }
            let nextAPI = TeamAPIActivity.read(lanes: lanes, tools: observedTools, now: clock, gatewayReceipts: gatewayFeed.receipts)
            if apiActivity != nextAPI { apiActivity = nextAPI }
            events = routeEvents
            if outputs != observed { outputs = observed }
        }
    }
}

@MainActor final class TeamWestworldPresentation: NSObject, NSWindowDelegate {
    private weak var routes: RouteMonitor?
    private(set) var window: NSWindow?
    private var previewVisible = false
    private var expandedVisible = false
    private var paused = false
    let activity: TeamActivityMonitor
    let review: TeamReviewActivityMonitor

    init(routes: RouteMonitor) {
        self.routes = routes
        activity = TeamActivityMonitor(routes: routes)
        review = TeamReviewActivityMonitor(root: routes.root)
    }

    func setPreviewVisible(_ visible: Bool) {
        guard previewVisible != visible else { return }
        previewVisible = visible
        updateObservation()
    }

    private func updateObservation() {
        let shouldRun = !paused && (previewVisible || expandedVisible)
        guard shouldRun != activity.active else { return }
        if shouldRun {
            activity.start()
            review.start()
        } else {
            activity.stop()
            review.stop()
        }
    }

    private func togglePause() {
        paused.toggle()
        updateObservation()
    }

    func show(from source: NSWindow?) {
        guard let routes else { return }
        // The quota panel is nonactivating. Only this explicit open action requests focus.
        NSApp.activate()
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            expandedVisible = true
            updateObservation()
            window.makeKeyAndOrderFront(nil)
            return
        }
        let screen = source?.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 820)
        let size = NSSize(width: min(1240, visible.width - 32), height: min(780, visible.height - 56))
        let frame = NSRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2 - 11,
                           width: size.width, height: size.height)
        let detail = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        detail.title = "Dora Hub Public · Westworld"
        detail.identifier = NSUserInterfaceItemIdentifier("TeamWestworldDetail")
        detail.contentMinSize = NSSize(width: min(760, size.width), height: min(550, size.height))
        detail.isReleasedWhenClosed = false
        detail.isRestorable = false
        detail.delegate = self
        let host = NSHostingView(rootView: TeamActivityStudio(routes: routes, activity: activity,
            reviewActivity: review, onTogglePause: { [weak self] in self?.togglePause() }).teamSkinScope())
        host.sizingOptions = []
        detail.contentView = host
        window = detail
        expandedVisible = true
        updateObservation()
        detail.makeKeyAndOrderFront(nil)
    }

    func windowDidMiniaturize(_ notification: Notification) {
        expandedVisible = false
        updateObservation()
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        expandedVisible = true
        updateObservation()
    }

    func windowWillClose(_ notification: Notification) {
        expandedVisible = false
        window?.contentView = nil
        window = nil
        updateObservation()
    }
}

@MainActor struct TeamEmbeddedWestworld: View {
    static let referenceSize = CGSize(width: 1240, height: 780)

    @ObservedObject var monitor: RouteMonitor
    @ObservedObject var activity: TeamActivityMonitor
    @ObservedObject var review: TeamReviewActivityMonitor
    @Environment(\.teamSkin) private var skin
    let width: CGFloat
    let height: CGFloat

    init(monitor: RouteMonitor, width: CGFloat, height: CGFloat) {
        self.monitor = monitor
        self.width = width
        self.height = height
        activity = monitor.westworld.activity
        review = monitor.westworld.review
    }

    static let captionHeight: CGFloat = 26

    static func preferredHeight(width: CGFloat) -> CGFloat {
        min(1, max(0, width) / referenceSize.width) * referenceSize.height + captionHeight
    }

    var body: some View {
        VStack(spacing: 4) {
            TeamActivityStudio(routes: monitor, activity: activity, reviewActivity: review)
                .westworldFit(width: width, height: max(0, height - Self.captionHeight))
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture(count: 2).onEnded { monitor.showWestworld() })
                .accessibilityAction(named: Text("打开 Westworld 放大窗口")) { monitor.showWestworld() }
                .accessibilityIdentifier("embedded-westworld")
                .help("双击打开 Westworld 放大窗口")
            HStack(spacing: 8) {
                let live = activity.lanes.filter(\.running)
                let label = activity.active ? (live.isEmpty ? "无活动线路" : "\(live.count) 路活动") : "已暂停"
                Label(label, systemImage: activity.active ? "waveform.path" : "pause")
                    .foregroundStyle(!activity.active || live.isEmpty ? Color.secondary : skin.blue)
                    .fixedSize()
                Spacer(minLength: 3)
                if let task = review.snapshot.task {
                    let stage = TeamReviewActivityRole(task.stage)
                    let node = review.snapshot.nodes.first { $0.role == stage }
                    Text(["R\(task.level)", stage?.title, node?.state.title].compactMap { $0 }.joined(separator: " · "))
                        .lineLimit(1)
                } else if let lane = live.first {
                    Text(lane.event.model).lineLimit(1).truncationMode(.middle).help(lane.event.model)
                }
            }.font(.system(size: 11, weight: .medium))
                .frame(height: Self.captionHeight - 4)
                .padding(.horizontal, 5)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("westworld-preview-status")
        }.frame(maxWidth: .infinity, alignment: .center)
    }
}

extension View {
    @MainActor func westworldFit(width: CGFloat, height: CGFloat) -> some View {
        let design = TeamEmbeddedWestworld.referenceSize
        let ratio = max(0, min(1, width / design.width, height / design.height))
        return frame(width: design.width, height: design.height)
            .clipped()
            .scaleEffect(ratio)
            .frame(width: design.width * ratio, height: design.height * ratio)
    }
}

struct TeamActivityStudio: View {
    @ObservedObject var routes: RouteMonitor
    @ObservedObject var activity: TeamActivityMonitor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var reviewActivity: TeamReviewActivityMonitor
    @Environment(\.teamSkin) private var skin
    @Environment(\.signalSkin) private var signalSkin
    @AppStorage("TeamWestworld.outputShare") private var outputShare = 0.30
    @AppStorage("TeamWestworld.summaryShare") private var summaryShare = 0.18
    @AppStorage("TeamWestworld.showOutput") private var showOutput = true
    @AppStorage("TeamWestworld.showSummary") private var showSummary = true
    private let ownsReview: Bool
    private let onTogglePause: (() -> Void)?

    init(routes: RouteMonitor, activity: TeamActivityMonitor, reviewActivity: TeamReviewActivityMonitor? = nil,
         onTogglePause: (() -> Void)? = nil) {
        self.routes = routes
        self.activity = activity
        ownsReview = reviewActivity == nil
        _reviewActivity = StateObject(wrappedValue: reviewActivity ?? TeamReviewActivityMonitor(root: routes.root))
        self.onTogglePause = onTogglePause
    }

    private var lanes: [TeamRouteLane] { activity.lanes }
    private var activities: [TeamToolActivity] { activity.activities }

    var body: some View {
        let graphite = signalSkin == .graphiteCoral
        let headerInk = graphite ? Color.secondary : TeamInstrumentTheme.annotation
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "waveform.path").font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(graphite ? SignalMaterial.coral : TeamInstrumentTheme.blue)
                    .frame(width: 29, height: 26)
                    .modifier(TeamCard(color: skin.blue, emphasized: true))
                    .accessibilityHidden(true)
                Text("Westworld").font(.system(size: 17, weight: .semibold, design: .rounded))
                HStack(spacing: 4) {
                    Circle().fill(activity.active ? (graphite ? SignalMaterial.coral : TeamInstrumentTheme.cache)
                                  : (graphite ? Color.secondary : TeamInstrumentTheme.quiet))
                        .frame(width: 5, height: 5)
                    Text(activity.active ? "实时" : "已暂停").font(.caption).foregroundStyle(headerInk)
                }.padding(.horizontal, 7).padding(.vertical, 3)
                    .background(graphite ? SignalMaterial.graphiteForeground.opacity(0.07) : TeamInstrumentTheme.glass, in: Capsule())
                Spacer(minLength: 4)
                Toggle(isOn: $showOutput) { Label("输出", systemImage: "sidebar.right") }
                    .toggleStyle(.button).font(.caption).accessibilityLabel("显示输出区")
                    .help(showOutput ? "隐藏输出区" : "显示输出区")
                Toggle(isOn: $showSummary) { Label("仪表", systemImage: "chart.bar.xaxis") }
                    .toggleStyle(.button).font(.caption).accessibilityLabel("显示底部仪表")
                    .help(showSummary ? "隐藏底部仪表" : "显示底部仪表")
                Text("\(lanes.filter { TeamDriveState($0) == .working }.count) 执行 · \(lanes.filter { TeamDriveState($0) == .connecting }.count) 连接")
                    .font(.caption.monospacedDigit()).foregroundStyle(headerInk)
                if let onTogglePause {
                    Button(activity.active ? "暂停" : "继续", systemImage: activity.active ? "pause" : "play",
                           action: onTogglePause)
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help(activity.active ? "暂停采集与动画" : "继续观察")
                }
            }.padding(.horizontal, 16).padding(.vertical, 9)
                .background(TeamTitleSurface())
            Divider()
            TeamAPIActivityStrip(entries: activity.apiActivity,
                packets: activity.pulses.filter { $0.api != nil }, active: activity.active && !reduceMotion)
            Divider()
            GeometryReader { geometry in
                let footerHeight = showSummary ? max(90, geometry.size.height * min(0.38, max(0.14, summaryShare))) : 0
                VStack(spacing: 0) {
                    mainScene.frame(height: max(100, geometry.size.height - footerHeight - (showSummary ? 8 : 0)))
                    if showSummary {
                        TeamStudioDivider(vertical: false, span: geometry.size.height, share: $summaryShare, reverse: true, maximum: 0.38)
                        TeamActivityMeters(activities: activities, lanes: lanes, rate: activity.outputRate, history: activity.rateHistory)
                            .frame(height: footerHeight)
                    }
                }
            }
            Divider()
            TeamReviewActivityRail(snapshot: reviewActivity.snapshot,
                active: activity.active, select: reviewActivity.select)
            if showSummary {
                HStack {
                    Text("\(lanes.filter(\.running).count) 路活跃 · 工具 \(activities.count)")
                    Spacer()
                    Text("金色派发").foregroundStyle(TeamInstrumentTheme.amber)
                    Text("蓝色回传").foregroundStyle(TeamInstrumentTheme.blue)
                    Text("绿色缓存").foregroundStyle(TeamInstrumentTheme.cache)
                    Text("紫色外部 API").foregroundStyle(TeamInstrumentTheme.externalAPI)
                }.font(.system(size: 10)).foregroundStyle(headerInk).padding(.horizontal, 16).padding(.vertical, 7)
            }
        }.background(TeamPaper())
            .onChange(of: activity.active, initial: true) { _, active in
                guard ownsReview else { return }
                if active { reviewActivity.start() }
                else { reviewActivity.stop() }
            }
            .onDisappear { if ownsReview { reviewActivity.stop() } }
    }

    private var mainScene: some View {
        GeometryReader { geometry in
            let vertical = geometry.size.width >= 620
            let extent = vertical ? geometry.size.width : geometry.size.height
            let outputSize = min(extent * 0.48, max(180, extent * min(0.48, max(0.25, outputShare))))
            let layout = vertical ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                TeamActivityWheel(lanes: lanes, activities: activities,
                    pulses: activity.pulses.filter { $0.api?.tool != true }, events: activity.events, conversationTitles: routes.conversationTitles,
                    accountLabels: Dictionary(uniqueKeysWithValues: routes.accounts.enumerated().map { index, account in
                        (account.id, routes.accountLabel(account, index: index))
                    }), conversationNumbers: routes.visibleConversationNumbers,
                    outputRate: activity.outputRate, animationEnabled: activity.active && !reduceMotion, hostHand: activity.hostHand, tint: tint)
                    .padding(10)
                    .frame(width: showOutput && vertical ? max(100, extent - outputSize - 8) : nil,
                           height: showOutput && !vertical ? max(100, extent - outputSize - 8) : nil)
                if showOutput {
                    TeamStudioDivider(vertical: vertical, span: extent, share: $outputShare, reverse: true, minimum: 0.25)
                    TeamActivityOutputView(outputs: activity.outputs, running: lanes.contains(where: \.running), streaming: activity.streamingAvailable,
                        paused: !activity.active, numbers: routes.visibleConversationNumbers, titles: routes.conversationTitles)
                        .frame(width: vertical ? outputSize : nil, height: vertical ? nil : outputSize)
                }
            }
        }
    }

    private func tint(_ lane: TeamRouteLane) -> Color {
        if lane.event.externalAPIPath != nil { return TeamInstrumentTheme.externalAPI }
        let index = routes.accounts.firstIndex { $0.id == lane.event.accountID } ?? 0
        return index.isMultiple(of: 2) ? TeamInstrumentTheme.amber : TeamInstrumentTheme.blue
    }
}

private struct TeamStudioDivider: View {
    var vertical: Bool
    var span: CGFloat
    @Binding var share: Double
    var reverse = false
    var minimum = 0.14
    var maximum = 0.48
    @State private var initial: Double?

    var body: some View {
        Rectangle().fill(Color.primary.opacity(0.07))
            .overlay { Capsule().fill(Color.primary.opacity(0.26)).frame(width: vertical ? 2 : 30, height: vertical ? 30 : 2) }
            .frame(width: vertical ? 8 : nil, height: vertical ? nil : 8)
            .contentShape(Rectangle())
            .onHover { inside in if inside { (vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push() } else { NSCursor.pop() } }
            .gesture(DragGesture(minimumDistance: 1).onChanged { value in
                if initial == nil { initial = share }
                let delta = (vertical ? value.translation.width : value.translation.height) / max(1, span)
                share = min(maximum, max(minimum, initial! + Double(delta) * (reverse ? -1 : 1)))
            }.onEnded { _ in initial = nil })
            .accessibilityLabel(vertical ? "调整输出区宽度" : "调整上下区域高度")
            .accessibilityValue("\(Int(share * 100))%")
            .accessibilityAdjustableAction { direction in share = min(maximum, max(minimum, share + (direction == .increment ? 0.03 : -0.03))) }
    }
}

private struct TeamActivityOutputView: View {
    var outputs: [TeamOutputActivity]
    var running: Bool
    var streaming: Bool
    var paused: Bool
    var numbers: [String: String]
    var titles: [String: String]
    @State private var follow = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("输出", systemImage: "text.alignleft").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(paused ? "已暂停" : streaming ? "实时流" : "本机记录").font(.system(size: 10)).foregroundStyle(TeamInstrumentTheme.annotation)
                Toggle("跟随", isOn: $follow).toggleStyle(.button).font(.system(size: 10))
            }.padding(.horizontal, 12).padding(.vertical, 9)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 17) {
                        if outputs.isEmpty {
                            Text(running ? "等待输出回传" : "等待新的模型输出").foregroundStyle(TeamInstrumentTheme.annotation).font(.callout)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 15)
                        }
                        ForEach(outputs) { output in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    if output.live && !paused {
                                        Image(systemName: "waveform").foregroundStyle(TeamInstrumentTheme.blue).accessibilityHidden(true)
                                    }
                                    if let id = output.threadID { Text(titles[id] ?? numbers[id] ?? "当前对话").lineLimit(1).truncationMode(.middle).help(numbers[id] ?? "") }
                                    Spacer()
                                    Text(output.live ? "输出中" : output.at.formatted(date: .omitted, time: .standard)).monospacedDigit()
                                }.font(.system(size: 10, weight: .medium)).foregroundStyle(TeamInstrumentTheme.annotation)
                                Text(output.text).font(.system(size: 12.5)).lineSpacing(4)
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }.padding(.leading, 9)
                                .overlay(alignment: .leading) {
                                    Rectangle().fill(output.live && !paused ? TeamInstrumentTheme.blue : TeamInstrumentTheme.quiet.opacity(0.27))
                                        .frame(width: output.live && !paused ? 2 : 1)
                                }.id(output.id)
                        }
                        Color.clear.frame(height: 1).id("output-bottom")
                    }.padding(12)
                }.onChange(of: outputs) { _, _ in if follow { proxy.scrollTo("output-bottom", anchor: .bottom) } }
            }
        }.background(TeamTitleSurface().opacity(0.78))
    }
}

private struct TeamActivityMeters: View {
    var activities: [TeamToolActivity]
    var lanes: [TeamRouteLane]
    var rate: Double
    var history: [Double]

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                readoutTitle("工具流", icon: "terminal", tint: TeamInstrumentTheme.amber)
                ForEach(Array(activities.prefix(3))) { item in
                    HStack {
                        Circle().fill(item.returned ? TeamInstrumentTheme.blue : TeamInstrumentTheme.amber).frame(width: 3, height: 3)
                        Text(item.kind.label).fontWeight(.medium)
                        Spacer(minLength: 0)
                        Text(item.returned ? "返回" : "派发").foregroundStyle(TeamInstrumentTheme.annotation)
                    }.font(.system(size: 10, design: .monospaced))
                }
            }.modifier(TeamReadoutFace(tint: TeamInstrumentTheme.amber))
            VStack(alignment: .leading, spacing: 6) {
                readoutTitle("调用率 / 15 秒", icon: "chart.bar", tint: TeamInstrumentTheme.amber)
                Canvas { context, size in
                    for index in 0..<15 {
                        let value = activities.filter { let age = Date().timeIntervalSince($0.at); return age >= Double(14 - index) && age < Double(15 - index) }.count
                        let height = min(size.height, CGFloat(value) * 8)
                        context.fill(Path(CGRect(x: CGFloat(index) * size.width / 15, y: size.height - max(1, height), width: max(1, size.width / 15 - 3), height: max(1, height))), with: .color(TeamInstrumentTheme.amber.opacity(value > 0 ? 0.85 : 0.15)))
                    }
                }.accessibilityLabel("近15秒工具调用 \(activities.filter { Date().timeIntervalSince($0.at) < 15 }.count) 次")
            }.modifier(TeamReadoutFace(tint: TeamInstrumentTheme.amber))
            VStack(alignment: .leading, spacing: 4) {
                readoutTitle("Token 流速", icon: "waveform.path", tint: TeamInstrumentTheme.blue)
                Canvas { context, size in
                    guard history.count > 1 else { return }
                    let peak = max(1, history.max() ?? 1)
                    var line = Path()
                    for (index, value) in history.enumerated() {
                        let point = CGPoint(x: size.width * CGFloat(index) / CGFloat(history.count - 1), y: size.height * (1 - value / peak))
                        if index == 0 { line.move(to: point) } else { line.addLine(to: point) }
                    }
                    var fill = line
                    fill.addLine(to: CGPoint(x: size.width, y: size.height))
                    fill.addLine(to: CGPoint(x: 0, y: size.height))
                    fill.closeSubpath()
                    context.fill(fill, with: .linearGradient(Gradient(colors: [TeamInstrumentTheme.blue.opacity(0.24), .clear]),
                        startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
                    context.stroke(line, with: .color(TeamInstrumentTheme.blue), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
                }.accessibilityHidden(true)
                Text("≈ \(rate.formatted(.number.precision(.fractionLength(0)))) tok/s").font(.system(size: 10, design: .monospaced)).frame(maxWidth: .infinity, alignment: .trailing)
            }.modifier(TeamReadoutFace(tint: TeamInstrumentTheme.blue))
            VStack(alignment: .leading, spacing: 6) {
                readoutTitle("处理状态", icon: "point.3.connected.trianglepath.dotted", tint: TeamInstrumentTheme.cache)
                Text(lanes.contains(where: { $0.event.phase == "streaming" }) ? "模型执行中" : lanes.contains(where: \.running) ? "连接中" : "等待请求")
                Text("\(lanes.filter(\.running).count) 路 · \(Set(activities.map(\.threadID)).count) 对话").foregroundStyle(TeamInstrumentTheme.annotation)
                if let tool = activities.first { Text(tool.targets.first ?? tool.kind.title).lineLimit(1).truncationMode(.middle).foregroundStyle(TeamInstrumentTheme.annotation) }
            }.font(.system(size: 10)).modifier(TeamReadoutFace(tint: TeamInstrumentTheme.cache))
        }.padding(12)
    }

    private func readoutTitle(_ title: String, icon: String, tint: Color) -> some View {
        Label { Text(title).foregroundStyle(TeamInstrumentTheme.annotation) }
            icon: { Image(systemName: icon).foregroundStyle(tint) }
            .font(.system(size: 10, weight: .semibold)).lineLimit(1)
    }
}

private struct TeamReadoutFace: ViewModifier {
    let tint: Color
    func body(content: Content) -> some View {
        content.padding(.horizontal, 9).padding(.vertical, 7)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .modifier(TeamCard(color: tint))
    }
}
