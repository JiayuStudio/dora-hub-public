import Foundation
import SwiftUI

enum TeamReviewActivityRole: String, CaseIterable, Identifiable {
    case work = "L2", forward = "L3", reverse = "L4", arbitration = "L5"
    var id: Self { self }
    var code: String { rawValue }
    var title: String {
        switch self {
        case .work: "工作"
        case .forward: "正向审核"
        case .reverse: "反向审核"
        case .arbitration: "仲裁"
        }
    }
    init?(_ stage: String?) {
        guard let stage else { return nil }
        self.init(rawValue: stage == "L2B" ? "L2" : stage)
    }
}

enum TeamReviewActivityState: Equatable {
    case idle, queued, running, returned, passed, revise, blocked, waiting, paused, uncertain
    var title: String {
        switch self {
        case .idle: "未进入"
        case .queued: "已排队"
        case .running: "运行中"
        case .returned: "已交回"
        case .passed: "通过"
        case .revise: "需修订"
        case .blocked: "已阻断"
        case .waiting: "待授权"
        case .paused: "已暂停"
        case .uncertain: "回执未定"
        }
    }
}

enum ReviewActivitySelection {
    static func live(_ state: String) -> Bool {
        ["ready", "running", "approval", "final_approval"].contains(state)
    }
}
struct TeamReviewActivityTask: Decodable, Identifiable, Equatable {
    let id: String
    let title: String
    let state: String
    let stage: String
    let level: Int
    var sim = false
    var runMode: String? = nil
}

struct TeamReviewActivityNode: Identifiable, Equatable {
    let role: TeamReviewActivityRole
    let state: TeamReviewActivityState
    var model: String? = nil
    var roleCode: String
    var id: TeamReviewActivityRole { role }
}

struct TeamReviewActivityTransition: Identifiable, Equatable {
    enum Kind: Equatable { case dispatch, receipt, handoff, rework, attention }
    let id: Int
    let from: TeamReviewActivityRole?
    let to: TeamReviewActivityRole?
    let kind: Kind
    let at: Date
}

struct TeamReviewActivitySnapshot: Equatable {
    var tasks: [TeamReviewActivityTask] = []
    var task: TeamReviewActivityTask? = nil
    var selectedID: String? = nil
    var nodes = TeamReviewActivityRole.allCases.map { TeamReviewActivityNode(role: $0, state: .idle, roleCode: $0.code) }
    var transition: TeamReviewActivityTransition? = nil
    var notice: String? = nil
    var connected = false
}

struct TeamReviewActivityEvent: Decodable {
    struct Fields: Decodable {
        var role: String? = nil
        var model: String? = nil
        var served: String? = nil
        var provider: String? = nil
        var verdict: String? = nil
        var count: Int? = nil
        var action: String? = nil
        var state: String? = nil
    }
    let seq: Int
    let at: Double
    let kind: String
    var data = Fields()
}

struct TeamReviewActivityProjection {
    let taskID: String
    private(set) var cursor = 0
    private var nodes: [TeamReviewActivityRole: TeamReviewActivityNode] = [:]
    private var lastRole: TeamReviewActivityRole?
    private var notice: String?
    private var humanArbitration = false

    mutating func ingest(_ events: [TeamReviewActivityEvent], liveAfter: Int?, now: Date) -> TeamReviewActivityTransition? {
        var latest: TeamReviewActivityTransition?
        for event in events.sorted(by: { $0.seq < $1.seq }) where event.seq > cursor {
            cursor = event.seq
            let next = apply(event)
            let age = now.timeIntervalSince1970 - event.at
            if let next, let liveAfter, event.seq > liveAfter, age >= -1, age <= 8 {
                // 同批回执后接返工时，保留回路的方向提示。
                if latest?.kind != .rework || next.kind == .rework { latest = next }
            }
        }
        return latest
    }

