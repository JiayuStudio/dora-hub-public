import SwiftUI

enum TeamDriveState: Equatable {
    case working, connecting, interrupted, complete, waiting, failed, cancelled, queued, review

    init(_ lane: TeamRouteLane) {
        switch lane.event.phase {
        case "streaming" where lane.running: self = .working
        case "connecting": self = .connecting
        case "interrupted": self = .interrupted
        case "failed": self = .failed
        case "cancelled", "canceled": self = .cancelled
        case "queued": self = .queued
        case "review": self = .review
        case "completed": self = .complete
        default: self = .waiting
        }
    }
    var isFault: Bool { self == .interrupted || self == .failed || self == .cancelled }
    var title: String {
        switch self {
        case .working: return "执行中"
        case .connecting: return "连接中"
        case .interrupted: return "已中断"
        case .complete: return "已完成"
        case .failed: return "未接通"
        case .cancelled: return "已取消"
        case .queued: return "排队中"
        case .review: return "待验收"
        case .waiting: return "等待"
        }
    }
    var symbol: String {
        switch self {
        case .working: return "gearshape"
        case .connecting: return "ellipsis"
        case .interrupted,.failed,.cancelled: return "pause.fill"
        case .complete: return "checkmark"
        case .waiting,.queued,.review: return "clock"
        }
    }
}

enum TeamCircuitSignal {
    case dispatch, reply, cache

    init?(_ stage: TeamFlowStage) {
        switch stage {
        case .request, .toolReturn: self = .dispatch
        case .connected, .toolCall, .text, .input, .completed, .streaming: self = .reply
        case .cache: self = .cache
        case .failed: return nil
        }
    }
    var color: Color {
        switch self { case .dispatch: return TeamInstrumentTheme.amber; case .reply: return TeamInstrumentTheme.blue; case .cache: return TeamInstrumentTheme.cache }
    }
    var symbol: String {
        switch self { case .dispatch: return "arrow.up.right"; case .reply: return "arrow.down.left"; case .cache: return "diamond.fill" }
    }
    static func caption(_ stage: TeamFlowStage) -> String {
        switch stage {
        case .request: return "派发请求"
        case .connected: return "通道接通"
        case .toolCall: return "工具指令"
        case .toolReturn: return "提交结果"
        case .text, .streaming: return "文本回传"
        case .input: return "输入回执"
        case .cache: return "缓存回执"
        case .completed: return "完成回执"
        case .failed: return "已中断"
        }
    }
    static let life = 1.1
    static func latest(_ packets: [TeamDataPulse], now: Date) -> [String: TeamDataPulse] {
        var latest: [String: TeamDataPulse] = [:]
        for p in packets {
            let age = now.timeIntervalSince(p.startsAt)
            guard let id = p.routeID, age >= 0, age < life, TeamCircuitSignal(p.stage) != nil else { continue }
            if let old = latest[id], old.startsAt > p.startsAt { continue }
            latest[id] = p
        }
        return latest
    }
    static func allowed(_ pulse: TeamDataPulse, _ state: TeamDriveState) -> Bool {
        state == .working || (state == .connecting && pulse.stage == .request) ||
            (state == .complete && [.completed, .input, .cache].contains(pulse.stage))
    }
}

// 只在变速或制动时结算旧角度。重新运行从停齿处起转。
struct TeamRotorClock {
    var phase = 0.0, rate = 0.0
    var since = Date.distantPast
    func turns(_ now: Date) -> Double {
        (phase + max(0, now.timeIntervalSince(since)) * rate).truncatingRemainder(dividingBy: 1)
    }
    mutating func set(rate next: Double, at now: Date) {
        guard next != rate else { return }
        phase = turns(now); since = now; rate = next
    }
}

struct TeamDriveBank {
    private(set) var gears: [String:TeamRotorClock] = [:]
    private(set) var hub = TeamRotorClock()

    mutating func sync(_ working: [String:Bool], enabled: Bool, now: Date) {
        gears = gears.filter { working[$0.key] != nil }
        let count = working.values.filter { $0 }.count
        for (id, run) in working {
            gears[id, default: TeamRotorClock()].set(rate: enabled && run ? 0.32 : 0, at: now)
        }
        hub.set(rate: enabled && count > 0 ? 0.12 + 0.025 * Double(min(count - 1, 6)) : 0, at: now)
    }
}

