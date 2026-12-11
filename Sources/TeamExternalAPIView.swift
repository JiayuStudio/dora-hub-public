import SwiftUI

struct TeamAPIActivity: Identifiable, Equatable {
    enum Phase: Equatable {
        case connecting, receiving, toolRunning, completed, toolReturned
        case failed(String)

        var running: Bool { self == .connecting || self == .receiving || self == .toolRunning }
        var text: String {
            switch self {
            case .connecting: return "等待回传"
            case .receiving: return "回传中"
            case .toolRunning: return "工具执行中"
            case .completed: return "回传完成"
            case .toolReturned: return "工具已返回"
            case .failed(let detail): return detail
            }
        }
        var color: Color {
            switch self {
            case .connecting, .toolRunning: return TeamInstrumentTheme.externalAPI
            case .receiving: return TeamInstrumentTheme.blue
            case .completed, .toolReturned: return TeamInstrumentTheme.cache
            case .failed: return TeamInstrumentTheme.jetRed.color
            }
        }
    }

    let path: TeamAPIPath
    let phase: Phase
    let started: Date
    var model: String? = nil
    var detail: String? = nil
    var id: String { path.id }

    static func errorLabel(_ event: RouteEvent) -> String? {
        if let code = event.http, code >= 400 { return "HTTP \(code)" }
        if event.apiFailureWithoutReceipt { return "请求失败" }
        switch event.phase {
        case "interrupted": return "回传中断"
        case "canceled", "cancelled": return "已取消"
        case "failed": return "连接失败"
        default: return nil
        }
    }

    static func read(lanes: [TeamRouteLane], tools: [TeamToolActivity], now: Date,
                     gatewayReceipts: [RouteEvent] = []) -> [Self] {
        let observed = lanes.filter { $0.running || now.timeIntervalSince($0.event.at) < 8 }.map(\.event)
        let visible = Set(observed.map(\.id))
        let recent = gatewayReceipts.filter { $0.isGatewayCall && RouteEvent.terminalPhases.contains($0.phase) }
            .sorted { $0.at > $1.at }.prefix(6).filter { !visible.contains($0.id) }
        let models = (observed + recent).compactMap { event -> Self? in
            guard let path = event.externalAPIPath else { return nil }
            let phase: Phase
            switch event.phase {
            case "connecting": phase = .connecting
            case "streaming": phase = .receiving
            case "completed": phase = .completed
            default: phase = .failed(errorLabel(event) ?? "已结束")
            }
            return Self(path: path, phase: phase, started: event.openedAt ?? event.at, model: teamDisplayModel(event.model), detail: event.gatewaySummary)
        }
        let calls = tools.filter { !$0.apiTargets.isEmpty }.flatMap { tool -> [Self] in
            let phase: Phase
            if tool.isPending {
                guard now.timeIntervalSince(tool.at) < 120 else { return [] }
                phase = .toolRunning
            } else {
                guard now.timeIntervalSince(tool.returnedAt ?? tool.executionEndedAt ?? tool.at) < 8 else { return [] }
                if let http = tool.apiHTTP, !(200..<300).contains(http) { phase = .failed("HTTP \(http)") }
                else if let failure = tool.failure { phase = .failed(failure) }
                else { phase = tool.returned ? .toolReturned : .failed("无工具回执") }
            }
            let observedAt = tool.apiHTTP == nil ? tool.at : (tool.returnedAt ?? tool.at)
            return tool.apiPaths.map { Self(path: $0, phase: phase, started: observedAt) }
        }
        return (models + calls).sorted {
            $0.started == $1.started ? $0.id < $1.id : $0.started > $1.started
        }
    }
}

