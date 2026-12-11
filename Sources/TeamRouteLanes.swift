import Foundation

extension RouteEvent {
    static let terminalPhases: Set<String> = ["completed", "failed", "interrupted", "canceled", "cancelled"]

    var isGatewayCall: Bool { role == "gateway" }

    var gatewaySummary: String? {
        guard isGatewayCall else { return nil }
        return (["本地网关", operation] + [reasoningEffort, tokens.map { "\($0.total.formatted()) Token" }].compactMap { $0 })
            .joined(separator: " · ")
    }

    var externalAPI: Bool { destination == "api" && !provider.isEmpty }

    var apiFailureWithoutReceipt: Bool {
        externalAPI && phase == "failed" && http == nil && startedAt == nil
    }

    var apiErrorLabel: String? {
        if let http, http >= 400 { return "HTTP \(http)" }
        if apiFailureWithoutReceipt { return "请求失败" }
        switch phase {
        case "interrupted": return "回传中断"
        case "canceled", "cancelled": return "已取消"
        case "failed": return "连接失败"
        default: return nil
        }
    }
}

struct TeamRouteGraphLayout {
    let size: CGSize
    let count: Int
    let offset: CGFloat
    var wrapsRouteName = false
    var inset: CGFloat { size.width < 300 ? 45 : min(84, max(76, size.width * 0.16)) }
    var laneWidth: CGFloat { max(0, size.width - inset - 10) }
    var stacked: Bool { laneWidth < 360 }
    var preferredRow: CGFloat { wrapsRouteName ? 48 : stacked ? 38 : 28 }
    var row: CGFloat {
        guard count > 0 else { return preferredRow }
        return max(wrapsRouteName ? 43 : stacked ? 28 : 23, min(preferredRow, floor(size.height / CGFloat(count))))
    }
    var hub: CGPoint {
        let first = max(row / 2, row / 2 + offset)
        let last = min(size.height - row / 2, CGFloat(count) * row - row / 2 + offset)
        return CGPoint(x: (inset - 16) / 2, y: max(0, min(size.height, last >= first ? (first + last) / 2 : size.height / 2)))
    }
    func center(_ index: Int) -> CGFloat { CGFloat(index) * row + row / 2 + offset }
    func visible(_ index: Int) -> Bool { center(index) + row / 2 > 0 && center(index) - row / 2 < size.height }
}

struct TeamRouteGroup: Identifiable {
    let id: String
    var members: [TeamRouteLane]
    var lane: TeamRouteLane {
        members.first { $0.event.phase == "streaming" } ?? members[0]
    }

    static func make(_ lanes: [TeamRouteLane]) -> [Self] {
        var groups: [Self] = []
        var positions: [String: Int] = [:]
        for lane in lanes {
            let event = lane.event
            let fields = [event.parentID ?? event.taskID ?? event.id, event.accountID ?? event.provider,
                          event.providerID ?? event.destination, teamModelSlug(event.model), lane.running ? "live" : "recent"]
            let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
            if let index = positions[key] {
                groups[index].members.append(lane)
            } else {
                positions[key] = groups.count
                groups.append(Self(id: key, members: [lane]))
            }
        }
        return groups
    }
}

struct TeamRouteLane: Identifiable {
    let id: String
    let event: RouteEvent
    let running: Bool
    var account: String { event.accountName ?? (event.destination == "api" ? event.provider : "官方账号") }
    func conversationNumber(_ numbers: [String: String]) -> String? {
        event.parentID.flatMap { numbers[$0] } ?? event.taskID.flatMap { numbers[$0] }
    }
    var state: String {
        switch event.phase {
        case "connecting": return "连接"
        case "streaming": return event.shortTask
        case "queued": return "排队"
        case "review": return "待验收"
        case "failed": return "未接通"
        case "interrupted", "canceled", "cancelled": return "中断"
        default: return "结束"
        }
    }