struct TeamMechanismScene {
    struct Channel {
        let id: String, number: Int, state: TeamDriveState, tint: Color
        let gear: CGRect?, module: CGRect?
    }
    var channels: [Channel] = []
    var packets: [TeamDataPulse] = []
    var housing = TeamInstrumentGeometry(frame: .zero)
    var viewport = CGRect.zero
    var host = TeamHandSnapshot.idle
    var hostPort: CGRect?
    var working: [String:Bool] { Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0.state == .working) }) }
    var hasVisibleDrive: Bool {
        channels.contains { $0.state == .working && ($0.gear != nil || !housing.frame.isEmpty) }
    }

    init() {}
    init(groups: [TeamRouteGroup], numbers: [String:Int], gearBoxes: [String:CGRect], machines: [String:CGRect],
         viewport: CGRect, core: CGRect, packets: [TeamDataPulse], tint: (TeamRouteLane) -> Color, host:TeamHandSnapshot = .idle, port:CGRect? = nil) {
        self.host = host; self.hostPort = port
        housing = TeamInstrumentGeometry(frame: core); self.viewport = viewport
        let tower = housing.rack
        channels = groups.enumerated().map { i,g in
            let gear = gearBoxes[g.id].flatMap { viewport.intersects($0) ? $0 : nil }
            let module = machines[g.id].flatMap { !core.isEmpty && tower.contains(CGPoint(x: $0.midX, y: $0.midY)) ? $0 : nil }
            return Channel(id: g.id, number: numbers[g.id] ?? i+1, state: TeamDriveState(g.lane), tint: tint(g.lane), gear: gear, module: module)
        }.sorted { $0.number < $1.number }
        let known = Dictionary(uniqueKeysWithValues: channels.map { ($0.id,$0.state) })
        self.packets = packets.filter { p in
            guard let id = p.routeID, let state = known[id] else { return false }
            return TeamCircuitSignal(p.stage) != nil && TeamCircuitSignal.allowed(p, state)
        }
    }

    func draw(in context: GraphicsContext, time: Date, bank: TeamDriveBank, still: Bool) {
        if let hostPort { TeamHandInk.draw(host,in:hostPort,at:time,context:context,reduced:still) }
        let marks = TeamCircuitSignal.latest(packets, now: time)
        var gearInk = context
        if !viewport.isEmpty { gearInk.clip(to: Path(viewport)) }
        for ch in channels {
            if let box = ch.gear {
                Self.drawGear(in: gearInk, box: box, state: ch.state, tint: ch.tint, turns: bank.gears[ch.id]?.turns(time) ?? 0)
            }
            if let row = ch.module, let p = marks[ch.id], let type = TeamCircuitSignal(p.stage) {
                let u = still ? 0.57 : min(1, time.timeIntervalSince(p.startsAt)/TeamCircuitSignal.life)
                var towerInk = context; towerInk.clip(to: Path(housing.rack))
                Self.drawRail(in: towerInk, box: row, type: type, fraction: u)
            }
        }
        guard !housing.frame.isEmpty, housing.radius > 8 else { return }
        let center = housing.center, r = housing.radius
        var disk = context
        disk.translateBy(x: center.x, y: center.y)
        let count = channels.filter { $0.state == .working }.count
        let spin = bank.hub.turns(time) * 2 * .pi
        let track = max(6, r - 2.0)
        Self.circle(in: disk, radius: track, color: TeamInstrumentTheme.quiet.opacity(0.36), width: 1.35)
        do {
            // 带缺口的擒纵环只表示执行，不代表有字节通过。
            for (offset,length) in [(0.0,1.00),(1.47,0.32),(3.02,0.70),(4.85,0.20)] {
                let a = spin + offset
                Self.arc(in: disk, radius: track, start: a, end: a+length, color: TeamInstrumentTheme.annotation.opacity(count > 0 ? 0.88 : 0.42), width: r < 17 ? 1.4 : 2.0)
            }
            Self.dot(in: disk, p: Self.polar(track, spin+1.0), radius: r < 17 ? 1.3 : 1.65, color: count > 0 ? TeamInstrumentTheme.amber : TeamInstrumentTheme.quiet)
        }
        let indexRadius = r + 3.2
        for (i,ch) in channels.enumerated() {
            let a = -.pi / 2 + 2 * .pi * Double(i) / Double(channels.count)
            let pulse = marks[ch.id]
            if channels.count <= 16 || pulse != nil {
                let socket = Self.polar(indexRadius, a)
                Self.dot(in: disk, p: socket, radius: pulse == nil ? 0.85 : 1.85,
                         color: pulse.flatMap { TeamCircuitSignal($0.stage)?.color } ?? TeamInstrumentTheme.quiet.opacity(0.60))
            }
            guard let p = pulse, let kind = TeamCircuitSignal(p.stage) else { continue }
            let u = still ? 0.63 : min(1, time.timeIntervalSince(p.startsAt)/TeamCircuitSignal.life)
            let eventRadius = max(5.4, r - (kind == .reply ? 6.0 : 4.1))
            let sign = kind == .reply ? -1.0 : 1.0
            let tip = a - sign * (1 - min(1, u / 0.8)) * .pi * 1.18
            let fade = min(1, max(0, (1-u)/0.22))
            let ink = kind.color.opacity(fade)
            if kind == .cache {
                let socket = Self.polar(indexRadius, a), k = CGFloat(1.5 + (1-u)*2.4)
                let diamond = Path { v in v.move(to: CGPoint(x: socket.x, y: socket.y-k)); v.addLine(to: CGPoint(x: socket.x+k, y: socket.y)); v.addLine(to: CGPoint(x: socket.x, y: socket.y+k)); v.addLine(to: CGPoint(x: socket.x-k,y:socket.y)); v.closeSubpath() }
                disk.stroke(diamond, with:.color(ink), lineWidth:1)
            } else {
                Self.arc(in: disk, radius:eventRadius, start:tip-sign*0.75, end:tip, color:ink, width:r < 16 ? 1.3 : 1.85)
                let head = Self.polar(eventRadius,tip)
                let t = CGPoint(x: -sin(tip)*sign, y: cos(tip)*sign)
                var wedge = Path()
                wedge.move(to: CGPoint(x:head.x+2.1*t.x,y:head.y+2.1*t.y))
                wedge.addLine(to: CGPoint(x:head.x-1.8*t.x-1.6*t.y,y:head.y-1.8*t.y+1.6*t.x))
                wedge.addLine(to: CGPoint(x:head.x-1.8*t.x+1.6*t.y,y:head.y-1.8*t.y-1.6*t.x))
                wedge.closeSubpath(); disk.fill(wedge, with:.color(ink))
            }
        }
    }

    private static func polar(_ radius: CGFloat, _ a: Double) -> CGPoint { CGPoint(x: cos(a)*radius,y:sin(a)*radius) }
    private static func dot(in c: GraphicsContext, p: CGPoint, radius: CGFloat, color: Color) {
        c.fill(Path(ellipseIn: CGRect(x:p.x-radius,y:p.y-radius,width:2*radius,height:2*radius)),with:.color(color))
    }
    private static func circle(in c: GraphicsContext, radius: CGFloat, color: Color, width: CGFloat) {
        c.stroke(Path(ellipseIn: CGRect(x:-radius,y:-radius,width:radius*2,height:radius*2)),with:.color(color),lineWidth:width)
    }
    private static func arc(in c: GraphicsContext, radius: CGFloat, start: Double, end: Double, color: Color, width: CGFloat) {
        var p=Path(); p.addArc(center:.zero,radius:radius,startAngle:.radians(start),endAngle:.radians(end),clockwise:end<start)
        c.stroke(p,with:.color(color),style:StrokeStyle(lineWidth:width,lineCap:.round))
    }
    private static let teeth = Path { p in
        for tooth in 0..<8 {
            for (index,k) in [(0,0.72),(1,0.78),(2,1.00),(4,1.00),(5,0.78)] {
                let a = (Double(tooth)+Double(index)/6) * .pi/4
                let pt = polar(k,a)
                if tooth == 0 && index == 0 { p.move(to:pt) } else { p.addLine(to:pt) }
            }
        }
        p.closeSubpath()
    }
    static func drawGear(in context: GraphicsContext, box: CGRect, state: TeamDriveState, tint: Color, turns: Double) {
        let r = max(3,min(box.width,box.height)*0.45)
        var g=context; g.translateBy(x:box.midX,y:box.midY)
        let ink = state == .working ? tint : state.isFault ? TeamInstrumentTheme.stop : TeamInstrumentTheme.quiet
        circle(in:g,radius:r+0.65,color:TeamInstrumentTheme.quiet.opacity(0.25),width:0.55)
        g.rotate(by:.radians(2 * .pi * turns)); g.scaleBy(x:r,y:r)
        g.fill(teeth,with:.color(ink.opacity(state == .working ? 0.24 : 0.10)))
        g.stroke(teeth,with:.color(ink),style:StrokeStyle(lineWidth:0.92/r,lineJoin:.round))
        for i in 0..<3 {
            let a = Double(i)*2 * .pi/3
            var spoke=Path(); spoke.move(to:polar(0.19,a)); spoke.addLine(to:polar(0.58,a+0.12))
            g.stroke(spoke,with:.color(ink),style:StrokeStyle(lineWidth:0.70/r,lineCap:.round))
        }
        circle(in:g,radius:0.23,color:ink,width:0.75/r)
        dot(in:g,p:polar(0.66,0.12),radius:0.15,color:ink)
    }
    private static func drawRail(in ctx: GraphicsContext, box: CGRect, type: TeamCircuitSignal, fraction: Double) {
        let left=box.minX+3, right=box.maxX-3, y=box.maxY-1.8
        guard right-left>9 else { return }
        if type == .cache {
            let x = right-3, k = 1.2 + (1-fraction)*1.6
            var socket=Path(); socket.move(to:CGPoint(x:x-k,y:y)); socket.addLine(to:CGPoint(x:x,y:y-k))
            socket.addLine(to:CGPoint(x:x+k,y:y)); socket.addLine(to:CGPoint(x:x,y:y+k)); socket.closeSubpath()
            ctx.fill(socket,with:.color(type.color.opacity(max(0.24,1-fraction)))); return
        }
        let u=type == .reply ? 1-fraction : fraction
        let x=left+(right-left)*u, reach=max(4,min(13,(right-left)*0.35))
        let from=type == .reply ? min(right,x+reach) : max(left,x-reach)
        var p=Path(); p.move(to:CGPoint(x:from,y:y)); p.addLine(to:CGPoint(x:x,y:y))
        ctx.stroke(p,with:.color(type.color.opacity(0.83)),style:StrokeStyle(lineWidth:1.05,lineCap:.round))
        dot(in:ctx,p:CGPoint(x:x,y:y),radius:1.25,color:type.color)
    }
}

