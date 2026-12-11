import SwiftUI

// Rounded geometry is sampled once when endpoints change. Animation uses the
// cumulative lengths instead of repeatedly trimming a CGPath for every grain.
struct TeamFlightPath {
    var path = Path()
    private var points: [CGPoint] = []
    private var lengths: [CGFloat] = []

    init(_ vertices: [CGPoint], radius: CGFloat = 5) {
        guard let first = vertices.first else { return }
        path.move(to: first)
        points.append(first)
        lengths.append(0)
        func append(_ point: CGPoint) {
            let previous = points.last!
            lengths.append(lengths.last! + hypot(point.x - previous.x, point.y - previous.y))
            points.append(point)
        }
        for index in vertices.indices.dropFirst() {
            let corner = vertices[index]
            guard radius > 0, index + 1 < vertices.count else {
                path.addLine(to: corner)
                append(corner)
                continue
            }
            let previous = vertices[index - 1], next = vertices[index + 1]
            let before = max(0.001, hypot(corner.x - previous.x, corner.y - previous.y))
            let after = max(0.001, hypot(next.x - corner.x, next.y - corner.y))
            let distance = min(radius, before / 2, after / 2)
            let entry = CGPoint(x: corner.x + (previous.x - corner.x) * distance / before,
                                y: corner.y + (previous.y - corner.y) * distance / before)
            let exit = CGPoint(x: corner.x + (next.x - corner.x) * distance / after,
                               y: corner.y + (next.y - corner.y) * distance / after)
            path.addLine(to: entry)
            append(entry)
            path.addQuadCurve(to: exit, control: corner)
            for step in 1...6 {
                let t = CGFloat(step) / 6, u = 1 - t
                append(CGPoint(x: u * u * entry.x + 2 * u * t * corner.x + t * t * exit.x,
                               y: u * u * entry.y + 2 * u * t * corner.y + t * t * exit.y))
            }
        }
    }

    var length: CGFloat { lengths.last ?? 0 }
    private func upper(_ distance: CGFloat) -> Int {
        var low = 1, high = lengths.count - 1
        while low < high {
            let middle = (low + high) / 2
            if lengths[middle] < distance { low = middle + 1 } else { high = middle }
        }
        return low
    }
    private func sample(_ d: CGFloat, upper i: Int) -> CGPoint {
        let a = points[i-1], b = points[i]
        let t = (d - lengths[i-1]) / max(0.0001, lengths[i] - lengths[i-1])
        return CGPoint(x:a.x + (b.x-a.x)*t, y:a.y + (b.y-a.y)*t)
    }
    func point(_ progress: Double) -> CGPoint {
        guard length > 0 else { return points.first ?? .zero }
        let d = min(1,max(0,progress)) * length
        return sample(d,upper:upper(d))
    }
    // Include intervening bends: a fast streak must never cut across a cassette or a pipe elbow.
    func trace(from f:Double, to t:Double, into ink:CGMutablePath) {
        let a=max(0,f)*length, b=min(1,t)*length
        guard length>0, a<b else {return}
        let i=upper(a), j=upper(b)
        ink.move(to:sample(a,upper:i))
        if i<j { for k in i..<j {ink.addLine(to:points[k])} }
        ink.addLine(to:sample(b,upper:j))
    }

}