    static func make(_ events: [RouteEvent], connected: Bool, now: Date = Date()) -> [TeamRouteLane] {
        var latest: [String: TeamRouteLane] = [:]
        for event in events where event.destination == "official" || event.destination == "api" {
            let running = ["connecting", "streaming"].contains(event.phase)
            guard running ? connected : RouteEvent.terminalPhases.contains(event.phase) else { continue }
            let fields = [event.taskID ?? event.id, event.accountID ?? event.provider, teamModelSlug(event.model), event.role ?? "main"]
            let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
            if let old = latest[key], old.running != running ? old.running : old.event.at > event.at { continue }
            latest[key] = TeamRouteLane(id: key, event: event, running: running)
        }
        return latest.values.filter {
            $0.running || now.timeIntervalSince($0.event.at) < 30
        }.sorted {
            if $0.running != $1.running { return $0.running }
            if $0.event.at != $1.event.at { return $0.event.at > $1.event.at }
            return $0.id < $1.id
        }
    }
}

// A refresh with no matching snapshot is not a new empty route state.
struct TeamRouteFeed {
    var profile = officialMultiProfile
    private var port: Int?
    private var last: RouteSnapshot?

    func streamingEvents(now: Date) -> [RouteEvent] {
        guard let last, now.timeIntervalSince(last.updatedAt) < 20 else { return [] }
        return last.events.filter { ($0.destination == "official" || $0.destination == "api") && $0.phase == "streaming" }
    }

    var receipts: [RouteEvent] {
        last?.events.filter { $0.phase != "approval" && ($0.destination == "official" || $0.destination == "api") }
            .sorted { ($0.openedAt ?? $0.at) > ($1.openedAt ?? $1.at) } ?? []
    }

    // Keep simultaneous requests visible even when they share a conversation.
    // that share a conversation, account and model.
    func connections(now: Date = Date()) -> [TeamRouteLane] {
        guard port != nil, let last else { return [] }
        let connected = now.timeIntervalSince(last.updatedAt) < 20
        return last.events.compactMap { event in
            guard event.destination == "official" || event.destination == "api" else { return nil }
            let running = ["connecting", "streaming"].contains(event.phase)
            guard running ? connected : RouteEvent.terminalPhases.contains(event.phase) && now.timeIntervalSince(event.at) < 30 else { return nil }
            return TeamRouteLane(id: event.id, event: event, running: running)
        }.sorted {
            let left = $0.event.openedAt ?? $0.event.startedAt ?? $0.event.at
            let right = $1.event.openedAt ?? $1.event.startedAt ?? $1.event.at
            return left == right ? $0.id < $1.id : left < right
        }
    }

    mutating func update(port: Int?, reading: RouteSnapshot?, now: Date = Date()) -> [TeamRouteLane] {
        if self.port != port { self.port = port; last = nil }
        guard let port else { return [] }
        if var reading, reading.port == port, reading.profile == profile,
           reading.updatedAt >= (last?.updatedAt ?? .distantPast) {
            if profile == TeamGatewaySettings.profile {
                for i in reading.events.indices { reading.events[i].role = "gateway" }
            }
            last = reading
        }
        guard let last else { return [] }
        return TeamRouteLane.make(last.events, connected: now.timeIntervalSince(last.updatedAt) < 20, now: now)
    }
}

struct TeamOutputRates {
    private struct Sample { let at: Date; let count: Double }
    private var samples: [String: [Sample]] = [:]

    // Sum independent streams, even when the route diagram folds them into one lane.
    mutating func measure(_ events: [RouteEvent], now: Date) -> [String: Double] {
        var next: [String: [Sample]] = [:]
        var rates: [String: Double] = [:]
        for event in events {
            guard let account = event.accountID ?? event.providerID, let count = event.estimatedOutputTokens else { continue }
            var history = (samples[event.id] ?? []).filter { now.timeIntervalSince($0.at) <= 7 }
            if let first = history.first, count >= first.count {
                let seconds = now.timeIntervalSince(first.at)
                if seconds >= 1 { rates[account, default: 0] += (count - first.count) / seconds }
            } else { history.removeAll() }
            history.append(Sample(at: now, count: count))
            next[event.id] = history
        }
        samples = next
        return rates
    }
}