    func render(_ task: TeamReviewActivityTask, tasks: [TeamReviewActivityTask], selectedID: String?,
                transition: TeamReviewActivityTransition?) -> TeamReviewActivitySnapshot {
        var visible = nodes
        let role = TeamReviewActivityRole(task.stage)
        if let role, let state = Self.taskState(task.state), visible[role]?.state != .revise {
            let sameRole = visible[role]?.roleCode == task.stage
            visible[role] = TeamReviewActivityNode(role: role, state: state,
                                                   model: sameRole ? visible[role]?.model : nil, roleCode: task.stage)
        }
        if task.state == "final_approval", humanArbitration || notice == "审核意见有分歧",
           visible[.arbitration]?.state != .passed {
            visible[.arbitration] = TeamReviewActivityNode(role: .arbitration, state: .waiting, roleCode: "L5")
        }
        let rows = TeamReviewActivityRole.allCases.map { role in
            visible[role] ?? TeamReviewActivityNode(role: role, state: .idle, roleCode: role.code)
        }
        return TeamReviewActivitySnapshot(tasks: tasks, task: task, selectedID: selectedID, nodes: rows,
                                          transition: transition, notice: statusMessage(task.state), connected: true)
    }

    static func available(_ tasks: [TeamReviewActivityTask]) -> [TeamReviewActivityTask] {
        let live = tasks.filter { !$0.sim && $0.runMode != "Private" }
        let pending = live.filter { ["running", "ready", "approval", "final_approval"].contains($0.state) }
        let other = live.filter { !["running", "ready", "approval", "final_approval"].contains($0.state) }
        return Array((pending + other).prefix(16))
    }

    static func automaticTask(_ tasks: [TeamReviewActivityTask], previous: String?) -> TeamReviewActivityTask? {
        let active = tasks.filter { ReviewActivitySelection.live($0.state) }
        return active.first { $0.id == previous } ?? active.first
    }

    private mutating func apply(_ event: TeamReviewActivityEvent) -> TeamReviewActivityTransition? {
        let fields = event.data
        let role = TeamReviewActivityRole(fields.role)
        let previous = lastRole
        func pulse(_ kind: TeamReviewActivityTransition.Kind, _ from: TeamReviewActivityRole?, _ to: TeamReviewActivityRole?) -> TeamReviewActivityTransition {
            .init(id: event.seq, from: from, to: to, kind: kind, at: Date(timeIntervalSince1970: event.at))
        }
        switch event.kind {
        case "已派发":
            guard let role, let code = fields.role else { return nil }
            nodes[role] = .init(role: role, state: .running, model: Self.label(fields.model, provider: fields.provider), roleCode: code)
            lastRole = role
            if let previous, previous != role { return pulse(.handoff, previous, role) }
            return pulse(.dispatch, nil, role)
        case "成稿回执", "新快照":
            let work = nodes[.work]
            nodes[.work] = .init(role: .work, state: .returned,
                                 model: Self.label(fields.model, provider: fields.provider) ?? work?.model,
                                 roleCode: fields.role ?? work?.roleCode ?? "L2")
            lastRole = .work
            return pulse(.receipt, .work, nil)
        case "审核回执":
            guard let role, let code = fields.role else { return nil }
            let states: [String: TeamReviewActivityState] = ["pass": .passed, "revise": .revise, "block": .blocked]
            let state = states[fields.verdict ?? ""] ?? .returned
            let model = Self.label(fields.model, provider: fields.provider) ?? nodes[role]?.model
            nodes[role] = .init(role: role, state: state, model: model, roleCode: code)
            lastRole = role
            return pulse(.receipt, role, nil)
        case "调用回执":
            guard let role, let code = fields.role, let node = nodes[role], node.state != .idle,
                  node.roleCode == code, node.model == Self.label(fields.model, provider: fields.provider),
                  let model = Self.label(fields.served, provider: fields.provider) else { return nil }
            nodes[role] = .init(role: role, state: node.state, model: model, roleCode: code)
        case "返工":
            nodes.removeAll()
            lastRole = nil
            humanArbitration = false
            notice = fields.count.map { "第 \($0) 次返工" } ?? "已转返工"
            return pulse(.rework, previous, .work)
        case "审核分歧":
            notice = "审核意见有分歧"
        case "等待人工仲裁":
            humanArbitration = true
            notice = "等待人工仲裁"
            return pulse(.attention, previous, .arbitration)
        case "直接审核要求修正", "交接需修正":
            notice = "审核要求修订"
        case "熔断":
            notice = "已达返工上限"
            return pulse(.attention, previous, .work)
        case "错误", "阻断", "中断":
            if let target = role ?? previous { return pulse(.attention, target, nil) }
        case "审核失效", "修改后待复审":
            resetReviews()
            notice = event.kind
            return pulse(.attention, previous, nil)
        case "人工操作":
            if ["rereview", "restoreSnapshot", "editSnapshot"].contains(fields.action ?? "") {
                resetReviews()
                notice = "待复审"
            } else if fields.action == "approve", fields.state == "complete", humanArbitration {
                nodes[.arbitration] = .init(role: .arbitration, state: .passed, roleCode: "L5")
                return pulse(.receipt, .arbitration, nil)
            }
        case "已通过":
            notice = nil
        default:
            break
        }
        return nil
    }