struct TeamInstrumentGeometry {
    var frame: CGRect
    var compact: Bool { frame.height < 150 }
    var center:CGPoint { CGPoint(x:frame.minX+frame.width*0.355,y:frame.minY+frame.height*0.295) }
    var radius:CGFloat { min(frame.width*0.152,frame.height*(compact ? 0.155:0.172)) }
    var inlet:CGPoint { CGPoint(x:center.x+radius+4.5,y:center.y) }
    var tower:CGRect {
        let top=min(23,max(7,frame.height*0.115))
        return CGRect(x:frame.minX+frame.width*0.613,y:frame.minY+top,width:frame.width*0.373,height:max(12,frame.height-top-6))
    }
    var rack:CGRect {
        let head:CGFloat=tower.height>50 ? 11:4, foot:CGFloat=tower.height>50 ? 10:4
        return CGRect(x:tower.minX+3,y:tower.minY+head,width:max(3,tower.width-(tower.height>50 ? 14:6)),height:max(3,tower.height-head-foot))
    }
    var cone:CGRect {
        let w=min(frame.width*0.47,frame.height*0.53)
        return CGRect(x:center.x-w/2,y:frame.minY+frame.height*0.565,width:w,height:frame.height*0.37)
    }
    var flaskOutlet: CGPoint { CGPoint(x: cone.maxX - 1.7, y: cone.maxY - max(1.6, cone.height * 0.12)) }
    var output: CGPoint { CGPoint(x: tower.minX, y: flaskOutlet.y) }

}

struct TeamMachineConnection {
    var returning, processing, processingBody: TeamFlightPath
}

struct TeamFlowRoute {
    var id: String
    var number: Int
    var color: Color
    var conducting: Bool
    var visible: Bool
    var endpoint: CGPoint
    var jet: TeamJetAim?
    var machine: TeamMachineConnection?
    var relay: TeamRelayStamp?
}

struct TeamWheelFlowScene {
    var layout: TeamWheelGeometry
    var packets: [TeamDataPulse]
    var routes: [String: TeamFlowRoute] = [:]
    let receivingRoutes: [String]
    var core: TeamInstrumentGeometry
    var output: TeamFlightPath
    var receipt: TeamFlightPath
    var cache: TeamFlightPath
    let hostPort: CGPoint?
    let reservoirPorts: [CGPoint]

    func manifold(_ port: CGPoint, layer: Int, launchY: CGFloat? = nil) -> TeamJetAim? {
        TeamJetAim(layout: layout, port: port, collector: layer, launchY: launchY)
    }

