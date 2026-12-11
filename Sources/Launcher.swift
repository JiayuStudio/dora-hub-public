import SwiftUI
import AppKit

func sharedEnvironment(_ home: URL) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    for key in Array(env.keys) where key.hasPrefix("CODEX_") || key.hasPrefix("OPENAI_") || key.hasPrefix("NODE_REPL_") { env.removeValue(forKey: key) }
    env["HOME"] = PublicEdition.home.path
    env["CFFIXED_USER_HOME"] = PublicEdition.home.path
    env["CODEX_ELECTRON_USER_DATA_PATH"] = PublicEdition.desktop.path
    env["CODEX_CHROME_USER_DATA_DIR"] = PublicEdition.library.appendingPathComponent("Browser").path
    env["CODEX_SQLITE_HOME"] = home.path
    env["CODEX_APP_SERVER_FORCE_CLI"] = "1"
    env["CODEX_APP_SERVER_USE_LOCAL_DAEMON"] = "0"
    env["CODEX_HOME"] = home.path
    return env
}

@MainActor final class Launcher: ObservableObject {
    let sessions = SessionStore()
    @Published var accounts: [SavedAccount] = []
    @Published var selectedAccount = ""
    @Published var officialOnlyActive = false
    @Published var teamRuntimeCurrent = false
    @Published private(set) var liveCatalogConnected = false
    @Published private(set) var managedLaunchDate: Date?
    @Published var canUndoRemoval = false
    @Published var activeText = "正在读取当前模式…"
    @Published var status = ""
    @Published var topology = "官方本机工作区"
    @Published var busy = false
    @Published var failed = false
    @Published var loginBusy = false
    @Published var loginText = "在官方授权页面完成登录，账号将自动加入列表。"
    @Published var officialRouting = OfficialRoutingSettings.read(AppPaths().root)
    @Published var quotaRefreshing = false
    @Published var accountQuotas: [String: OfficialQuotaSnapshot] = [:]
    @Published var accountErrors: [String: String] = [:]
    var loginProcess: Process?
    var loginFolder: URL?
    var loginID: UUID?
    private var mainPIDs = Set<pid_t>()
    private var launchObserver: NSObjectProtocol?
    var exitObserver: NSObjectProtocol?
    var onCatalogChange: (() -> Void)?
    init() {
        do { try sessions.prepare(); refresh(); status = "选择主账号后，从这里打开官方 Codex。" }
        catch { status = error.localizedDescription; failed = true }
        mainPIDs = Set(NSWorkspace.shared.runningApplications.filter(CodexSide.isMain).map(\.processIdentifier))
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, CodexSide.isMain(app) else { return }
            Task { @MainActor in self?.mainPIDs.insert(app.processIdentifier) }
        }
        exitObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, app.bundleIdentifier == "com.openai.codex" else { return }
            Task { @MainActor [weak self] in
                guard let self, self.mainPIDs.remove(app.processIdentifier) != nil else { return }
                self.restoreNativeAfterExit()
            }
        }
    }
    func restoreNativeAfterExit() {
        guard !busy, !NSWorkspace.shared.runningApplications.contains(where: CodexSide.isMain) else { return }
        do { try sessions.prepare(); refresh() }
        catch { status = "无法刷新当前登录：" + error.localizedDescription; failed = true }
    }
    func refresh() {
        accounts = sessions.accounts
        for account in accounts {
            accountQuotas[account.id] = (try? Data(contentsOf: sessions.library.root.appendingPathComponent("quota-\(account.identity).json"))).flatMap { try? JSONDecoder().decode(OfficialQuotaSnapshot.self, from: $0) }
        }
        officialOnlyActive = sessions.active.officialOnly == true
        let teamPaths = sessions.library.paths(officialMultiProfile)
        teamRuntimeCurrent = false
        liveCatalogConnected = false
        managedLaunchDate = nil
        if let app = runtimeIsRunning(teamPaths),
           let data = try? Data(contentsOf: teamPaths.running),
           let record = try? JSONDecoder().decode([String: Double].self, from: data), let pid = record["bridgePid"],
           let executable = try? run("/bin/ps", ["-p", String(Int(pid)), "-o", "comm="]) {
            managedLaunchDate = app.launchDate
            liveCatalogConnected = record["liveCatalog"] == 1
            let worker = executable.trimmingCharacters(in: .whitespacesAndNewlines)
            let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("APIBridge").path
            if worker == bundled, let port = managedRoutePort(sessions.library.root),
               let snapshot = readTeamRouteSnapshot(sessions.library.root, port: port),
               let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
                let compatible = Bundle.main.object(forInfoDictionaryKey: "TeamCompatibleRuntimeBuilds") as? [String] ?? []
                teamRuntimeCurrent = snapshot.bridgePID == Int32(pid)
                    && (snapshot.teamBuild == build || snapshot.teamBuild.map(compatible.contains) == true)
            }
        }
        canUndoRemoval = sessions.removedAccount != nil
        if selectedAccount.isEmpty || !accounts.contains(where: { $0.id == selectedAccount }) { selectedAccount = sessions.active.accountID ?? "" }
        let name = accounts.first { $0.id == sessions.active.accountID }.map(displayName) ?? "尚未保存官方登录"
        activeText = "窗口登录 · " + name + (teamRuntimeCurrent ? " · Team 已连接" : "")
        if let data = try? Data(contentsOf: sessions.globalState), let global = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let projects = (global["local-projects"] as? [String: Any])?.count ?? 0
            let atoms = global["electron-persisted-atom-state"] as? [String: Any] ?? [:]
            let layouts = atoms["sidebar-custom-sections-v3"] as? [String: Any] ?? [:]
            let info = (try? Data(contentsOf: sessions.auth)).flatMap { try? accountInfo($0) }
            let sections = (layouts[info?.workspace ?? ""] as? [String: Any])?["sections"] as? [Any] ?? []
            topology = "共用官方工作区 · \(projects) 个本地项目 · \(sections.count) 个自定义分区"
        }
    }
    func displayName(_ account: SavedAccount) -> String {
        account.id == sessions.active.accountID ? "主账号" : account.name
    }
    var orderedAccounts: [SavedAccount] { officialRouting.ordered(accounts) }
    func saveOfficialRouting() {
        do {
            try officialRouting.save(sessions.library.root)
            status = "Auto 账号顺序已保存，下轮生效。"; failed = false
            onCatalogChange?()
        } catch {
            officialRouting = OfficialRoutingSettings.read(sessions.library.root)
            failed = true; status = "账号顺序保存失败。"
        }
    }
    func moveOfficialAccount(_ id: String, before target: String) {
        var order = orderedAccounts.map(\.id)
        guard id != target, order.contains(id), let from = order.firstIndex(of: id) else { return }
        order.remove(at: from)
        guard let to = order.firstIndex(of: target) else { return }
        order.insert(id, at: to); officialRouting.priority = order; saveOfficialRouting()
    }
    func refreshOfficialAccounts() {
        guard !quotaRefreshing else { return }; quotaRefreshing = true
        Task {
            defer { quotaRefreshing = false }
            let pool = OfficialAccountPool(root: sessions.library.root, authFile: sessions.auth)
            let accounts = orderedAccounts
            var refreshed = 0
            for account in accounts {
                do {
                    guard let choice = try pool.choices(target: account.id).first else { continue }
                    accountQuotas[account.id] = try await SavedOfficialAccountReader.shared.quota(choice,
                        root: sessions.library.root, sharedHome: sessions.sharedHome)
                    accountErrors[account.id] = nil
                    refreshed += 1
                } catch is OfficialLoginRequired {
                    accountErrors[account.id] = OfficialLoginRequired.message
                } catch {
                    accountErrors[account.id] = (error as? AppFailure)?.message ?? "额度读取失败，保留上次数据"
                }
            }
            status = refreshed == 0 ? "未刷新到账号额度，请查看账号状态。" : refreshed == accounts.count
                ? "账号额度已刷新。" : "已刷新 \(refreshed)/\(accounts.count) 个账号，请查看其余额度状态。"
        }
    }
    func perform(_ operation: @escaping () async throws -> String) {
        guard !busy, !loginBusy else { return }
        busy = true; failed = false
        Task {
            do { status = try await operation() }
            catch { status = error.localizedDescription; failed = true }
            refresh(); busy = false
        }
    }
    func closeOfficial() async throws {
        let apps = NSWorkspace.shared.runningApplications.filter(CodexSide.isMain)
        status = "正在正常退出官方窗口；若出现退出提示，请在官方窗口处理。"
        for app in apps { guard app.terminate() else { throw AppFailure(message: "官方窗口未接受退出请求，尚未修改登录或连接。请先结束任务并退出官方窗口。") } }
        for _ in 0..<120 {
            if apps.allSatisfy(\.isTerminated) { return }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw AppFailure(message: "官方窗口尚未退出，本次没有切换。请结束当前任务或处理退出提示后重试。")
    }
    func openOfficial(pure: Bool = false) async throws -> NSRunningApplication {
        if let main = NSWorkspace.shared.runningApplications.first(where: CodexSide.isMain) {
            main.activate(options: [])
            return main
        }
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.arguments = ["--user-data-dir=" + PublicEdition.desktop.path]
        var env = sharedEnvironment(sessions.sharedHome)
        if !pure, let text = try? String(contentsOf: sessions.lastAPI, encoding: .utf8), let gateway = localGateway(text) {
            env["CODEX_APP_SERVER_OPENAI_BASE_URL"] = gateway
            env["CODEX_CLI_PATH"] = try prepareRuntimeTools(root: sessions.library.root, source: Bundle.main.executableURL!.deletingLastPathComponent()).path
            env["CODEX_API_RUNTIME_OPTIONS"] = sessions.lastAPI.path
            let profile = sessions.active.profileID ?? "official-routing"
            env["CODEX_API_RUNTIME_PROFILE"] = sessions.library.paths(profile).root.path
            env["CODEX_API_REAL_CLI"] = try sourceApp().appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex").path
        }
        options.environment = env
        options.activates = true
        let main = try await NSWorkspace.shared.openApplication(at: sourceApp(), configuration: options)
        guard CodexSide.isMain(main) else { throw AppFailure(message: "系统未返回主 Codex 实例。") }
        mainPIDs.insert(main.processIdentifier)
        return main
    }
    func restorePureOfficial() {
        let root = sessions.library.root
        let snapshot = managedRoutePort(root).flatMap { readTeamRouteSnapshot(root, port: $0) }
        if let snapshot, Date().timeIntervalSince(snapshot.updatedAt) < 20,
           snapshot.events.contains(where: { ["connecting", "streaming"].contains($0.phase) }) {
            status = "仍有请求正在处理；完成后再点“还原纯官方”，当前窗口保持运行。"; failed = true; return
        }
        if NSWorkspace.shared.runningApplications.contains(where: CodexSide.isMain) {
            let prompt = NSAlert()
            prompt.messageText = "还原纯官方需要重启窗口"
            prompt.informativeText = "正在执行的工具任务也会受影响。请先完成并保存当前工作；取消将保持当前模式和全部配置。"
            prompt.addButton(withTitle: "已完成工作，继续"); prompt.addButton(withTitle: "取消")
            guard prompt.runModal() == .alertFirstButtonReturn else { return }
        }
        perform {
            _ = try sourceApp()
            let priorID = self.sessions.active.profileID ?? "official-routing"
            let record = (try? Data(contentsOf: self.sessions.library.paths(priorID).running)).flatMap { try? JSONDecoder().decode([String: Double].self, from: $0) }
            try await self.closeOfficial()
            try self.sessions.restorePureOfficial()
            do { _ = try await self.openOfficial(pure: true) }
            catch { try self.sessions.rollback(); throw error }
            if let pid = record?["bridgePid"], let executable = try? run("/bin/ps", ["-p", String(Int(pid)), "-o", "comm="]),
               executable.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/Contents/MacOS/APIBridge"), executable.trimmingCharacters(in: .whitespacesAndNewlines) == Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("APIBridge").path { kill(pid_t(pid), SIGTERM) }
            return "已还原纯官方并使用当前安装的官方版本。账号、项目、聊天和插件保留。"
        }
    }
    var launchTitle: String {
        if teamRuntimeCurrent, selectedAccount.isEmpty || selectedAccount == sessions.active.accountID { return "打开当前 Codex" }
        if officialOnlyActive, selectedAccount != sessions.active.accountID { return "切换主账号并重开" }
        if officialOnlyActive { return "用新版 Team 重开" }
        return "用 Team 启动 Codex"
    }

    func openOffline() {
        guard let entry = Bundle.main.url(forResource: "Token Bridge Offline", withExtension: "command") else {
            failed = true
            status = "安装包缺少离线 Codex 启动入口。"
            return
        }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([entry], withApplicationAt: terminal, configuration: configuration) { _, error in
            if error != nil {
                Task { @MainActor in
                    self.failed = true
                    self.status = "无法打开离线 Codex。请确认系统终端可用。"
                }
            }
        }
    }

    func openSelected() {
        if launchTitle == "打开当前 Codex",
           let app = runtimeIsRunning(sessions.library.paths(officialMultiProfile)) {
            app.activate(options: [])
        } else {
            launch(accountID: selectedAccount.isEmpty ? nil : selectedAccount)
        }
    }

    func launch(accountID: String?) {
        let root = sessions.library.root
        if let port = managedRoutePort(root), let snapshot = readTeamRouteSnapshot(root, port: port),
           Date().timeIntervalSince(snapshot.updatedAt) < 20,
           snapshot.events.contains(where: { ["connecting", "streaming"].contains($0.phase) && Date().timeIntervalSince($0.at) < 600 }) {
            status = "仍有请求在处理，等这一轮完成后再重开。"; failed = true; return
        }
        perform {
            _ = try sourceApp()
            guard let credential = try? Data(contentsOf: accountID.map(self.sessions.authFile) ?? self.sessions.auth) else {
                throw AppFailure(message: "请先在官方 Codex 登录，或在 Team 添加账号。")
            }
            _ = try accountInfo(credential)
            try self.sessions.captureCurrent()
            let priorID = self.sessions.active.profileID
            let priorBridge = priorID.flatMap { id in
                (try? Data(contentsOf: self.sessions.library.paths(id).running)).flatMap { try? JSONDecoder().decode([String: Double].self, from: $0) }?["bridgePid"]
            }
            // Both selections are applied between a single close and a single open.
            try await self.closeOfficial()
            self.status = "正在应用账号与连接…"
            var bridge: Process?
            var relayURL: String?
            let bridgeID = officialMultiProfile
            do {
                let paths = self.sessions.library.paths(bridgeID)
                try paths.prepare()
                let process = Process(), pipe = Pipe()
                try privateWrite(Data(UUID().uuidString.utf8), to: paths.bridgeToken)
                process.executableURL = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("APIBridge")
                process.arguments = [paths.root.path, self.sessions.auth.path]
                process.environment = sharedEnvironment(self.sessions.sharedHome)
                process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
                try process.run(); bridge = process
                let readyData = await Task.detached {
                    var descriptor = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    guard poll(&descriptor, 1, 10_000) > 0 else { process.terminate(); return Data() }
                    return pipe.fileHandleForReading.availableData
                }.value
                guard let ready = try? JSONDecoder().decode([String: Int].self, from: readyData), let port = ready["port"] else {
                    if process.isRunning { process.terminate() }
                    throw AppFailure(message: "本机账号路由未能启动，登录与连接未切换。可重新打开原账号。")
                }
                relayURL = "http://127.0.0.1:\(port)/v1"
            }
            var applied = false
            do {
                try self.sessions.activate(accountID: accountID, provider: nil, relayURL: relayURL,
                                           managedOfficial: true, officialOnly: true, liveCatalog: true)
                applied = true
                let app = try await self.openOfficial()
                if let bridge {
                    let runtime = (try? String(contentsOf: self.sessions.lastAPI, encoding: .utf8)) ?? ""
                    let record = ["pid": Double(app.processIdentifier), "launchDate": app.launchDate?.timeIntervalSince1970 ?? 0,
                                  "bridgePid": Double(bridge.processIdentifier), "liveCatalog": runtime.contains("model_catalog_json =") ? 0.0 : 1.0]
                    try? privateWrite(JSONEncoder().encode(record), to: self.sessions.library.paths(bridgeID).running)
                }
            } catch {
                if bridge?.isRunning == true { bridge?.terminate() }
                if applied { try self.sessions.rollback() }
                throw AppFailure(message: "切换未完成，原账号、连接和布局已恢复。原因：" + error.localizedDescription)
            }
            self.selectedAccount = self.sessions.active.accountID ?? ""
            self.onCatalogChange?()
            if let priorBridge, let executable = try? run("/bin/ps", ["-p", String(Int(priorBridge)), "-o", "comm="]) {
                let path = executable.trimmingCharacters(in: .whitespacesAndNewlines)
                if path == Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("APIBridge").path {
                    kill(pid_t(priorBridge), SIGTERM)
                }
            }
            return "Team 已连接。请在原对话的模型框选择线路。"
        }
    }
    func removeAccount() {
        guard !busy, !loginBusy, !selectedAccount.isEmpty else { return }
        do {
            let name = accounts.first { $0.id == selectedAccount }?.name ?? "账号"
            try sessions.removeAccount(selectedAccount)
            selectedAccount = sessions.active.accountID ?? ""
            status = "已从启动器移除 \(name) 的已保存登录；当前窗口和聊天保留。退出启动器前可撤销。"
            failed = false; refresh()
        } catch { status = error.localizedDescription; failed = true }
    }
    func undoRemoveAccount() {
        do { try sessions.undoRemoveAccount(); refresh(); status = "已恢复刚才移除的账号。"; failed = false }
        catch { status = error.localizedDescription; failed = true }
    }
    func saveCurrent() {
        perform {
            try self.sessions.captureCurrent(explicitSave: true)
            self.selectedAccount = self.sessions.active.accountID ?? self.selectedAccount
            return "当前官方账号已保存；切换时会保存最新登录状态。"
        }
    }
    func renameAccount(_ name: String) {
        guard let i = sessions.accounts.firstIndex(where: { $0.id == selectedAccount }), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        sessions.accounts[i].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do { try sessions.persist(); refresh() } catch { status = error.localizedDescription; failed = true }
    }
    func startLogin(name: String, device: Bool) {
        guard !loginBusy, !busy else { return }
        do {
            let id = UUID(), folder = sessions.root.appendingPathComponent("login-" + id.uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try privateWrite(Data("cli_auth_credentials_store = \"file\"\n".utf8), to: folder.appendingPathComponent("config.toml"))
            let process = Process(), output = Pipe()
            process.executableURL = try sourceApp().appendingPathComponent("Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex")
            process.arguments = device ? ["login", "--device-auth"] : ["login"]
            process.environment = sharedEnvironment(folder)
            process.standardOutput = output; process.standardError = output
            loginID = id; loginProcess = process; loginFolder = folder; loginBusy = true
            loginText = "正在打开官方登录…原有工作窗口和登录不变。"
            output.fileHandleForReading.readabilityHandler = { [weak self] file in
                let data = file.availableData
                if data.isEmpty { file.readabilityHandler = nil; return }
                guard let text = String(data: data, encoding: .utf8) else { return }
                Task { @MainActor in
                    guard let self, self.loginID == id else { return }
                    self.loginText = String((self.loginText + "\n" + text).suffix(6000))
                }
            }
            process.terminationHandler = { [weak self] process in
                Task { @MainActor in
                    guard let self, self.loginID == id else { return }
                    self.loginBusy = false; self.loginProcess = nil; self.loginID = nil
                    do {
                        guard process.terminationStatus == 0 else { throw AppFailure(message: "登录尚未完成。可重试网页登录或设备码登录。") }
                        let known = Set(self.sessions.accounts.map(\.id))
                        let account = try self.sessions.saveAccount(Data(contentsOf: folder.appendingPathComponent("auth.json")), name: name.isEmpty ? "官方账号 \(self.accounts.count + 1)" : name)
                        if !known.contains(account.id) { self.selectedAccount = account.id }
                        self.accountErrors[account.id] = nil
                        self.refresh()
                        self.loginText = known.contains(account.id) ? "已更新 \(self.displayName(account)) 的登录。回到额度浮窗刷新即可。" : "已保存 \(self.displayName(account))。返回启动器即可刷新额度。"
                        try FileManager.default.removeItem(at: folder); self.loginFolder = nil
                    } catch { self.loginText = error.localizedDescription }
                }
            }
            try process.run()
        } catch { loginText = error.localizedDescription; loginBusy = false }
    }
    func cancelLogin() {
        loginID = nil
        if loginProcess?.isRunning == true { loginProcess?.terminate() }
        loginProcess = nil; loginBusy = false
        if let folder = loginFolder { try? FileManager.default.removeItem(at: folder) }; loginFolder = nil
    }
}

struct OfficialAccountsView: View {
    @ObservedObject var launcher: Launcher
    @Environment(\.dismiss) var dismiss
    @Environment(\.teamSkin) private var skin
    @State var draggedAccount: String?
    @State var dragOffset: CGFloat = 0
    @State var rowHeight: CGFloat = 60
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("官方账号 · Auto 顺序").font(.system(.title2, design: skin.headingDesign).bold())
                Spacer()
                Button("完成") { dismiss() }.buttonStyle(TeamButton(prominent: true))
            }
            TeamSwatches()
            Text("拖动设置 Auto 的账号顺序。固定项只使用标出的账号。").font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 9) {
                    ForEach(Array(launcher.orderedAccounts.enumerated()), id: \.element.id) { index, account in
                        HStack(spacing: 12) {
                            Image(systemName: "line.3.horizontal").foregroundStyle(.secondary)
                            Text("\(index + 1)").font(.system(.headline, design: skin.headingDesign).monospacedDigit())
                                .foregroundStyle(skin == .instrument ? skin.accountColor(index) : TeamMarker.ink)
                                .frame(width: 25, height: 25)
                                .background {
                                    if skin == .instrument {
                                        TeamSignalFace(corner: 4).fill(skin.accountColor(index).opacity(0.15))
                                    } else {
                                        RoundedRectangle(cornerRadius: 7).fill(skin.accountColor(index))
                                    }
                                }
                            VStack(alignment: .leading, spacing: 5) {
                                Text(teamPlanLabel(account, planType: launcher.accountQuotas[account.id]?.limits.planType,
                                                   primaryAccount: launcher.sessions.active.accountID))
                                    .font(.headline).help(launcher.displayName(account))
                                if let quota = launcher.accountQuotas[account.id] {
                                    Text(quota.limits.windows.map { value in
                                        let name = value.windowDurationMins == 300 ? "5 小时" : value.windowDurationMins == 10080 ? "每周" : "限额窗口"
                                        return name + String(format: " 剩余 %.0f%%", value.remaining)
                                    }.joined(separator: " · ")).font(.caption)
                                } else if launcher.accountErrors[account.id] == nil {
                                    Text("额度待刷新").font(.caption).foregroundStyle(.secondary)
                                }
                                if let error = launcher.accountErrors[account.id] {
                                    Text(error).font(.caption).foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            Stepper(value: Binding(get: {
                                launcher.officialRouting.reservePercent?[account.id] ?? 0
                            }, set: { value in
                                var reserve = launcher.officialRouting.reservePercent ?? [:]
                                reserve[account.id] = value
                                launcher.officialRouting.reservePercent = reserve
                                launcher.saveOfficialRouting()
                            }), in: 0...99) {
                                Text("留 \(launcher.officialRouting.reservePercent?[account.id] ?? 0)%").monospacedDigit()
                            }.fixedSize().help("仅影响 Auto。额度到保留比例时跳过该账号。")
                            Toggle("参与 Auto", isOn: Binding(get: {
                                !launcher.officialRouting.excluded.contains(account.id)
                            }, set: { included in
                                launcher.officialRouting.excluded.removeAll { $0 == account.id }
                                if !included { launcher.officialRouting.excluded.append(account.id) }
                                launcher.saveOfficialRouting()
                            })).toggleStyle(.checkbox)
                            Button { if index > 0 { launcher.moveOfficialAccount(account.id, before: launcher.orderedAccounts[index - 1].id) } } label: { Image(systemName: "arrow.up") }.disabled(index == 0).help("提高优先级")
                            Button { if index + 1 < launcher.orderedAccounts.count { launcher.moveOfficialAccount(launcher.orderedAccounts[index + 1].id, before: account.id) } } label: { Image(systemName: "arrow.down") }.disabled(index + 1 == launcher.orderedAccounts.count).help("降低优先级")
                        }.padding(13).modifier(TeamCard(color: skin.accountColor(index), emphasized: draggedAccount == account.id))
                            .background(GeometryReader { geometry in Color.clear.onAppear { rowHeight = geometry.size.height } })
                            .contentShape(Rectangle())
                            .offset(y: draggedAccount == account.id ? dragOffset : 0)
                            .zIndex(draggedAccount == account.id ? 1 : 0)
                            .simultaneousGesture(DragGesture(minimumDistance: 8)
                                .onChanged { value in draggedAccount = account.id; dragOffset = value.translation.height }
                                .onEnded { value in
                                    var order = launcher.orderedAccounts.map(\.id)
                                    let destination = min(order.count - 1, max(0, index + Int((value.translation.height / (rowHeight + 9)).rounded())))
                                    order.remove(at: index); order.insert(account.id, at: destination)
                                    launcher.officialRouting.priority = order; launcher.saveOfficialRouting()
                                    draggedAccount = nil; dragOffset = 0
                                })
                    }
                }
            }.frame(minHeight: 140, maxHeight: 330)
            HStack {
                Button("刷新各账号额度", action: launcher.refreshOfficialAccounts).disabled(launcher.quotaRefreshing)
                if launcher.quotaRefreshing { ProgressView().controlSize(.small) }
                Spacer(); Text("只查询额度，不发送模型测试消息").font(.caption).foregroundStyle(.secondary)
            }
            Toggle("官方 Auto 可在订阅耗尽后尝试使用额外积分", isOn: Binding(get: {
                launcher.officialRouting.allowCredits == true
            }, set: { value in
                launcher.officialRouting.allowCredits = value
                launcher.saveOfficialRouting()
            }))
            Text("网络正常且模型两分钟无响应才换账号。恢复的线路从下一轮开始优先。").font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(width: 680).background(TeamPaper())
    }
}

struct AccountLoginView: View {
    @ObservedObject var launcher: Launcher
    @Environment(\.dismiss) var dismiss
    @State var name = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("添加官方账号").font(.title2.bold())
                Spacer()
                Button("关闭") { launcher.cancelLogin(); dismiss() }.buttonStyle(TeamButton())
            }
            TextField("账号备注名称（例如工作账号）", text: $name).textFieldStyle(.roundedBorder)
            HStack {
                Button("网页登录") { launcher.startLogin(name: name, device: false) }
                Button("设备码登录") { launcher.startLogin(name: name, device: true) }
                if launcher.loginBusy { ProgressView().controlSize(.small) }
            }.buttonStyle(TeamButton()).disabled(launcher.loginBusy)
            Text("在 OpenAI 官方页面完成登录。本窗口不接收你的密码；添加账号不会退出当前工作窗口。").font(.callout).foregroundStyle(.secondary)
            ScrollView { Text(launcher.loginText).font(.system(size: 12, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 220)
        }.padding(24).frame(width: 610).background(TeamPaper()).onDisappear { launcher.cancelLogin() }
    }
}