// The label is discrete; only the overlaid event rail uses the shared display clock.
struct TeamMechanismCassette: View {
    let number: Int, title: String, state: TeamDriveState, tint: Color
    var receipt: TeamDataPulse?
    var compact: Bool
    var body: some View {
        let liveReceipt = receipt.flatMap { TeamCircuitSignal.allowed($0, state) ? $0 : nil }
        let event = liveReceipt.flatMap { TeamCircuitSignal($0.stage) }
        let label = liveReceipt.map { TeamCircuitSignal.caption($0.stage) } ?? state.title
        let ink = event?.color ?? (state.isFault ? TeamInstrumentTheme.stop : state == .working ? tint : TeamInstrumentTheme.annotation)
        HStack(spacing: compact ? 3 : 4) {
            Text(String(format: "%02d", number)).monospacedDigit().fontWeight(.bold).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.semibold).lineLimit(1).truncationMode(.tail)
                HStack(spacing: 2) {
                    Image(systemName: event?.symbol ?? state.symbol).font(.system(size: compact ? 6 : 7, weight: .bold))
                    Text(label).lineLimit(1)
                }.foregroundStyle(ink)
            }
            Spacer(minLength: 0)
        }.font(.system(size: compact ? 7 : 8, design: .monospaced))
            .padding(.horizontal, compact ? 3.5 : 5).padding(.bottom, 1)
            .frame(height: compact ? 23 : 27)
            .background(TeamInstrumentTheme.face, in: TeamSignalFace())
            .overlay { TeamSignalFace().stroke(ink.opacity(state == .working ? 0.67 : 0.38), lineWidth: 0.75) }
            .overlay(alignment: .leading) { Circle().fill(tint).frame(width: 2.6, height: 2.6).offset(x: -1.2) }
            .overlay(alignment: .trailing) { Circle().fill(TeamInstrumentTheme.blue).frame(width: 2.6, height: 2.6).offset(x: 1.2) }
            .accessibilityElement(children: .ignore).accessibilityLabel("线路 \(number)，\(title)，\(state.title)，\(label)")
            .help("线路 \(number) · \(title) · \(state.title)" + (event == nil ? "" : " · " + label))
    }
}