    init(layout: TeamWheelGeometry, packets: [TeamDataPulse], groups: [TeamRouteGroup],
         channels: [String: Int], routeFrames: [String: CGRect], viewport: CGRect,
         coreFrame: CGRect, machineFrames: [String: CGRect], hostFrame: CGRect? = nil, tint: (TeamRouteLane) -> Color) {
        self.layout = layout
        self.packets = packets
        receivingRoutes = groups.filter { $0.lane.event.phase == "streaming" }.map(\.id)
        core = TeamInstrumentGeometry(frame: coreFrame)
        hostPort = hostFrame.map { CGPoint(x: $0.minX + 1, y: $0.midY) }
        let chamber = TeamReturnChamber(frame: core.cone)
        reservoirPorts = core.cone.height >= 16 ? [0.43, 0.62, 0.80].map { chamber.fileOutlet(at: $0) } : []
        output = TeamFlightPath([core.inlet, CGPoint(x: core.center.x + core.radius * 0.45, y: core.center.y + core.radius * 0.68),
                                CGPoint(x: core.cone.midX, y: core.cone.minY - 10),
                                CGPoint(x: core.cone.midX, y: core.flaskOutlet.y), core.flaskOutlet, core.output])
        let ring = core
        receipt = TeamFlightPath((0...18).map { i in
            let a = -Double(i) * .pi / 36
            return CGPoint(x: ring.center.x + (ring.radius + 4.5) * cos(a), y: ring.center.y + (ring.radius + 4.5) * sin(a))
        })
        var cachePoints = [core.inlet]
        for step in 0...40 {
            let angle = Double(step) * 2 * .pi / 40 - .pi / 2
            cachePoints.append(CGPoint(x: core.center.x + (core.radius - 5) * cos(angle),
                                       y: core.center.y + (core.radius - 5) * sin(angle)))
        }
        cache = TeamFlightPath(cachePoints)
        let firstVisible = groups.indices.first { index in
            routeFrames[groups[index].id].map { viewport.intersection($0).height > 0 } ?? false
        } ?? 0
        for (index, group) in groups.enumerated() {
            let number = channels[group.id] ?? index + 1
            let frame = routeFrames[group.id]
            let visible = frame.map { !$0.isEmpty && !viewport.isEmpty && $0.midY >= viewport.minY + 1 && $0.midY <= viewport.maxY - 1 } ?? false
            let fallbackY = index < firstVisible ? viewport.minY + 3 : viewport.maxY - 3
            let y = min(max(viewport.minY + 3, frame?.midY ?? fallbackY), max(viewport.minY + 3, viewport.maxY - 3))
            let left = CGPoint(x: frame?.minX ?? layout.size.width - layout.routeWidth, y: visible ? frame!.midY : y)
            let right = CGPoint(x: frame?.maxX ?? layout.size.width - 8, y: y)
            let aim = visible ? manifold(left, layer: number % 3) : nil
            var connection: TeamMachineConnection?
            if visible, !coreFrame.isEmpty, let card = machineFrames[group.id], !card.isEmpty,
               core.rack.contains(CGPoint(x: card.midX, y: card.midY)) {
                let back = CGPoint(x: card.maxX, y: card.midY), front = CGPoint(x: card.minX, y: card.midY)
                let bus = layout.size.width - 2 - CGFloat(number % 5) * 1.1
                let collector = core.tower.minX - 3.5 - CGFloat(number % 3) * 1.3
                let branch = [front, CGPoint(x: collector, y: front.y), CGPoint(x: collector, y: core.inlet.y), core.inlet]
                // Carry the handoff along the cassette's bottom channel, clear of its title and state.
                let cassette = [back,
                    CGPoint(x: back.x - 1, y: back.y),
                    CGPoint(x: back.x - 1, y: card.maxY - 2.4),
                    CGPoint(x: front.x + 1, y: card.maxY - 2.4),
                    CGPoint(x: front.x + 1, y: front.y)]
                connection = TeamMachineConnection(
                    returning: TeamFlightPath([right, CGPoint(x: bus, y: right.y), CGPoint(x: bus, y: back.y), back]),
                    processing: TeamFlightPath(cassette + branch, radius: 1.2), processingBody: TeamFlightPath(branch))
            }
            routes[group.id] = TeamFlowRoute(id: group.id, number: number, color: tint(group.lane), conducting: group.lane.running, visible: visible,
                endpoint: left, jet: aim, machine: connection, relay: connection.map {
                    TeamRelayStamp(routeOut: right, rackIn: $0.returning.point(1), rackOut: $0.processingBody.point(0), core: coreFrame)
                })
        }
    }

    func shot(_ pulse: TeamDataPulse) -> TeamJetInput {
        if pulse.api?.tool == true { return TeamJetInput(pulse: pulse, aim: nil) }
        let route = pulse.routeID.flatMap { routes[$0] }
        if pulse.hostAction == .operate, let hostPort {
            return TeamJetInput(pulse: pulse, aim: manifold(hostPort, layer: 2, launchY: max(12, hostPort.y + 57)))
        }
        if pulse.stage == .text, let route, !reservoirPorts.isEmpty {
            let i = route.number % reservoirPorts.count
            let port = reservoirPorts[i]
            if let aim = manifold(port, layer: i, launchY: min(port.y, layout.size.height * 0.77)) {
                return TeamJetInput(pulse: pulse, aim: aim)
            }
        }
        return TeamJetInput(pulse: pulse, aim: route?.jet, relay: route?.relay)
    }
    func ongoingShots(at time: Date) -> [TeamJetInput] {
        receivingRoutes.compactMap { id in
            guard let aim = routes[id]?.jet else { return nil }
            return TeamJetInput(pulse: TeamDataPulse(stage: .streaming, routeID: id, at: time), aim: aim)
        }
    }

