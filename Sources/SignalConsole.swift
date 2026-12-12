import AppKit
import SwiftUI

let signalAmber = Color(nsColor:.secondaryLabelColor)
let signalGood = Color(red:0.19,green:0.59,blue:0.40)
let signalModes = ["Online","Hybrid","Offline"]
let signalPanels = ["概览","请求记录","Token Bridge","任务","审核路由","用量情况","API 本地网关","本地模型","工具","资源","记忆"]
let doraPanels = ["MCP 与 Skills","OpenViking","Codex Side","日志与诊断","设置"]

@MainActor final class SignalData:ObservableObject {
    @Published var mode="" { didSet { SignalWindows.shared.setTeamMode(mode) } }
    @Published var inventory=ReviewJSON()
    @Published var resources=ReviewJSON()
    @Published var result=""
    @Published var message=""
    @Published var page="概览"
    @Published var busy=false
    private var timer:Task<Void,Never>?
    func start(){
        guard timer==nil else{return}
        timer=Task { [weak self] in
            while !Task.isCancelled{
                if let self {await self.refresh()}
                try? await Task.sleep(nanoseconds:6_000_000_000)
            }
        }
    }
    @Published private(set) var refreshError = ""
    private var refreshing = false
    private var refreshAgain = false
    func refresh() async {
        // Coalesce periodic ticks and mutations. Discard responses predating a write.
        if refreshing { refreshAgain = true; return }
        refreshing = true
        defer { refreshing = false }
        repeat {
            refreshAgain = false
            do {
                let pair = try await Task.detached(priority: .utility) {
                    (try ReviewDesk.request("signalInventory") as? ReviewJSON ?? [:],
                     try ReviewDesk.request("signalResources") as? ReviewJSON ?? [:])
                }.value
                if refreshAgain { continue }
                inventory = pair.0
                resources = pair.1
                let reported = pair.0["runMode"] as? String ?? ""
                let value = reported == "Private" ? "Offline" : reported
                if mode != value { mode = value }
                if !refreshError.isEmpty { refreshError = "" }
            } catch {
                if !refreshAgain { refreshError = error.localizedDescription }
            }
        } while refreshAgain && !Task.isCancelled
    }
    func call(_ op:String,_ args:ReviewJSON=[:],_ done:((Any)->Void)?=nil){
        guard !busy else{return};busy=true;message=""
        Task {
            do {let value=try await Task.detached {try ReviewDesk.request(op,args)}.value;done?(value);await refresh()}
            catch{message=error.localizedDescription}
            busy=false
        }
    }
}