    private mutating func resetReviews() {
        nodes = nodes.filter { $0.key == .work }
        lastRole = nodes[.work] == nil ? nil : .work
        humanArbitration = false
    }

    private func statusMessage(_ state: String) -> String? {
        switch state {
        case "complete": "审核已完成"
        case "approval": "等待授权"
        case "final_approval": humanArbitration || notice == "审核意见有分歧" ? "等待人工仲裁" : "等待最终授权"
        case "paused": notice ?? "任务已暂停"
        case "blocked": notice ?? "任务已阻断"
        case "fused": "已达返工上限"
        case "uncertain": "回执未定"
        default: notice
        }
    }

    private static func taskState(_ state: String) -> TeamReviewActivityState? {
        switch state {
        case "draft": .idle
        case "ready": .queued
        case "running": .running
        case "approval", "final_approval": .waiting
        case "paused": .paused
        case "blocked", "fused": .blocked
        case "uncertain": .uncertain
        default: nil
        }
    }

    private static func label(_ model: String?, provider: String?) -> String? {
        guard let model, !model.isEmpty else { return nil }
        if provider == "codex-subscription", let account = ReviewSubscriptionModel(model) { return account.slug }
        return model
    }
}

@MainActor final class TeamReviewActivityMonitor: ObservableObject {
    @Published private(set) var snapshot = TeamReviewActivitySnapshot()
    private let root: URL
    private let reviewHome: String?
    private var watcher: Task<Void, Never>?
    private var loading: Task<Void, Never>?
    private var generation = UUID()
    private var selection = UUID()
    private var selectedID: String?
    private var chosenWhileLive = false
    private var projection: TeamReviewActivityProjection?
    private var observedCursor: Int?
    private var pending = false

    init(root: URL, reviewHome: String? = ProcessInfo.processInfo.environment["TEAM_REVIEW_HOME"]) {
        self.root = root
        self.reviewHome = reviewHome
    }

    deinit { watcher?.cancel(); loading?.cancel() }