    func drawPipes(_ context: GraphicsContext) {
        func pipe(_ path: TeamFlightPath, color: Color, width: CGFloat = 3.0) {
            var shadow = context
            shadow.translateBy(x: 0.65, y: 1)
            let stroke = StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
            shadow.stroke(path.path, with: .color(.black.opacity(0.15)), style: stroke)
            context.stroke(path.path, with: .color(.primary.opacity(0.35)), style: stroke)
            context.stroke(path.path, with: .color(TeamInstrumentTheme.pipeLining), style: StrokeStyle(lineWidth: width - 0.7, lineCap: .round, lineJoin: .round))
            context.stroke(path.path, with: .color(color.opacity(0.85)), lineWidth: 0.78)
        }
        for layer in 0..<3 {
            let margin = 5.0
            let ys = (0...32).map { margin + max(0, layout.size.height - 2 * margin) * CGFloat($0) / 32 }
            let profile = ys.map { y in
                CGPoint(x: layout.arcPoint(y: y, receiver: true).x + 4 + CGFloat(layer) * 4, y: y)
            }
            pipe(TeamFlightPath(profile, radius: 0), color: TeamInstrumentTheme.quiet.opacity(0.53), width: 2.2)
        }
        for (layer, port) in reservoirPorts.enumerated() {
            if let aim = manifold(port, layer: layer, launchY: layout.size.height * 0.77) {
                pipe(TeamFlightPath(aim.channel(from: aim.arc(port.y, wall: true)), radius: 0),
                     color: TeamInstrumentTheme.blue.opacity(0.59), width: 2.4)
            }
        }
        if let hostPort, let aim = manifold(hostPort, layer: 2, launchY: max(12, hostPort.y + 57)) {
            pipe(TeamFlightPath(aim.channel(from: aim.arc(hostPort.y, wall: true)), radius: 0),
                 color: TeamInstrumentTheme.amber.opacity(0.55), width: 2.4)
        }
        for route in routes.values where route.visible {
            let ink = route.conducting ? route.color : TeamInstrumentTheme.quiet.opacity(0.65)
            if let aim = route.jet {
                pipe(TeamFlightPath(aim.channel(from: aim.arc(route.endpoint.y, wall: true)), radius: 0), color: ink, width: route.conducting ? 3.7 : 2.8)
                var collar = context
                let gate = aim.arc(route.endpoint.y, wall: true)
                collar.translateBy(x: gate.x, y: gate.y)
                let ferrule = Path(roundedRect: CGRect(x: -2.8, y: -3, width: 6.4, height: 6), cornerRadius: 1.1)
                collar.fill(ferrule, with: .color(TeamInstrumentTheme.face))
                collar.stroke(ferrule, with: .color(ink), lineWidth: 0.82)
                collar.fill(Path(roundedRect: CGRect(x: -0.85, y: -1.4, width: 2.3, height: 2.8), cornerRadius: 0.5), with: .color(ink))
                context.fill(Path(ellipseIn: CGRect(x: route.endpoint.x - 1.4, y: route.endpoint.y - 1.4, width: 2.8, height: 2.8)), with: .color(ink))
            }
            guard let machine = route.machine else { continue }
            pipe(machine.returning, color: TeamInstrumentTheme.blue.opacity(0.78))
            pipe(machine.processingBody, color: TeamInstrumentTheme.blue.opacity(0.60), width: 2.2)
        }
    }

    func relayPaths(for burst: TeamJetBurst) -> TeamMachineConnection? {
        guard let stamp = burst.relay, let id = burst.pulse.routeID, let route = routes[id],
              route.relay == stamp, route.visible else { return nil }
        return route.machine
    }