struct TeamModelTotal: Identifiable, Equatable {
    let id: String
    let name: String
    let tokens: Int64
    var estimatedUSD: Double? = nil

    // OpenAI API Standard text rates per million tokens (short context), checked 2026-11-10.
    // https://developers.openai.com/api/docs/pricing
    private static let rates: [String: (input: Double, cached: Double, output: Double)] = [
        "gpt-6-astra": (10, 1, 50),
        "gpt-6.1-sol": (2, 0.10, 10),
        "gpt-6.1-terra": (1, 0.05, 5),
        "gpt-6-sol": (2, 0.20, 10),
        "gpt-6-luna": (0.10, 0.01, 0.50),
        "gpt-5.6-sol": (4, 0.40, 20),
        "gpt-5.6-terra": (2, 0.20, 12),
        "gpt-5.6-luna": (0.20, 0.02, 1.20)
    ]

    static func merged(_ ledgers: [UsageLedger], catalog: [[String: Any]]) -> [Self] {
        var totals: [String: TokenUsage] = [:]
        var incomplete = Set<String>()
        var names: [String: String] = [:]
        for model in catalog {
            if let slug = model["slug"] as? String, let name = model["display_name"] as? String {
                names[slug.lowercased()] = name
            }
        }
        for ledger in ledgers {
            for (model, usage) in ledger.models where usage.total > 0 {
                let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let route = trimmed.split(separator: "/", maxSplits: 2)
                let value = route.count == 3 && route[0] == "official" ? String(route[2]) : trimmed
                var slug = value.components(separatedBy: "·").last!.trimmingCharacters(in: .whitespaces)
                    .split(whereSeparator: \.isWhitespace).joined(separator: "-")
                guard !slug.isEmpty else { continue }
                if slug.first?.isNumber == true { slug = "gpt-" + slug }
                totals[slug, default: TokenUsage()].add(usage)
                if usage.input < 0 || usage.output < 0 || usage.cached < 0 || usage.cacheWrite < 0 ||
                    usage.total != usage.input + usage.output || usage.cached + usage.cacheWrite > usage.input {
                    incomplete.insert(slug)
                }
            }
        }
        return totals.map { id, usage in
            let display: String
            if id.hasPrefix("gpt-"), id.dropFirst(4).first?.isNumber == true {
                display = "GPT-" + (names[id] ?? id).dropFirst(4).replacingOccurrences(of: "-", with: " ").capitalized
            } else {
                display = names[id] ?? (id.hasPrefix("gpt-") ? "GPT " + id.dropFirst(4).split(separator: "-").joined(separator: " ").capitalized
                                                           : id.split(separator: "-").joined(separator: " ").capitalized)
            }
            var dollars: Double?
            if let rate = rates[id], !incomplete.contains(id) {
                let uncached = Double(usage.input - usage.cached - usage.cacheWrite)
                // Reasoning is already included in output. Cache writes use the 30-minute rate.
                dollars = (uncached * rate.input + Double(usage.cached) * rate.cached +
                           Double(usage.cacheWrite) * rate.input * 1.25 + Double(usage.output) * rate.output) / 1_000_000
            }
            return Self(id: id, name: display, tokens: usage.total, estimatedUSD: dollars)
        }.sorted { $0.tokens == $1.tokens ? $0.id < $1.id : $0.tokens > $1.tokens }
    }
}

enum TeamPane: String, Codable, CaseIterable {
    case quota, route, performance, calls, review, models

    var title: String {
        switch self {
        case .quota: return "账号额度"
        case .route: return "实时路由"
        case .performance: return "本机性能"
        case .calls: return "服务调用"
        case .review: return "迷你 Westworld"
        case .models: return "模型统计"
        }
    }
}