    func start() {
        guard watcher == nil else { return }
        let stamp = generation, root = root, reviewHome = reviewHome
        watcher = Task { [weak self] in
            var cursor = -1
            while !Task.isCancelled {
                do {
                    let after = cursor
                    let change = try await Task.detached(priority: .utility) {
                        try Self.request("watch", ["after": after], root: root, reviewHome: reviewHome, type: Cursor.self)
                    }.value
                    guard !Task.isCancelled, let self, generation == stamp else { return }
                    if change.cursor != cursor || !snapshot.connected { refresh() }
                    cursor = change.cursor
                    try? await Task.sleep(for: .milliseconds(ProcessInfo.processInfo.isLowPowerModeEnabled ? 900 : 350))
                } catch {
                    guard !Task.isCancelled, let self, generation == stamp else { return }
                    disconnect()
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    func stop() {
        generation = UUID()
        watcher?.cancel()
        loading?.cancel()
        watcher = nil
        loading = nil
        pending = false
        observedCursor = nil
        if snapshot.transition != nil { snapshot.transition = nil }
    }

    func select(_ id: String?) {
        guard id != selectedID else { return }
        selectedID = id
        chosenWhileLive = snapshot.tasks.first { $0.id == id }.map {
            ReviewActivitySelection.live($0.state)
        } ?? false
        selection = UUID()
        projection = nil
        observedCursor = nil
        snapshot = .init(tasks: snapshot.tasks, selectedID: id, connected: snapshot.connected)
        if watcher != nil { refresh() }
    }

    private func refresh() {
        guard loading == nil else { pending = true; return }
        let stamp = generation, ticket = selection, chosen = selectedID
        let previous = projection, priorCursor = observedCursor, wasLive = chosenWhileLive
        let root = root, reviewHome = reviewHome
        loading = Task { [weak self] in
            let response = await Task.detached(priority: .utility) {
                Result { try Self.load(chosen: chosen, wasLive: wasLive, previous: previous, priorCursor: priorCursor, root: root, reviewHome: reviewHome) }
            }.value
            guard !Task.isCancelled, let self, generation == stamp else { return }
            loading = nil
            let needsAnotherLoad = pending
            pending = false
            if selection == ticket {
                switch response {
                case .success(let result):
                    let projected = result.projection
                    projection = projected
                    observedCursor = result.cursor
                    selectedID = result.selectedID
                    if selectedID == nil { chosenWhileLive = false }
                    if let projected, let task = result.task {
                        snapshot = projected.render(task, tasks: result.tasks, selectedID: selectedID, transition: result.transition)
                    } else {
                        snapshot = .init(tasks: result.tasks, selectedID: selectedID, connected: true)
                    }
                    if result.more { refresh(); return }
                case .failure:
                    disconnect()
                }
            }
            if needsAnotherLoad { refresh() }
        }
    }

    private func disconnect() {
        observedCursor = nil
        projection = nil
        if snapshot.connected { snapshot = .init(selectedID: selectedID) }
    }

    private struct Cursor: Decodable { let cursor: Int }
    private struct Dashboard: Decodable { let cursor: Int; let tasks: [TeamReviewActivityTask] }
    private struct Update {
        let cursor: Int
        let tasks: [TeamReviewActivityTask]
        let task: TeamReviewActivityTask?
        let selectedID: String?
        let projection: TeamReviewActivityProjection?
        let transition: TeamReviewActivityTransition?
        let more: Bool
    }

    nonisolated private static func load(chosen: String?, wasLive: Bool, previous: TeamReviewActivityProjection?, priorCursor: Int?,
                                         root: URL, reviewHome: String?) throws -> Update {
        let dashboard = try request("dashboard", [:], root: root, reviewHome: reviewHome, type: Dashboard.self)
        let tasks = TeamReviewActivityProjection.available(dashboard.tasks)
        let chosenTask = tasks.first { $0.id == chosen && (!wasLive || ReviewActivitySelection.live($0.state)) }
        let target = chosenTask ?? TeamReviewActivityProjection.automaticTask(tasks, previous: previous?.taskID)
        guard let target else {
            return Update(cursor: dashboard.cursor, tasks: tasks, task: nil, selectedID: nil,
                          projection: nil, transition: nil, more: false)
        }
        let newDatabase = (priorCursor ?? -1) > dashboard.cursor
        var projection = !newDatabase && previous?.taskID == target.id
            ? previous ?? TeamReviewActivityProjection(taskID: target.id) : TeamReviewActivityProjection(taskID: target.id)
        let page = try request("events", ["id": target.id, "after": projection.cursor],
                               root: root, reviewHome: reviewHome, type: [TeamReviewActivityEvent].self)
        let events = page.filter { $0.seq <= dashboard.cursor }
        let transition = projection.ingest(events, liveAfter: newDatabase ? nil : priorCursor, now: Date())
        return Update(cursor: dashboard.cursor, tasks: tasks, task: target, selectedID: chosenTask?.id,
                      projection: projection, transition: transition, more: events.count == 150)
    }

    nonisolated private static func request<T: Decodable>(_ op: String, _ arguments: ReviewJSON,
                                                         root: URL, reviewHome: String?, type: T.Type) throws -> T {
        let value = try ReviewRPC.call(op, arguments, root: root, reviewHome: reviewHome, connectedOnly: true)
        let data = try JSONSerialization.data(withJSONObject: value)
        return try JSONDecoder().decode(type, from: data)
    }
}