    func drawFileReturn(_ context: GraphicsContext, at time: Date, still: Bool) {
        guard core.cone.height >= 16,
              let pulse = packets.last(where: { pulse in
                  let age = time.timeIntervalSince(pulse.startsAt)
                  return pulse.stage == .toolReturn && !pulse.writtenFiles.isEmpty &&
                      age >= (still ? 0 : 0.56) && time < pulse.finishesAt
              }) else { return }
        let age = max(0, time.timeIntervalSince(pulse.startsAt) - 0.56)
        let outlets = TeamReturnChamber.fileOutletLevels
        let batchDuration = 0.58
        let batch = min((pulse.writtenFiles.count - 1) / outlets.count, Int(age / batchDuration))
        let batchAge = age - Double(batch) * batchDuration
        let tint = TeamInstrumentTheme.blue
        let chamber = TeamReturnChamber(frame: core.cone)
        for (row, file) in pulse.writtenFiles.dropFirst(batch * outlets.count).prefix(outlets.count).enumerated() {
            let wall = chamber.fileOutlet(at: outlets[row])
            let origin = CGPoint(x: wall.x - 7, y: wall.y)
            let spacing = max(19, chamber.frame.height * 0.25)
            let y = chamber.frame.midY + CGFloat(row) * spacing
            let port = layout.arcPoint(y: y, receiver: true)
            guard port.x > 64, port.x + 10 < origin.x else { continue }

            let width = min(148, port.x - 10, layout.wheelWidth * 0.43)
            let face = CGRect(x: port.x - width, y: y - 8, width: width, height: 16)
            let badge = Path(roundedRect: face, cornerRadius: 3)
            let flight = TeamFlightPath([origin, port])
            let duration = 0.22 + min(0.12, Double(origin.x - port.x) / 1400)
            let arrived = still || batchAge >= duration
            context.fill(badge.offsetBy(dx: 0.7, dy: 1.1), with: .color(.black.opacity(0.19)))
            context.fill(badge, with: .color(TeamInstrumentTheme.face))
            context.stroke(badge, with: .color(tint.opacity(arrived ? 0.90 : 0.44)), lineWidth: 0.9)
            let name = context.resolve(Text(file).font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundStyle(arrived ? tint : TeamInstrumentTheme.quiet))
            var label = context
            let field = face.insetBy(dx: 6, dy: 0)
            label.clip(to: Path(field))
            label.draw(name, in: field)
            let socket = Path(roundedRect: CGRect(x: wall.x - 8, y: wall.y - 2.6, width: 10, height: 5.2), cornerRadius: 1)
            context.fill(socket.offsetBy(dx: 0.6, dy: 0.9), with: .color(.black.opacity(0.23)))
            context.fill(socket, with: .color(TeamInstrumentTheme.face))
            context.stroke(socket, with: .color(tint.opacity(0.85)), lineWidth: 0.8)
            context.fill(Path(ellipseIn: CGRect(x: port.x - 2, y: port.y - 2, width: 4, height: 4)), with: .color(tint))
            guard !still else { continue }
            for n in 0..<3 {
                let progress = (batchAge - Double(n) * 0.048) / duration
                guard progress > 0 && progress < 1 else { continue }
                let head = flight.point(progress)
                let tail = flight.point(max(0, progress - (n == 0 ? 0.30 : 0.17)))
                let streak = Path { path in path.move(to: tail); path.addLine(to: head) }
                let stroke = StrokeStyle(lineWidth: n == 0 ? 2.2 : 1.2, lineCap: .round)
                context.stroke(streak.offsetBy(dx: 0.8, dy: 1.25), with: .color(.black.opacity(0.24)), style: stroke)
                context.stroke(streak, with: .linearGradient(Gradient(colors: [tint.opacity(0.08), tint]),
                    startPoint: tail, endPoint: head), style: stroke)
            }
            let impact = batchAge - duration
            if impact >= 0 && impact < 0.21 {
                let radius = 2 + 8 * impact / 0.21
                let ring = Path(ellipseIn: CGRect(x: port.x - radius, y: port.y - radius, width: 2 * radius, height: 2 * radius))
                context.stroke(ring, with: .color(tint.opacity(0.95 * (1 - impact / 0.21))), lineWidth: 1.1)
            }
        }
    }

}

