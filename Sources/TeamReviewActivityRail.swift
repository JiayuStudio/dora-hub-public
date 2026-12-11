import SwiftUI

struct TeamReviewActivityRail: View {
    var snapshot: TeamReviewActivitySnapshot
    var active: Bool
    var select: (String?) -> Void
    @Environment(\.signalSkin) private var skin
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse: Pulse?

    private static let roles: [TeamReviewActivityRole] = [.work, .forward, .reverse, .arbitration]
    private static let pulseSeconds = 0.76

    private var sendColor: Color {
        SignalMaterial.accent(for: skin) ?? TeamInstrumentTheme.amber
    }

    private var receiveColor: Color {
        switch skin {
        case .graphiteCoral: SignalMaterial.graphiteForeground
        case .blackOrange: .white
        default: TeamInstrumentTheme.blue
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            header
            if snapshot.task != nil {
                track
                if let notice = snapshot.notice, !notice.isEmpty {
                    Text(notice)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(notice)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(TeamTitleSurface())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("westworld-review-rail")
        .onChange(of: snapshot.transition?.id) { _, _ in
            guard active, snapshot.connected, !reduceMotion,
                  let task = snapshot.task, let event = snapshot.transition else {
                pulse = nil
                return
            }
            pulse = Pulse(event: event, taskID: task.id, startedAt: Date())
        }
        .onChange(of: active) { _, next in if !next { pulse = nil } }
        .task(id: pulse?.event.id) {
            guard let id = pulse?.event.id else { return }
            try? await Task.sleep(for: .seconds(Self.pulseSeconds))
            if !Task.isCancelled, pulse?.event.id == id { pulse = nil }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Label("审核链", systemImage: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
            if let task = snapshot.task {
                Text("R\(task.level)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("审核等级 R\(task.level)")
            }
            if let state = connectionLabel {
                Text(state)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if !snapshot.tasks.isEmpty {
                Menu {
                    taskOption("自动跟随", id: nil)
                    Divider()
                    ForEach(snapshot.tasks) { task in
                        taskOption(taskLabel(task), id: task.id)
                    }
                } label: {
                    Text(menuTitle)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 220, alignment: .trailing)
                }
                .font(.system(size: 11))
                .menuStyle(.borderlessButton)
                .frame(maxWidth: 245, alignment: .trailing)
                .help(menuTitle)
                .accessibilityLabel("选择审核任务")
                .accessibilityValue(menuTitle)
            }
        }
    }

    private var connectionLabel: String? {
        if !active { return "观察已暂停" }
        if !snapshot.connected {
            return snapshot.task == nil ? "审核服务未连接" : "审核服务未连接，显示上次状态"
        }
        if snapshot.task == nil { return "暂无进行中的审核" }
        return nil
    }

    private var menuTitle: String {
        guard let task = snapshot.task else { return "自动跟随" }
        let title = taskLabel(task)
        return snapshot.selectedID == nil ? "自动跟随 · \(title)" : title
    }

    private func taskLabel(_ task: TeamReviewActivityTask) -> String {
        if task.title.isEmpty { return String(task.id.prefix(8)) }
        if snapshot.tasks.contains(where: { $0.id != task.id && $0.title == task.title }) {
            return "\(task.title) · \(task.id.prefix(6))"
        }
        return task.title
    }

    private func taskOption(_ title: String, id: String?) -> some View {
        Button { select(id) } label: {
            if snapshot.selectedID == id { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
    }

    private var track: some View {
        VStack(spacing: 2) {
            ZStack {
                Canvas { context, size in
                    let first = point(.work, size: size)
                    let last = point(.arbitration, size: size)
                    var path = Path()
                    path.move(to: first)
                    path.addLine(to: last)
                    context.stroke(path, with: .color(.primary.opacity(0.24)),
                                   style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
                if active, snapshot.connected, !reduceMotion, let pulse, pulse.taskID == snapshot.task?.id {
                    pulseView(pulse)
                }
                HStack(spacing: 0) {
                    ForEach(Self.roles, id: \.self) { role in
                        let state = node(role)?.state ?? .idle
                        Image(systemName: symbol(for: state))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(tint(for: state))
                            .frame(width: 19, height: 19)
                            .background(TeamTitleSurface().clipShape(Circle()))
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(height: 25)
            .accessibilityHidden(true)

            GeometryReader { geometry in
                let width = geometry.size.width / CGFloat(Self.roles.count)
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Self.roles, id: \.self) { role in
                        nodeReadout(role, width: width)
                    }
                }
            }.frame(height: 42)
        }
    }

    private func node(_ role: TeamReviewActivityRole) -> TeamReviewActivityNode? {
        snapshot.nodes.first { $0.role == role }
    }

    private func nodeReadout(_ role: TeamReviewActivityRole, width: CGFloat) -> some View {
        let node = node(role)
        let state = node?.state ?? .idle
        let code = node?.roleCode ?? role.code
        return VStack(spacing: 2) {
            HStack(spacing: 4) {
                Text(code).font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text(role.title).font(.system(size: 11, weight: .semibold))
            }.lineLimit(1)
            Text(state.title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(tint(for: state))
                .lineLimit(1)
            if let model = node?.model, !model.isEmpty {
                Text(model)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model)
            }
        }
        .padding(.horizontal, 4)
        .frame(width: width)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(code) \(role.title)")
        .accessibilityValue([state.title, node?.model].compactMap { $0 }.joined(separator: "，"))
    }

    private func symbol(for state: TeamReviewActivityState) -> String {
        switch state {
        case .idle: "circle"
        case .queued: "clock"
        case .running: "bolt.circle.fill"
        case .returned: "arrow.down.circle.fill"
        case .passed: "checkmark.circle.fill"
        case .revise: "arrow.uturn.backward.circle.fill"
        case .blocked: "xmark.octagon.fill"
        case .waiting: "hand.raised.circle"
        case .paused: "pause.circle"
        case .uncertain: "questionmark.circle"
        }
    }

    private func tint(for state: TeamReviewActivityState) -> Color {
        switch state {
        case .idle, .queued, .paused: .secondary
        case .running, .revise, .waiting, .uncertain: sendColor
        case .returned, .passed: receiveColor
        case .blocked: SignalMaterial.accent(for: skin) ?? TeamInstrumentTheme.stop
        }
    }

    private func point(_ role: TeamReviewActivityRole, size: CGSize) -> CGPoint {
        let index = Self.roles.firstIndex(of: role) ?? 0
        return CGPoint(x: size.width * (CGFloat(index) + 0.5) / CGFloat(Self.roles.count), y: size.height / 2)
    }

    private func pulseView(_ pulse: Pulse) -> some View {
        TimelineView(.animation(minimumInterval: 1.0 / 45)) { timeline in
            Canvas { context, size in
                let progress = max(0, min(1, timeline.date.timeIntervalSince(pulse.startedAt) / Self.pulseSeconds))
                let color: Color
                switch pulse.event.kind {
                case .receipt: color = receiveColor
                case .attention: color = TeamInstrumentTheme.stop
                case .rework: color = TeamInstrumentTheme.amber
                case .dispatch, .handoff: color = sendColor
                }
                let path = pulsePath(pulse.event, size: size)
                let trailEnd = 1 - pow(1 - progress, 1.65)
                let trailStart = max(0, trailEnd - 0.23)
                let opacity = min(1, (1 - progress) * 5)
                context.stroke(path.trimmedPath(from: trailStart, to: trailEnd),
                               with: .color(color.opacity(opacity * 0.25)), style: StrokeStyle(lineWidth: 5, lineCap: .round))
                context.stroke(path.trimmedPath(from: max(trailStart, trailEnd - 0.09), to: trailEnd),
                               with: .color(color.opacity(opacity)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func pulsePath(_ event: TeamReviewActivityTransition, size: CGSize) -> Path {
        var path = Path()
        if let from = event.from, let to = event.to, from != to {
            let start = point(from, size: size)
            let end = point(to, size: size)
            path.move(to: start)
            if event.kind == .rework {
                let returnDepth = size.height * 0.95
                path.addQuadCurve(to: end, control: CGPoint(x: (start.x + end.x) / 2, y: returnDepth))
            } else {
                path.addLine(to: end)
            }
        } else if let role = event.to ?? event.from {
            let center = point(role, size: size)
            let top = CGPoint(x: center.x - 20, y: 1.5)
            let edge = CGPoint(x: center.x + 19, y: 1.5)
            path.move(to: event.kind == .receipt ? center : top)
            path.addQuadCurve(to: event.kind == .receipt ? edge : center,
                              control: CGPoint(x: center.x, y: 0))
        }
        return path
    }

    private struct Pulse {
        let event: TeamReviewActivityTransition
        let taskID: String
        let startedAt: Date
    }
}
