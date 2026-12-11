// [INPUT]: 真实对话卡端点、轮盘与接收弧面及事件时间。
// [OUTPUT]: 沿各自中心线飞行的粒子、蓄能和碰撞墨迹。
// [CADENCE]: 粒子按独立时钟飞行；传输完成后已发射的粒子继续抵达端口。
// [POS]: TeamActivityFlow 按请求编号调用此绘图层。
// [PROTOCOL]: Update this header on change, then check AGENTS.md
import SwiftUI

struct TeamJetAim: Equatable {
    let port: CGPoint
    let wheelCenter, wallCenter: CGPoint
    let wheelRadius, wallRadius, scale, slope: CGFloat

    let collector: Int?
    let launchY: CGFloat?

    init?(layout: TeamWheelGeometry, port: CGPoint, collector: Int? = nil, launchY: CGFloat? = nil) {
        self.collector = collector
        self.launchY = launchY
        self.port = port
        wheelCenter = layout.center; wheelRadius = layout.emitterRadius
        wallCenter = layout.receiverCenter; wallRadius = layout.receiverRadius
        scale = min(1.6, max(0.55, layout.wheelWidth / 565))
        slope = (port.y - wheelCenter.y) / wheelRadius * 0.36
        guard muzzle.x + 2 < rim.x, rim.x < port.x else { return nil }
    }

    // 从卡片入口沿同一直线反求两个弧面的交点。
    func crossing(center: CGPoint, radius: CGFloat, slope m: CGFloat) -> CGPoint {
        let x = port.x - center.x, y = port.y - center.y
        let a = 1 + m * m, b = x + y * m
        let dx = (-b + sqrt(max(0, b * b - a * (x * x + y * y - radius * radius)))) / a
        return CGPoint(x: port.x + dx, y: port.y + dx * m)
    }

    func arc(_ y: CGFloat, wall: Bool) -> CGPoint {
        let c = wall ? wallCenter : wheelCenter, r = wall ? wallRadius : wheelRadius
        return CGPoint(x: c.x + sqrt(max(0, r * r - pow(y - c.y, 2))), y: y)
    }

    var muzzle: CGPoint {
        if let launchY { return arc(launchY, wall: false) }
        return crossing(center: wheelCenter, radius: wheelRadius, slope: slope)
    }

    func channel(from contact: CGPoint) -> [CGPoint] {
        guard let collector else { return [contact, port] }
        let wallOutlet = arc(port.y, wall: true)
        let offset = min(4 + CGFloat(collector) * 4, max(2, port.x - wallOutlet.x - 1))
        let count = max(1, Int(ceil(abs(port.y - contact.y) / 14)))
        let trough = (0...count).map { step in
            let y = contact.y + (port.y - contact.y) * CGFloat(step) / CGFloat(count)
            return CGPoint(x: arc(y, wall: true).x + offset, y: y)
        }
        return [contact] + trough + [port]
    }
    var rim: CGPoint { arc(port.y, wall: true) }
}

// A relay is valid only between the same visible route card, rack cassette and instrument.
struct TeamRelayStamp: Equatable {
    let routeOut, rackIn, rackOut: CGPoint
    let core: CGRect
}

enum TeamJetTint: Int, CaseIterable {
    case dispatch, reply, cache, fault, external, machine
    init(_ packet: TeamDataPulse) {
        if packet.hostAction != nil { self = .machine }
        else if packet.stage == .failed { self = .fault }
        else if packet.stage == .cache { self = .cache }
        else if packet.towardModel && packet.api != nil { self = .external }
        else { self = packet.towardModel ? .dispatch : .reply }
    }
    func ink(dark: Bool) -> CGColor {
        let swatch: TeamInstrumentTheme.Swatch
        switch self {
        case .dispatch: swatch = TeamInstrumentTheme.jetGold
        case .reply: swatch = TeamInstrumentTheme.jetBlue
        case .cache: swatch = TeamInstrumentTheme.jetGreen
        case .fault: swatch = TeamInstrumentTheme.jetRed
        case .external: swatch = TeamInstrumentTheme.jetViolet
        case .machine: swatch = TeamInstrumentTheme.jetGold
        }
        return dark ? swatch.dark : swatch.light
    }
}

struct TeamJetInput: Equatable {
    let pulse: TeamDataPulse
    let aim: TeamJetAim?
    var relay: TeamRelayStamp? = nil
}

struct TeamJetRay {
    let start, end, impact: CGPoint
    let path: TeamFlightPath
    let delay, speed, trail, impactDistance: Double
    let collectorSpeed: Double