struct TeamWheelFlowLayer: View {
    var scene: TeamWheelFlowScene
    var moving: Bool
    var mechanism = TeamMechanismScene()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var bank = TeamJetBank()
    @State private var pausedAt: Date?
    @State private var drive = TeamDriveBank()
    @State private var retired = Date.distantPast
    @State private var ignition = Date.distantPast
    @State private var sustainAt = Date.distantPast

    var body: some View {
        let frozen = pausedAt ?? scene.packets.map(\.startsAt).max()?.addingTimeInterval(0.11) ?? Date()
        let shots = scene.packets.map(scene.shot)
        let anchored = bank.shown
        let jetEnd = anchored.map(\.endsAt).max() ?? .distantPast
        let handEnd = mechanism.host.action != nil && mechanism.hostPort != nil ? mechanism.host.end : Date.distantPast
        let fileEnd = scene.packets.filter { !$0.writtenFiles.isEmpty }.map(\.finishesAt).max() ?? .distantPast
        let deadline = max(handEnd, jetEnd, fileEnd, mechanism.packets.map { $0.startsAt.addingTimeInterval(TeamCircuitSignal.life) }.max() ?? .distantPast)
        let live = moving && !reduceMotion
        let sustained = mechanism.hasVisibleDrive
        ZStack {
            Canvas { context, _ in scene.drawPipes(context) }
            if live && (sustained || (deadline > retired && deadline > Date())) {
                TimelineView(.animation(minimumInterval: ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 / 30 : nil)) { clock in
                    Canvas { context, _ in
                        if clock.date <= jetEnd {
                            context.withCGContext { cg in
                                TeamJetInk.draw(anchored, at: clock.date, into: cg, dark: scheme == .dark)
                                scene.drawRelays(anchored, at: clock.date, into: cg, dark: scheme == .dark)
                            }
                        }
                        mechanism.draw(in: context, time: clock.date, bank: drive, still: false)
                        scene.drawFileReturn(context, at: clock.date, still: false)
                    }
                }
            } else {
                let sample = moving ? Date() : frozen
                Canvas { context, _ in
                    if !moving && !reduceMotion {
                        context.withCGContext { cg in
                            TeamJetInk.draw(anchored, at: sample, into: cg, dark: scheme == .dark)
                            scene.drawRelays(anchored, at: sample, into: cg, dark: scheme == .dark)
                        }
                    }
                    mechanism.draw(in: context, time: sample, bank: drive, still: !live)
                    scene.drawFileReturn(context, at: sample, still: true)
                }
            }
        }
        .onChange(of: mechanism.working, initial: true) { _, active in drive.sync(active, enabled: live, now: Date()) }
        .onChange(of: live) { _, enabled in drive.sync(mechanism.working, enabled: enabled, now: Date()) }
        .task(id: live && !sustained ? deadline : .distantPast) {
            guard live, !sustained, deadline > Date() else { return }
            do { try await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow) + 0.02)) } catch { return }
            retired = deadline
        }
        .onChange(of:shots,initial:true) { _, values in
            guard !reduceMotion else { return }
            var next=bank
            if next.accept(values,observedAt:moving ? Date():nil) { bank=next }
        }
        .task(id: scene.packets.map(\.id)) {
            guard live else { return }
            for date in Set(shots.map(\.pulse.startsAt)).sorted() where date>Date() {
                do {try await Task.sleep(for:.seconds(max(0,date.timeIntervalSinceNow)+0.002))} catch {return}
                ignition=Date()
            }
        }
        .onChange(of:ignition) { _, t in
            var next=bank
            if live && next.accept(shots,observedAt:t) {bank=next}
        }
        .task(id: live ? scene.receivingRoutes.sorted() : []) {
            guard live, !scene.receivingRoutes.isEmpty else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
                sustainAt = Date()
            }
        }
        .onChange(of: sustainAt) { _, time in
            guard live else { return }
            bank.sustain(scene.ongoingShots(at: time), at: time)
        }
        .onChange(of: moving) { _, active in pausedAt = active ? nil : Date() }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { bank = TeamJetBank() }
            else { bank.accept(shots, observedAt: Date()) }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