struct TeamAPIActivityStrip: View {
    let entries: [TeamAPIActivity]
    let packets: [TeamDataPulse]
    let active: Bool
    var previewTime: Date? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let pending = entries.filter(\.phase.running).count
        let signals = Dictionary(grouping: packets.filter { shape($0.stage) != nil }) { $0.api?.id ?? "" }
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.left.arrow.right.circle.fill").font(.system(size: 19, weight: .medium))
                    .foregroundStyle(TeamInstrumentTheme.externalAPI).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("外部 API").font(.system(size: 12, weight: .semibold))
                    Text(!active ? "已暂停" : pending > 0 ? "\(pending) 路进行中" : entries.isEmpty ? "等待请求" : "最近请求")
                        .font(.system(size: 10).monospacedDigit()).foregroundStyle(TeamInstrumentTheme.annotation)
                }
            }.frame(width: 110, alignment: .leading).accessibilityElement(children: .combine).fixedSize()
            if entries.isEmpty {
                Spacer(minLength: 0)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active || reduceMotion || signals.isEmpty || previewTime != nil)) { timeline in
                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 6) {
                            ForEach(entries) { entry in
                                let now = previewTime ?? timeline.date
                                let motions = active && !reduceMotion ? (signals[entry.id] ?? []).filter {
                                    let age = now.timeIntervalSince($0.at)
                                    return age >= 0 && age < 0.64
                                } : []
                                tile(entry, motions: Array(motions.suffix(3)), now: now)
                            }
                        }.padding(.horizontal, 1).padding(.vertical, 3)
                    }.scrollIndicators(.never)
                }
            }
        }.frame(height: 52).padding(.horizontal, 16)
            .background(Color.primary.opacity(0.035))
            .accessibilityElement(children: .contain)
    }

    private enum Beam { case send, reply, fault }
    private func shape(_ stage: TeamFlowStage) -> Beam? {
        switch stage {
        case .request, .toolCall: return .send
        case .connected, .text, .completed, .toolReturn, .streaming: return .reply
        case .failed: return .fault
        case .input, .cache: return nil
        }
    }

    private func tile(_ entry: TeamAPIActivity, motions: [TeamDataPulse], now: Date) -> some View {
        let beam = motions.last.flatMap { shape($0.stage) }
        let status = beam == .send ? (entry.path.tool ? "派发工具" : "派发请求") : entry.phase.text
        let color = beam == .send ? TeamInstrumentTheme.externalAPI : entry.phase.color
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image(systemName: entry.path.tool ? "terminal" : "network")
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(TeamInstrumentTheme.externalAPI)
                    .accessibilityHidden(true)
                Text(entry.path.name).font(.system(size: 11, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
            }
            HStack(spacing: 6) {
                Canvas { context, size in draw(context, size: size, motions: motions, now: now, color: color) }
                    .frame(width: 48, height: 9).accessibilityHidden(true)
                Text(status).font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(color).lineLimit(1)
            }
        }.padding(.horizontal, 7).frame(width: 135, height: 40, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 4).fill(color.opacity(scheme == .dark ? 0.15 : 0.075))
                    .shadow(color: .black.opacity(0.14), radius: 1.2, x: 0, y: 1)
            }
            .overlay { RoundedRectangle(cornerRadius: 4).strokeBorder(color.opacity(beam == nil ? 0.36 : 0.85), lineWidth: 1) }
            .help([entry.path.name, entry.model, entry.phase.text, entry.detail, entry.started.formatted(date: .omitted, time: .standard)].compactMap { $0 }.joined(separator: " · "))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([entry.path.name, entry.path.tool ? "工具" : entry.model, entry.phase.text, entry.detail].compactMap { $0 }.joined(separator: "，"))
    }

    private func draw(_ context: GraphicsContext, size: CGSize, motions: [TeamDataPulse], now: Date, color: Color) {
        let left = 4.0, right = size.width - 4
        let middle = size.height / 2
        for y in [middle - 1, middle + 1] {
            var rail = Path()
            rail.move(to: CGPoint(x: left, y: y))
            rail.addLine(to: CGPoint(x: right, y: y))
            context.stroke(rail, with: .color(color.opacity(0.32)), lineWidth: 0.8)
        }
        for x in [left, right] {
            let port = Path(roundedRect: CGRect(x: x - 2.8, y: middle - 3, width: 5.6, height: 6), cornerRadius: 1)
            context.fill(port, with: .color(TeamInstrumentTheme.pipeLining))
            context.stroke(port, with: .color(color.opacity(0.84)), lineWidth: 0.9)
        }
        for motion in motions {
            guard let beam = shape(motion.stage) else { continue }
            let age = now.timeIntervalSince(motion.at)
            let ink = beam == .fault ? TeamInstrumentTheme.jetRed.color : beam == .send ? TeamInstrumentTheme.jetViolet.color : TeamInstrumentTheme.jetBlue.color
            if beam != .fault {
                for delay in [0.0, 0.12, 0.24] {
                    let progress = (age - delay) / 0.27
                    guard (0...1).contains(progress) else { continue }
                    let direction = beam == .send ? 1.0 : -1.0
                    let x = (beam == .send ? left : right) + direction * (right - left) * progress
                    let tail = x - direction * min((right - left) * progress, 13)
                    var streak = Path()
                    streak.move(to: CGPoint(x: tail, y: middle))
                    streak.addLine(to: CGPoint(x: x, y: middle))
                    context.drawLayer { shadow in
                        shadow.addFilter(.blur(radius: 2))
                        shadow.stroke(streak, with: .color(ink), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    }
                    context.stroke(streak, with: .color(ink), style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                    context.fill(Path(ellipseIn: CGRect(x: x - 1.05, y: middle - 0.8, width: 2.1, height: 1.6)), with: .color(.white))
                }
            }
            let hit = beam == .fault ? age / 0.6 : (age - 0.42) / 0.22
            if (0..<1).contains(hit) {
                let x = beam == .send ? right : left
                let radius = 2.0 + hit * 3
                let ring = Path(ellipseIn: CGRect(x: x - radius, y: middle - radius, width: radius * 2, height: radius * 2))
                context.stroke(ring, with: .color(ink.opacity(1 - hit)), lineWidth: 1.3)
            }
        }
    }
}