@MainActor final class SignalWindows:NSObject,NSWindowDelegate {
    static let shared=SignalWindows()
    private var team: SignalTeamRuntime?
    private var quotaMenu: SignalQuotaMenu?
    private var memoryRetry: Task<Void, Never>?
    var hasQuotaMenu: Bool { quotaMenu != nil }
    func startMainServices() {
        guard quotaMenu == nil else { return }
        let runtime = teamRuntime(["Online", "Hybrid"].contains(data.mode))
        quotaMenu = SignalQuotaMenu(runtime.monitor)
        let root = AppPaths().root
        memoryRetry = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                SignalMemoryRuntime.flushPending(root)
                try? await Task.sleep(nanoseconds: 45_000_000_000)
            }
        }
        data.start()
    }
    func setTeamMode(_ mode:String) { team?.monitor.networkPermitted = ["Online","Hybrid"].contains(mode) }
    func teamRuntime(_ online:Bool) -> SignalTeamRuntime {
        if let team {return team}
        let runtime=SignalTeamRuntime(online:online)
        team=runtime
        return runtime
    }
    func stopTeam() { memoryRetry?.cancel(); quotaMenu?.stop(); team?.shutdown() }
    let data=SignalData()
    var desk:ReviewDesk {TeamReviewWindow.shared.desk}
    private var console:NSWindow?
    var hasOrdinaryWindow: Bool { console != nil || strip != nil }
    private var strip:NSPanel?
    private func panel(_ title:String,_ size:NSSize,_ floating:Bool)->NSPanel{
        let p=NSPanel(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled,.closable,.resizable,.nonactivatingPanel],backing:.buffered,defer:false)
        p.title=title;p.isReleasedWhenClosed=false;p.delegate=self;p.hidesOnDeactivate=false;p.becomesKeyOnlyIfNeeded=true
        p.isFloatingPanel=floating;p.level=floating ? .floating:.normal;p.collectionBehavior=[.fullScreenAuxiliary,.moveToActiveSpace]
        return p
    }
    private func installMenus() {
        guard NSApp.mainMenu == nil else { return }
        let bar = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            item.submenu = menu
            bar.addItem(item)
            return menu
        }
        let application = submenu("Dora Hub Public")
        application.addItem(withTitle: "关于Dora Hub Public", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        application.addItem(.separator())
        application.addItem(withTitle: "退出Dora Hub Public", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("编辑")
        for (label, action, key) in [("撤销", "undo:", "z"), ("剪切", "cut:", "x"), ("复制", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.addItem(withTitle: label, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let windows = submenu("窗口")
        let show = windows.addItem(withTitle: "显示主控制台", action: #selector(reopenConsole(_:)), keyEquivalent: "0")
        show.target = self
        let quota = windows.addItem(withTitle: "队伍额度", action: #selector(showQuotaMenu(_:)), keyEquivalent: "")
        quota.target = self
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = bar
        NSApp.windowsMenu = windows
    }
    @objc private func reopenConsole(_ sender: Any?) { showConsole() }
    @objc private func showQuotaMenu(_ sender: Any?) {
        startMainServices()
        quotaMenu?.togglePopover()
    }

    func showConsole(activate: Bool = true) {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        installMenus()
        let window: NSWindow
        if let console {
            window = console
        } else {
            window = SignalLaunch.mainWindow()
            window.delegate = self
            window.contentView = NSHostingView(rootView: SignalConsole(data: data, desk: desk).teamSkinScope())
            if !window.setFrameUsingName("SignalConsole35") { window.center() }
            console = window
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if !SignalLaunch.titleBarIsReachable(window.frame, on: NSScreen.screens.map({ $0.visibleFrame })) {
            window.center()
        }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        if activate {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        } else {
            window.orderBack(nil)
        }
        desk.observe()
        data.start()
    }
    func showRoute() {
        data.page = "审核路由"
        data.result = ""
        showConsole()
    }
    func showStrip(){
        if strip==nil {
            let p=panel("Dora Hub Public状态条",NSSize(width:610,height:45),true)
            p.minSize=NSSize(width:380,height:44);p.maxSize=NSSize(width:1400,height:106)
            p.titleVisibility = .hidden
            p.titlebarAppearsTransparent = true
            p.styleMask.insert(.fullSizeContentView)
            p.contentView=NSHostingView(rootView:SignalStrip(data:data,desk:desk).teamSkinScope())
            if !p.setFrameUsingName("SignalStrip35"),let s=NSScreen.main?.visibleFrame{p.setFrameTopLeftPoint(NSPoint(x:s.maxX-620,y:s.maxY-8))}
            if !SignalLaunch.titleBarIsReachable(p.frame, on: NSScreen.screens.map(\.visibleFrame)) { p.center() }
            strip=p
        }
        strip?.orderFront(nil);desk.observe();data.start()
    }
    func openLegacyLauncher() {
        guard let main = Bundle.main.executableURL else { return }
        let child = Process()
        child.executableURL = main
        child.arguments = ["--legacy-launcher"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch { data.message = error.localizedDescription }
    }
    func windowDidMove(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === strip {
            window.saveFrame(usingName: "SignalStrip35")
        }
    }

    func windowWillClose(_ n:Notification){
        guard let w=n.object as? NSWindow else{return}
        if w===console {w.saveFrame(usingName:"SignalConsole35");console=nil}
        if w===strip {w.saveFrame(usingName:"SignalStrip35");strip=nil}
        if !hasQuotaMenu && console==nil && strip==nil && TeamReviewWindow.shared.panel==nil {NSApp.terminate(nil)}
    }
}

struct SignalStrip:View {
    @ObservedObject var data:SignalData
    @ObservedObject var desk:ReviewDesk
    @Environment(\.signalSkin) private var skin
    var body:some View {
        HStack(spacing:12){
            SignalStripGrip()
            Image(systemName:"waveform.path").foregroundStyle(SignalMaterial.accent(for: skin) ?? signalAmber)
            Text(data.mode.isEmpty ? "连接中" : data.mode).bold()
            Divider()
            Text((reviewStates[reviewValue(desk.detail["state"])] ?? "无已选任务")+" · "+(reviewNames[reviewValue(desk.detail["stage"])] ?? "—")).lineLimit(1)
            Spacer()
            Text("RAM "+reviewValue(data.resources["freePercent"])+"% 空闲").font(.caption.monospacedDigit())
            Button {SignalWindows.shared.showConsole()} label:{Image(systemName:"rectangle.expand.vertical")}.accessibilityLabel("打开主控制台")
        }.padding(.leading, 66).padding(.trailing, 12).padding(.vertical, 7)
            .background(SignalSurface()).buttonStyle(.borderless)
    }
}

struct SignalStripGrip: View {
    var body: some View {
        Grid(horizontalSpacing: 3, verticalSpacing: 3) {
            ForEach(0..<3) { _ in
                GridRow {
                    Circle().frame(width: 3, height: 3)
                    Circle().frame(width: 3, height: 3)
                }
            }
        }
            .frame(width: 26, height: 27)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
            .overlay { SignalStripDragTarget() }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("拖动状态条")
    }
}

private struct SignalStripDragTarget: NSViewRepresentable {
    final class Grip: NSView {
        private var dragOffset: NSPoint?
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }

        override func mouseDown(with event: NSEvent) {
            dragOffset = event.locationInWindow
            NSCursor.closedHand.push()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let dragOffset else { return }
            let point = window.convertPoint(toScreen: event.locationInWindow)
            window.setFrameOrigin(NSPoint(x: point.x - dragOffset.x, y: point.y - dragOffset.y))
        }

        override func mouseUp(with event: NSEvent) {
            guard dragOffset != nil else { return }
            dragOffset = nil
            NSCursor.pop()
        }
    }

    func makeNSView(context: Context) -> Grip { Grip() }
    func updateNSView(_ view: Grip, context: Context) {}
}

struct SignalConsole:View {
    @ObservedObject var data:SignalData
    @ObservedObject var desk:ReviewDesk
    @Environment(\.signalSkin) private var skin
    @State private var teamSheet: SignalTeamCommand?
    @State private var focusID: String?
    @State private var issuesOnly = false
    @StateObject private var mcp = DoraMCPModel()
    private var graphite: Bool { skin == .graphiteCoral }
    private var meterColor: Color { SignalMaterial.accent(for: skin) ?? signalGood }
    private var online: Bool { ["Online","Hybrid"].contains(data.mode) }
    private var offline: Bool { data.mode == "Offline" }
    private func openTeam(_ command: SignalTeamCommand) {
        guard online || !command.requiresOnline else {return}
        switch command {
        case .quota: SignalWindows.shared.teamRuntime(online).monitor.showPanel()
        default: teamSheet=command
        }
    }
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? PublicEdition.version }
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @State private var hideRail = false
    @State private var forceRail = false
    private var searchKey: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var runtime: SignalTeamRuntime { SignalWindows.shared.teamRuntime(online) }
    private var tint: Color { SignalMaterial.accent(for: skin) ?? SignalMaterial.orbitCyan }
    private let groups: [(String,[String])] = [
        ("运行",["概览","请求记录","Token Bridge","用量情况"]),
        ("工作",["任务","审核路由","Codex Side","API 本地网关","本地模型"]),
        ("扩展",["MCP 与 Skills","OpenViking","记忆","工具","资源"]),
        ("系统",["日志与诊断","设置"])
    ]
    private static let sidebarIcons = [
        "概览":"square.grid.2x2","请求记录":"waveform.path.ecg",
        "Token Bridge":"gauge.with.dots.needle.50percent","任务":"checklist",
        "审核路由":"arrow.triangle.branch","用量情况":"chart.bar",
        "API 本地网关":"network","本地模型":"cpu","工具":"wrench.and.screwdriver",
        "资源":"memorychip","记忆":"tray.full","MCP 与 Skills":"puzzlepiece.extension",
        "OpenViking":"externaldrive","Codex Side":"macwindow.on.rectangle",
        "日志与诊断":"stethoscope","设置":"gearshape"
    ]
    private func label(_ name: String) -> String { name == "Token Bridge" ? "额度管理" : name }
    private func matches(_ name: String) -> Bool {
        searchKey.isEmpty || (name + " " + label(name)).localizedCaseInsensitiveContains(searchKey)
    }
    private var management: [(SignalTeamCommand, String, String)] {
        SignalManagementLinks.items.filter { matches($0.1) || matches($0.0.title) }
    }
    private func navigate(_ page: String) {
        focusID = nil
        issuesOnly = false
        data.page = page
        data.result = ""
        clearSearch()
    }
    private func clearSearch() {
        search = ""
        searchFocused = false
        forceRail = false
    }
    private func submitSearch() {
        guard !searchKey.isEmpty else { return }
        if let page = groups.flatMap({$0.1}).first(where: matches) { navigate(page) }
        else if matches("原启动器") && management.isEmpty { clearSearch(); SignalWindows.shared.openLegacyLauncher() }
        else if let item = management.first, online || !item.0.requiresOnline {
            clearSearch()
            openTeam(item.0)
        }
    }
    var body: some View {
        GeometryReader { g in
            let small = g.size.width < 812
            let rail = small ? forceRail : !hideRail
            let inset: CGFloat = g.size.width < 920 ? 16 : 24
            HStack(spacing: 0) {
                if rail && !small { sidebar.frame(width: g.size.width < 960 ? 182 : 196) }
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        Button {
                            if small { forceRail.toggle() } else { hideRail.toggle() }
                            if rail { clearSearch() }
                        } label: {
                            Image(systemName: "sidebar.left").font(.title3)
                        }.buttonStyle(.plain).help("切换侧栏").accessibilityLabel("切换侧栏")
                        Text(label(data.page)).font(.system(size: 20, weight: .bold))
                            .lineLimit(1).minimumScaleFactor(0.75).accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 0)
                        ViewThatFits(in: .horizontal) {
                            headerActions(compact: false).fixedSize()
                            headerActions(compact: true).fixedSize()
                            Menu("操作") { headerActions(compact: false) }.fixedSize()
                        }
                    }.padding(.horizontal, inset).frame(height: 64)
                    Divider()
                    if online || offline {
                        SignalLaunchNotice(launcher: runtime.launcher).padding(.horizontal, inset)
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            warnings
                            pageContent
                            if !data.result.isEmpty { Text(data.result).font(.system(.caption,design:.monospaced)).textSelection(.enabled) }
                        }.padding(inset).frame(maxWidth: .infinity, alignment: .leading)
                    }.id(data.page)
                }.frame(maxWidth: .infinity)
            }
            .overlay(alignment: .leading) {
                if small && forceRail {
                    ZStack(alignment:.leading) {
                        Color.black.opacity(0.26).onTapGesture { clearSearch() }
                        sidebar.frame(width:196).shadow(color: .black.opacity(0.18),radius:12,x:6)
                    }
                }
            }
            .background {
                Group {
                    Button("查找功能") {
                        hideRail = false
                        forceRail = true
                        DispatchQueue.main.async { searchFocused = true }
                    }.keyboardShortcut("k", modifiers: .command)
                    ForEach(Array(groups[0].1.enumerated()), id: \.offset) { i, name in
                        Button(label(name)) { navigate(name) }
                            .keyboardShortcut(KeyEquivalent(Character(String(i + 1))), modifiers: .command)
                    }
                }.frame(width:0,height:0).opacity(0).accessibilityHidden(true)
            }
        }
        .background(SignalSurface()).buttonStyle(SoftButton())
        .modifier(SignalTeamPresentation(sheet:$teamSheet,online:online,getRuntime:{runtime}))
    }
    @ViewBuilder private var warnings: some View {
        ForEach(Array([data.refreshError, data.message, desk.error].enumerated()),id: \.offset) { _, message in
            if !message.isEmpty {
                Label(message,systemImage:"exclamationmark.triangle")
                    .font(.callout).foregroundStyle(SignalMaterial.warning(for:skin)).textSelection(.enabled)
            }
        }
    }
    @ViewBuilder private var pageContent: some View {
        switch data.page {
        case "概览": DoraOverview(monitor: runtime.monitor, online: online, navigate: navigate, open: openTeam) { id, problems in
            navigate("请求记录")
            focusID = id
            issuesOnly = problems
        }
        case "请求记录": DoraActivity(monitor: runtime.monitor, focusID: focusID, problemsOnly: issuesOnly)
        case "Token Bridge":
            let runtime = SignalWindows.shared.teamRuntime(online)
            SignalHomeView(monitor: runtime.monitor, preferences: runtime.home, online: online,
                           openChannels: { data.page = "API 本地网关" })
        case "用量情况": SignalUsageActivity()
        case "API 本地网关":
            let runtime = SignalWindows.shared.teamRuntime(online)
            TeamGatewayView(monitor: runtime.gateway, standalone: false, channels: runtime.monitor, canEditChannels: online)
        case "任务":tasks
        case "审核路由": SignalReviewStudio(data: data, desk: desk)
        case "本地模型": DoraLocalModelsView()
        case "工具":tools
        case "资源":resources
        case "记忆": SignalMemoryView(data: data)
        case "MCP 与 Skills": DoraMCPView(model: mcp, page: .services)
        case "OpenViking": DoraVikingView()
        case "Codex Side": CodexSideView()
        case "日志与诊断": DoraMCPView(model: mcp, page: .diagnostics)
        case "设置": DoraMCPView(model: mcp, page: .settings)
        default: EmptyView()
        }
    }
    private func headerActions(compact: Bool) -> some View {
        HStack(spacing: compact ? 7 : 10) {
            if online || offline {
                SignalLaunchButton(launcher: SignalWindows.shared.teamRuntime(online).launcher, offline: offline)
            }
            monitorButton(.quota, title: "额度浮窗", icon: "gauge.with.dots.needle.50percent", compact: compact)
            Menu(data.mode.isEmpty ? "连接服务" : data.mode) {
                ForEach(signalModes, id: \.self) { mode in
                    Button(mode) { data.call("signalMode", ["mode": mode]) }
                }
            }
            Button { TeamReviewWindow.shared.show() } label: { Image(systemName: "checklist") }
                .help("审核浮窗").accessibilityLabel("打开审核浮窗")
            Button { SignalWindows.shared.showStrip() } label: { Image(systemName: "menubar.rectangle") }
                .help("极简状态条").accessibilityLabel("打开极简状态条")
            Menu {
                TeamSkinPicker(signalOnly: true)
            } label: {
                if compact { Image(systemName: "swatchpalette") }
                else { Label("外观", systemImage: "swatchpalette") }
            }.help("外观").accessibilityLabel("外观")
        }
    }

    private func monitorButton(_ command: SignalTeamCommand, title: String, icon: String, compact: Bool) -> some View {
        Button { openTeam(command) } label: {
            if compact { Image(systemName: icon) }
            else { Text(title) }
        }.help(command.title).accessibilityLabel(title)
    }
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                if let mark = Self.mark {
                    Image(nsImage: mark).resizable().scaledToFit().frame(width: 36,height:36)
                }
                VStack(alignment:.leading,spacing:2) {
                    Text("Dora Hub Public").font(.system(size:14,weight:.bold)).lineLimit(1).minimumScaleFactor(0.8)
                    Text("v\(version)").font(.system(size:11,weight:.medium)).foregroundStyle(.white.opacity(0.64))
                }
            }.padding(.horizontal,16).frame(height:68)
            HStack(spacing:6) {
                Image(systemName:"magnifyingglass")
                TextField("查找功能", text:$search).textFieldStyle(.plain)
                    .focused($searchFocused).onSubmit(submitSearch).onExitCommand { clearSearch() }
                if search.isEmpty { Text("⌘K").font(.caption) }
                else { Button { clearSearch() } label: { Image(systemName:"xmark.circle.fill") }.buttonStyle(.plain).accessibilityLabel("清除") }
            }.font(.callout).foregroundStyle(.white.opacity(0.82))
                .padding(.horizontal,9).frame(height:30)
                .background(.white.opacity(searchFocused ? 0.15 : 0.08),in:RoundedRectangle(cornerRadius:8))
                .padding(.horizontal,12).padding(.bottom,6)
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment:.leading, spacing:1) {
                        ForEach(groups, id:\.0) { group in
                            let names = group.1.filter(matches)
                            if !names.isEmpty {
                                sectionTitle(group.0)
                                ForEach(names, id:\.self) { name in
                                    Button { navigate(name) } label: {
                                        railLabel(label(name), Self.sidebarIcons[name] ?? "square", selected: data.page == name)
                                    }.buttonStyle(.plain).id(name)
                                        .accessibilityAddTraits(data.page == name ? .isSelected : [])
                                }
                            }
                        }
                        if !management.isEmpty || matches("原启动器") {
                            sectionTitle("管理")
                            ForEach(management, id:\.0) { command, name, icon in
                                let blocked = command.requiresOnline && !online
                                Button { clearSearch(); openTeam(command) } label: {
                                    railLabel(name,icon,selected:false,link:true)
                                }.buttonStyle(.plain).disabled(blocked).opacity(blocked ? 0.5 : 1)
                                    .help(blocked ? "在 Online 或 Hybrid 模式打开" : command.title)
                            }
                            if matches("原启动器") {
                                Button { clearSearch(); SignalWindows.shared.openLegacyLauncher() } label: {
                                    railLabel("原启动器","macwindow",selected:false,link:true)
                                }.buttonStyle(.plain)
                            }
                        } else if !groups.flatMap({$0.1}).contains(where:matches) {
                            Text("未找到功能").font(.callout).padding()
                        }
                    }.padding(.horizontal,10).padding(.bottom,15)
                }.scrollIndicators(.automatic)
                    .onChange(of:data.page) { _,name in reader.scrollTo(name) }
                    .onAppear { reader.scrollTo(data.page) }
                }
        }.frame(maxHeight:.infinity,alignment:.top)
            .foregroundStyle(.white).environment(\.colorScheme,.dark)
            .background(LinearGradient(colors: graphite || skin == .blackOrange
                                       ? [SignalMaterial.graphiteSidebar,.black]
                                       : [Color(red:0.075, green:0.136, blue:0.254),Color(red:0.036,green:0.067,blue:0.145)],
                                       startPoint:.topLeading,endPoint:.bottomTrailing))
    }
    private static let mark = Bundle.main.url(forResource:"DoraMark",withExtension:"png").flatMap { NSImage(contentsOf:$0) }
    private func sectionTitle(_ title:String) -> some View {
        Text(title).font(.system(size:11,weight:.medium)).foregroundStyle(.white.opacity(0.57))
            .padding(.horizontal,10).padding(.top,11).padding(.bottom,5)
    }
    private func railLabel(_ title:String,_ icon:String,selected:Bool,link:Bool = false) -> some View {
        HStack(spacing:9) {
            Image(systemName:icon).frame(width:18).foregroundStyle(selected ? tint : .white.opacity(0.74))
            Text(title).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength:1)
            if link { Image(systemName:"arrow.up.right").font(.caption2).foregroundStyle(.white.opacity(0.45)) }
        }.font(.system(size:13,weight:selected ? .semibold : .regular))
            .padding(.horizontal,10).frame(height:31)
            .foregroundStyle(selected ? tint : .white.opacity(0.91))
            .background(selected ? tint.opacity(0.15) : .clear, in:RoundedRectangle(cornerRadius:8,style:.continuous))
            .contentShape(Rectangle())
    }
    private var tasks: some View {
        VStack(alignment: .leading, spacing: 14) {
            ViewThatFits(in: .horizontal) {
                HStack { taskStatus; Spacer(minLength: 12); taskActions }
                VStack(alignment: .leading, spacing: 9) { taskStatus; taskActions }
            }
            if desk.selected == nil {
                VStack(alignment: .leading, spacing: 7) {
                    Text(desk.configRevision.isEmpty ? "正在读取审核任务" : "等待审核任务").font(.headline)
                    Text("在 Codex 选择已发布的审核组合，照常发送消息。正在运行的审核会显示在这里。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16).modifier(SoftFace(inset: true, radius: 16))
            }
            if !desk.rows.isEmpty {
                Picker("选择审核任务", selection: Binding(get: { desk.pinnedTask ?? "" }, set: { id in
                    Task { await desk.select(id) }
                })) {
                    Text("自动跟随").tag("")
                    ForEach(desk.rows) { row in
                        Text((row.sim ? "演练 · " : "") + row.title + " · " + (reviewStates[row.state] ?? row.state)).tag(row.id)
                    }
                }
                if let id = desk.selected, desk.detail["id"] as? String == id {
                    TeamReviewDetail(detail: desk.detail).id(id)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16).modifier(SoftFace(radius: 16))
                } else if desk.selected != nil && desk.error.isEmpty {
                    ProgressView("正在读取审核回执")
                }
            }
        }
    }

    private var taskStatus: some View {
        let active = desk.rows.filter { ["ready", "running"].contains($0.state) }.count
        let waiting = desk.rows.filter { ["approval", "final_approval"].contains($0.state) }.count
        return HStack(spacing: 8) {
            Image(systemName: "waveform.path").foregroundStyle(meterColor).accessibilityHidden(true)
            Text(desk.configRevision.isEmpty ? "正在连接" : "实时审核").fontWeight(.semibold)
            if !desk.rows.isEmpty {
                Text("\(active) 进行中 / \(waiting) 待授权 / \(desk.rows.count) 条记录")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }.fixedSize()
    }

    private var taskActions: some View {
        HStack(spacing: 8) {
            Button("配置审核路由") { data.page = "审核路由" }
            Button(["approval", "final_approval"].contains(reviewValue(desk.detail["state"]))
                   ? "在审核浮窗授权" : "打开审核浮窗") { TeamReviewWindow.shared.show() }
        }.fixedSize()
    }
    var tools:some View{
        let rows=data.inventory["tools"] as? [String:ReviewJSON] ?? [:]
        return VStack(alignment:.leading,spacing:10){ForEach(rows.keys.sorted(),id:\.self){name in
            let row=rows[name] ?? [:];HStack{Text(name).font(.headline.monospaced());Spacer();Text(row["internet"] as? Bool==true ? "联网":"本地").font(.caption)}
            Text([reviewValue(row["permission"]),reviewValue(row["persistence"]),reviewValue(row["transfer"])].joined(separator:"  /  ")).font(.caption);Divider()
        };Button("编辑工具权限"){data.page="审核路由"}}
    }
    var resources:some View{
        let r=data.resources
        return VStack(alignment:.leading,spacing:13){
            Text(reviewValue(r["chip"])+"  /  "+reviewValue(r["ramGiB"])+" GiB").font(.title3.monospaced())
            ForEach([["内存空闲率","freePercent"],["GPU 使用率","gpuPercent"],["电池","battery"]],id:\.first){pair in
                HStack{Text(pair[0]);Spacer();Text((r[pair[1]] as? NSNumber).map{$0.stringValue+"%"} ?? "未知").monospacedDigit()}
                if let n=r[pair[1]] as? NSNumber {ProgressView(value:max(0,min(100,n.doubleValue)),total:100).tint(meterColor)}
            }
            Divider()
            Text("Swap  "+reviewValue(r["swapMiB"])+" MiB    /    内存压力  "+reviewValue(r["pressure"])+"    /    热状态  "+reviewValue(r["thermal"])).font(.caption.monospaced())
            Text("温度  "+reviewValue(r["temperatureC"])+"    /    Logic Pro  "+((r["logicOpen"] as? Bool).map{$0 ? "已打开":"未运行"} ?? "未知"))
            Button("检查 Offline Ready"){data.call("signalReady"){data.result=prettyReview($0)}}
        }
    }
}

private struct SignalGraphiteNavigationStyle: ButtonStyle {
    let selected: Bool
    let hovered: Bool
    @Environment(\.isFocused) private var focused

    func makeBody(configuration: Configuration) -> some View {
        let inset = selected || configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        configuration.label
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background {
                if inset {
                    Color.clear.modifier(SoftFace(inset: true, radius: 8))
                } else if hovered {
                    shape.fill(SignalMaterial.graphiteForeground.opacity(0.055))
                }
            }
            .overlay(alignment: .leading) {
                if selected {
                    Capsule().fill(SignalMaterial.coral)
                        .frame(width: 2.5, height: 15).padding(.leading, 2)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .overlay {
                if focused {
                    shape.strokeBorder(SignalMaterial.coral, lineWidth: 1.5)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .contentShape(shape)
    }
}