enum TeamPanelStyle: String, Codable, CaseIterable {
    case standard, compact, icon

    var title: String {
        switch self {
        case .standard: return "标准"
        case .compact: return "紧凑"
        case .icon: return "图标"
        }
    }
    var cardWidth: CGFloat { self == .standard ? 282 : self == .compact ? 236 : 206 }
    func performanceColumns(width: CGFloat) -> Int {
        return width >= (self == .standard ? 420 : self == .compact ? 354 : 315) ? 4 : 2
    }
}

struct PanelPreferences: Codable {
    var pinned = true
    var dock = false
    var quotaShare: Double?
    var modelShare: Double?
    var paneShares: [String: Double]?
    var hiddenPanes: Set<TeamPane>?
    var style: TeamPanelStyle?
    var dockFields: Set<String>?
    var reviewPaneConfigured: Bool?
}

struct TeamPanelSplit {
    static let handle: CGFloat = 17
    let available: CGFloat
    let dividerHeight: CGFloat
    var contentHeight: CGFloat { available + CGFloat(TeamPane.allCases.count - 1) * dividerHeight }
    let heights: [TeamPane: CGFloat]
    private let hidden: Set<TeamPane>
    private let floors: [TeamPane: CGFloat]
    private let weights: [TeamPane: Double]
    private let free: CGFloat

    init(height: CGFloat, performanceHeight: CGFloat, reviewHeight: CGFloat, quotaHeight: CGFloat, routeHeight: CGFloat,
         modelHeight: CGFloat, saved: PanelPreferences, readingMinimums: [TeamPane: CGFloat] = [:], dividerHeight: CGFloat = Self.handle) {
        self.dividerHeight = dividerHeight
        let panes = TeamPane.allCases
        let hidden = saved.hiddenPanes ?? []
        let normal = readingMinimums.isEmpty
            ? [.quota: 60, .route: 46, .performance: performanceHeight, .calls: 66, .review: reviewHeight, .models: 54]
            : readingMinimums
        let collapsed: [TeamPane: CGFloat] = [.quota: 0, .route: 23, .performance: 18, .calls: 18, .review: 24, .models: 24]
        let minimum = Dictionary(uniqueKeysWithValues: panes.map { pane in
            (pane, (hidden.contains(pane) ? collapsed[pane] : normal[pane]) ?? 0)
        })
        let totalMinimum = minimum.values.reduce(0, +)
        let viewport = max(0, height - CGFloat(panes.count - 1) * dividerHeight)
        // 留少量可分配高度，使窄窗进入滚动模式后仍能拖动分栏。
        let room = readingMinimums.isEmpty || viewport >= totalMinimum ? viewport : totalMinimum + min(18, dividerHeight)
        let scale = min(1, room / max(1, totalMinimum))
        let floors = minimum.mapValues { $0 * scale }
        let free = max(0, room - floors.values.reduce(0, +))
        let active = panes.filter { !hidden.contains($0) }

        let desired: [TeamPane: CGFloat] = [
            .quota: saved.quotaShare.map { CGFloat($0) * room } ?? (readingMinimums.isEmpty ? min(quotaHeight, room * 0.54) : min(quotaHeight, room)),
            .route: routeHeight,
            .performance: performanceHeight,
            .calls: normal[.calls] ?? 66,
            .review: reviewHeight,
            .models: saved.modelShare.map { CGFloat($0) * room } ?? min(modelHeight, room * 0.32)
        ]
        var defaults = Dictionary(uniqueKeysWithValues: panes.map {
            ($0, Double(max(0, (desired[$0] ?? 0) - (normal[$0] ?? 0))))
        })
        if !readingMinimums.isEmpty, !hidden.contains(.quota), free > 0 {
            let needed = max(0, quotaHeight - (floors[.quota] ?? 0))
            let quotaShare = min(1, needed / free)
            let others = active.filter { $0 != .quota }.reduce(0.0) { $0 + defaults[$1, default: 0] }
            defaults[.quota] = quotaShare >= 1 ? 1 : Double(quotaShare / (1 - quotaShare)) * max(1, others)
            if quotaShare >= 1 {
                for pane in active where pane != .quota { defaults[pane] = 0 }
            }
        }
        let remainder = readingMinimums.isEmpty ? max(0, Double(room - normal.values.reduce(0, +)) - defaults.values.reduce(0, +)) : 0
        defaults[.route, default: 0] += remainder
        var basis = Dictionary(uniqueKeysWithValues: panes.map { pane in
            let previous = saved.paneShares?[pane.rawValue]
            return (pane, previous.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? defaults[pane, default: 0])
        })
        if active.allSatisfy({ basis[$0, default: 0] == 0 }) {
            for pane in active { basis[pane] = 1 }
        }
        let total = active.reduce(0.0) { $0 + basis[$1, default: 0] }
        heights = Dictionary(uniqueKeysWithValues: panes.map { pane in
            let extra = hidden.contains(pane) || total <= 0 ? 0 : free * CGFloat(basis[pane, default: 0] / total)
            return (pane, floors[pane, default: 0] + extra)
        })
        self.available = room; self.hidden = hidden; self.floors = floors; self.weights = basis; self.free = free
    }