    func distance(at age: Double) -> Double {
        let travel = (age - delay) * speed
        if travel <= impactDistance { return travel }
        return impactDistance + (travel - impactDistance) * collectorSpeed / speed
    }
    let accent: Bool
    let sparks: [TeamJetSpark]

    var length: Double { path.length }
    var arrival: Double { hitTime + (length - impactDistance) / collectorSpeed }
    var hitTime: Double { delay + impactDistance / speed }

    func point(distance d: Double) -> CGPoint {
        path.point(d / length)
    }
    func beam(at age: Double) -> (tail: CGPoint, head: CGPoint)? {
        guard let span = span(at: age) else { return nil }
        return (path.point(span.lowerBound), path.point(span.upperBound))
    }

    func span(at age: Double) -> ClosedRange<Double>? {
        guard age >= delay, age < arrival + trail else { return nil }
        let head = min(1, distance(at: age) / length)
        return max(0, distance(at: age - trail) / length)...head
    }
}

struct TeamJetSpark {
    let vx, vy, life, lag, tail: Double
    func segment(at t: Double, from origin: CGPoint) -> (CGPoint, CGPoint)? {
        let age = t - lag
        guard age >= 0 && age < life else { return nil }
        func tip(_ s: Double) -> CGPoint {
            let d = (1 - exp(-3.5 * max(0, s))) / 3.5
            return CGPoint(x: origin.x + vx * d, y: origin.y + vy * d)
        }
        return (tip(age - tail), tip(age))
    }
}

struct TeamJetBurst {
    let aim: TeamJetAim
    let start: Date
    let pulse: TeamDataPulse
    let relay: TeamRelayStamp?
    let tint: TeamJetTint
    let relayLead: Double
    let outbound: Bool
    let rays: [TeamJetRay]
    let endsAt: Date

    init(_ packet: TeamDataPulse, aim: TeamJetAim, start: Date, relay: TeamRelayStamp? = nil) {
        self.pulse = packet; self.relay = relay; tint = TeamJetTint(packet)
        let collects = aim.collector != nil
        self.aim = aim; self.start = start; outbound = collects || packet.towardModel
        // 一次出生只取一次样本。各帧共用原来的方向和命中时间。
        var seed = UInt64(truncatingIfNeeded: packet.sequence) &+ 17
        func unit() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / 9007199254740992
        }
        var born: [TeamJetRay] = []
        let host = packet.hostAction != nil
        let perVolley = packet.stage == .failed ? 4 : 5 + packet.granules / 4
        let count = (host ? 1 : packet.volleys) * perVolley
        let spread = min(4 * aim.scale, (aim.rim.x - aim.muzzle.x) * 0.018)
        for i in 0..<count {
            let volley = i / perVolley, strand = i % perVolley
            let offset = strand == 0 ? 0 : (unit() * 2 - 1) * spread
            // Keep the original glowing grains and impact sparks on one tight lane.
            // The small deviations meet again at the socket so each grain docks there.
            let source = aim.muzzle, wall = aim.rim
            let from = outbound ? source : aim.port
            let to = outbound ? aim.port : source
            let hit = outbound ? wall : source
            let center = outbound ? aim.wallCenter : aim.wheelCenter
            let points = [source] + (1..<8).map { step in
                let t = Double(step) / 8
                return CGPoint(x: source.x + (wall.x - source.x) * t,
                               y: source.y + (wall.y - source.y) * t + sin(.pi * t) * offset)
            } + [wall]
            let flight = TeamFlightPath(points, radius: 0)
            let vertices = points + Array(aim.channel(from: wall).dropFirst())
            let path = TeamFlightPath(outbound ? vertices : Array(vertices.reversed()), radius: 0)
            let length = path.length
            let normalAngle = atan2(hit.y - center.y, hit.x - center.x)
            let impactDistance = outbound ? flight.length : length
            let beforeHit = path.point((impactDistance - 2) / length)
            let reflected = 2 * normalAngle - atan2(hit.y - beforeHit.y, hit.x - beforeHit.x) + .pi
            var sparks: [TeamJetSpark] = []
            if strand == 0 || (packet.stage != .failed && strand == perVolley - 1 && unit() < 0.45) {
                for n in 0..<(packet.stage == .failed ? 3 : 5 + Int(unit() * 4)) {
                    let grazing = n.isMultiple(of: 4)
                    let angle = grazing ? normalAngle + (unit() < 0.5 ? 1 : -1) * .pi / 2 + (unit() - 0.5) * 0.38
                                        : reflected + (unit() - 0.5) * 1.18
                    let velocity = (grazing ? 105 + unit() * 122 : 138 + unit() * 248) * aim.scale
                    sparks.append(TeamJetSpark(vx: cos(angle) * velocity, vy: sin(angle) * velocity,
                                             life: 0.30 + unit() * 0.36, lag: unit() * 0.026, tail: 0.042 + unit() * 0.048))
                }
            }
            let leadIn = packet.stage == .failed ? 0.025 : TeamDataPulse.jetLaunchDelay
            let speed = collects ? impactDistance / ((TeamDataPulse.collectorHitDelay - leadIn) + Double(strand) * 0.013) :
                (strand == 0 ? 1230 : 720 + unit() * 730) * max(aim.scale, length / 480)
            let pipeSpeed = collects ? max(1, (length - impactDistance) / (host ? TeamDataPulse.hostDockDelay - TeamDataPulse.collectorHitDelay + Double(strand) * 0.009 : 0.18 + Double(strand) * 0.009)) : speed
            born.append(TeamJetRay(start: from, end: to, impact: hit, path: path,
                delay: leadIn + Double(volley) * TeamDataPulse.beat + Double(strand) * 0.009, speed: speed,
                trail: strand == 0 ? 0.14 : 0.052 + unit() * 0.055, impactDistance: impactDistance,
                collectorSpeed: pipeSpeed, accent: strand == 0, sparks: sparks))
        }
        rays = born
        relayLead = outbound ? (born.first?.arrival ?? 0) : 0
        let arcEnd = max(born.map { max($0.arrival + $0.trail, $0.hitTime + ($0.sparks.isEmpty ? 0 : 0.70)) }.max() ?? 0,
                         (born.first?.arrival ?? 0) + 0.30)
        let relayEnd = relay == nil ? 0 : relayLead + packet.duration + Double(packet.volleys - 1) * TeamDataPulse.beat + 0.17
        endsAt = start.addingTimeInterval(max(arcEnd, relayEnd))
    }
}