// Refresh text only at the start or end of a received event, never at display Hz.
struct TeamReadoutSchedule: Equatable {
    var edges: [Date]
    var monitoring: Bool
    init(_ packets: [TeamDataPulse], monitoring: Bool) {
        self.monitoring = monitoring
        edges = monitoring ? Array(Set(packets.flatMap { [$0.startsAt,$0.startsAt.addingTimeInterval(TeamCircuitSignal.life)] })).sorted() : []
    }
    @MainActor func advance(_ write: (Date)->Void) async {
        let start=Date(); write(start)
        for edge in edges where edge > start {
            do { try await Task.sleep(for:.seconds(max(0,edge.timeIntervalSinceNow) + 0.003)) } catch { return }
            guard !Task.isCancelled else { return }
            write(Date())
        }
    }
}

struct TeamCoreKey: View {
    let channels: [String:Int], receipts: [String:TeamDataPulse]
    var body: some View {
        let mark=receipts.values.max { ($0.startsAt,$0.sequence,$0.id) < ($1.startsAt,$1.sequence,$1.id) }
        Group {
            if let p=mark, let id=p.routeID, let n=channels[id], let signal=TeamCircuitSignal(p.stage) {
                HStack(spacing:2) {
                    Image(systemName:signal.symbol)
                    Text(String(format:"#%02d",n) + " " + TeamCircuitSignal.caption(p.stage))
                }.foregroundStyle(signal.color)
            } else {
                HStack(spacing:2) { Image(systemName:"circle.dotted"); Text("等待事件") }.foregroundStyle(TeamInstrumentTheme.quiet)
            }
        }.font(.system(size:7,weight:.semibold,design:.monospaced)).lineLimit(1)
    }
}