    subscript(_ pane: TeamPane) -> CGFloat { heights[pane, default: 0] }

    func next(after pane: TeamPane) -> TeamPane? {
        guard !hidden.contains(pane), let index = TeamPane.allCases.firstIndex(of: pane) else { return nil }
        return TeamPane.allCases.dropFirst(index + 1).first { !hidden.contains($0) }
    }

    func position(after pane: TeamPane) -> CGFloat {
        let preceding = TeamPane.allCases.prefix { $0 != pane }
        return preceding.reduce(self[pane]) { $0 + self[$1] + dividerHeight }
    }

    func resized(after left: TeamPane, position: CGFloat) -> [String: Double]? {
        guard free > 0, let right = next(after: left) else { return nil }
        let delta = min(self[right] - floors[right, default: 0],
                        max(floors[left, default: 0] - self[left], position - self.position(after: left)))
        let sum = TeamPane.allCases.filter { !hidden.contains($0) }.reduce(0.0) { $0 + weights[$1, default: 0] }
        var result = weights
        result[left] = Double(max(0, self[left] + delta - floors[left, default: 0]) / free) * sum
        result[right] = Double(max(0, self[right] - delta - floors[right, default: 0]) / free) * sum
        return Dictionary(uniqueKeysWithValues: result.map { ($0.key.rawValue, $0.value) })
    }

    static func modelColumns(width: CGFloat) -> Int {
        min(4, max(1, Int((width + 8) / 150)))
    }
}

func teamModelSlug(_ route: String) -> String {
    if route.hasPrefix("official/") || route.hasPrefix("api/") {
        return route.split(separator: "/", maxSplits: 2).last.map(String.init) ?? route
    }
    return route
}

func teamDisplayModel(_ route: String) -> String {
    let slug = teamModelSlug(route)
    let name = teamShortModelName([:], slug: slug)
    return slug.hasPrefix("gpt-") ? "GPT-" + name : slug == "codex-auto-review" ? "Codex Auto Review" : name
}

struct TeamModelMetrics {
    let events: [RouteEvent]
    var count: Int { events.count }
    var completed: Int { events.filter { $0.phase == "completed" }.count }
    var firstOutputMedian: TimeInterval? {
        let times = events.compactMap { event -> TimeInterval? in
            guard let started = event.startedAt, let opened = event.openedAt else { return nil }
            return max(0, started.timeIntervalSince(opened))
        }.sorted()
        guard !times.isEmpty else { return nil }
        let mid = times.count / 2
        return times.count.isMultiple(of: 2) ? (times[mid - 1] + times[mid]) / 2 : times[mid]
    }
}