struct TeamJetBank {
    private var bursts: [TeamJetBurst] = []
    private var seen: [String: Date] = [:]
    private var lastEmission: [String: Date] = [:]

    @discardableResult mutating func accept(_ inputs: [TeamJetInput], observedAt: Date?) -> Bool {
        var changed = false
        if let now = observedAt {
            let previousCount = bursts.count
            bursts.removeAll { $0.endsAt <= now }
            changed = previousCount != bursts.count
            seen = seen.filter { now.timeIntervalSince($0.value) < 4 }
            lastEmission = lastEmission.filter { now.timeIntervalSince($0.value) < 4 }
        }
        for input in inputs where seen[input.pulse.id] == nil {
            guard let aim = input.aim else { continue }
            if let now = observedAt, !(0...2.45).contains(now.timeIntervalSince(input.pulse.at)) { continue }
            let start = observedAt ?? input.pulse.at
            seen[input.pulse.id] = start
            bursts.append(TeamJetBurst(input.pulse, aim: aim, start: start, relay: input.relay))
            if let route = input.pulse.routeID { lastEmission[route] = start }
            changed = true
        }
        return changed
    }

    mutating func sustain(_ inputs: [TeamJetInput], at now: Date) {
        let ready = inputs.filter { input in
            guard let route = input.pulse.routeID else { return false }
            return now.timeIntervalSince(lastEmission[route] ?? .distantPast) >= 0.62
        }
        accept(ready, observedAt: now)
    }

    var shown: [TeamJetBurst] { bursts }
}

enum TeamJetInk {
    static func draw(_ bursts: [TeamJetBurst], at time: Date, in context: GraphicsContext, dark: Bool) {
        context.withCGContext { draw(bursts, at: time, into: $0, dark: dark) }
    }
    static func draw(_ bursts: [TeamJetBurst], at time: Date, into cg: CGContext, dark: Bool) {
        // 同色线段合并为一个笔画。投影跟随粒子，不给每颗粒子创建模糊层。
        let tailInk = CGMutablePath(), leadInk = CGMutablePath(), glint = CGMutablePath()
        let accents = TeamJetTint.allCases.map { _ in CGMutablePath() }
        let strands = TeamJetTint.allCases.map { _ in CGMutablePath() }
        let flares = TeamJetTint.allCases.map { _ in CGMutablePath() }
        func line(_ path: CGMutablePath, _ a: CGPoint, _ b: CGPoint) {
            path.move(to: a); path.addLine(to: b)
        }
        for burst in bursts where time >= burst.start && time <= burst.endsAt {
            let age = time.timeIntervalSince(burst.start)
            let tint = accents[burst.tint.rawValue], flare = flares[burst.tint.rawValue]
            if let ray = burst.rays.first {
                let color = burst.tint.ink(dark: dark)
                let charge = age / ray.delay
                if (0..<1).contains(charge) {
                    halo(ray.start, radius: 2 + 6 * charge, alpha: 0.28 + 0.55 * charge, color: color, in: cg)
                }
                let impact = (age - ray.hitTime) / 0.36
                if (0..<1).contains(impact) {
                    halo(ray.impact, radius: (4 + 24 * impact) * burst.aim.scale, alpha: 0.72 * pow(1 - impact, 2), color: color, in: cg)
                    if impact > 0.13 {
                        halo(ray.impact, radius: (2 + 14 * impact) * burst.aim.scale, alpha: 0.53 * (1 - impact), color: color, in: cg)
                    }
                }
                let phase = (age - ray.arrival) / 0.30
                if phase >= 0 && phase < 1 {
                    let radius = 2.2 + 5 * phase
                    let box = CGRect(x: ray.end.x - radius, y: ray.end.y - radius, width: 2 * radius, height: 2 * radius)
                    cg.setStrokeColor(burst.tint.ink(dark: dark).copy(alpha: (1 - phase) * 0.79) ?? burst.tint.ink(dark: dark))
                    cg.setLineWidth(1.2)
                    cg.strokeEllipse(in: box)
                }
            }
            for ray in burst.rays {
                if let span = ray.span(at: age) {
                    let tail = span.lowerBound, head = span.upperBound
                    let shoulder = tail + 0.52 * (head - tail)
                    ray.path.trace(from: tail, to: shoulder, into: strands[burst.tint.rawValue])
                    ray.path.trace(from: shoulder, to: head, into: ray.accent ? tint : strands[burst.tint.rawValue])
                    if ray.accent {
                        ray.path.trace(from: tail + 0.8 * (head - tail), to: head, into: leadInk)
                    }
                }
                let since = age - ray.hitTime
                guard since >= 0 && since < 0.70 && !ray.sparks.isEmpty else { continue }
                if since < 0.10 { glint.addEllipse(in: CGRect(x: ray.impact.x - 1, y: ray.impact.y - 0.8, width: 2, height: 1.6)) }
                for (index,spark) in ray.sparks.enumerated() {
                    if let (a,b) = spark.segment(at: since, from: ray.impact) {
                        line(since > spark.life * 0.70 ? tailInk : (index.isMultiple(of: 3) ? leadInk : flare), a, b)
                    }
                }
            }
        }
        func ink(_ path: CGPath, _ width: CGFloat, _ color: CGColor) {
            cg.setStrokeColor(color); cg.setLineWidth(width); cg.addPath(path); cg.strokePath()
        }
        cg.saveGState()
        cg.setLineCap(.round)
        cg.translateBy(x: 0.8, y: 1.2)
        for path in [leadInk] + accents + flares where !path.isEmpty { ink(path, 1.15, CGColor(gray: 0.1, alpha: dark ? 0.38 : 0.16)) }
        cg.restoreGState()
        cg.setLineCap(.round)
        ink(tailInk, 0.64, CGColor(gray: dark ? 0.88 : 0.18, alpha: dark ? 0.34 : 0.32))
        for tint in TeamJetTint.allCases {
            let index = tint.rawValue
            let core = accents[index], fan = strands[index], sparks = flares[index]
            guard !core.isEmpty || !fan.isEmpty || !sparks.isEmpty else { continue }
            let color = tint.ink(dark: dark)
            ink(core, 10, color.copy(alpha: dark ? 0.11 : 0.08) ?? color)
            ink(core, 5, color.copy(alpha: dark ? 0.24 : 0.18) ?? color)
            ink(fan, 2.6, color.copy(alpha: 0.23) ?? color)
            ink(fan, 1, color.copy(alpha: 0.74) ?? color)
            ink(core, 2.1, color)
            ink(sparks, 1.15, color)
        }
        ink(leadInk, 0.85, CGColor(gray: dark ? 0.99 : 0.12, alpha: 0.79))
        cg.setFillColor(CGColor(gray: dark ? 0.99 : 0.97, alpha: 0.96)); cg.addPath(glint); cg.fillPath()
    }

    private static func halo(_ point: CGPoint, radius: CGFloat, alpha: CGFloat, color: CGColor, in cg: CGContext) {
        cg.setStrokeColor(color.copy(alpha: alpha) ?? color)
        cg.setLineWidth(1.3)
        cg.strokeEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
    }
}
