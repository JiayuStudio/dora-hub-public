import SwiftUI

extension TeamWheelFlowScene {
    func relayPath(_ leg: TeamFlowLeg, _ machine: TeamMachineConnection) -> TeamFlightPath {
        switch leg {
        case .returnPipe: return machine.returning
        case .processing: return machine.processing
        case .output: return output
        case .receipt: return receipt
        case .cache: return cache
        }
    }
    func drawRelays(_ bursts: [TeamJetBurst], at now: Date, into cg: CGContext, dark: Bool) {
        let ink = TeamJetTint.allCases.map { _ in CGMutablePath() }
        let tails = CGMutablePath(), specular = CGMutablePath(), ports = CGMutablePath()
        let grains = CGMutablePath()
        var hasInk = false
        for burst in bursts where now >= burst.start && now <= burst.endsAt {
            guard let circuit = relayPaths(for: burst) else { continue }
            let pulse = burst.pulse
            let color = ink[burst.tint.rawValue]
            let elapsed = now.timeIntervalSince(burst.start) - burst.relayLead
            guard elapsed >= 0 else { continue }
            pulse.visitRelays(age: elapsed) { leg, volley, age in
                let rail = relayPath(leg, circuit)
                guard rail.length > 1 else { return }
                hasInk = true
                for strand in 0..<3 {
                    let progress = (age - Double(strand) * 0.021) / leg.duration
                    guard progress > 0, progress < 1.05 else { continue }
                    let tail = min(0.27,(strand == 0 ? 21.0 : 11.0) / rail.length)
                    let lead = min(0.055,3.8 / rail.length)
                    rail.trace(from:progress-tail,to:progress-lead,into:tails)
                    rail.trace(from:progress-max(lead,tail*0.67),to:progress,into:color)
                    if strand == 0, progress <= 1 {
                        rail.trace(from:progress-min(lead,1.7/rail.length),to:progress,into:specular)
                    }
                }
                // Brief contact kickbacks are tangent to each instrument socket. Failed receipts tap once.
                let beatTime = 0.14
                if age < beatTime {
                    Self.socketFlare(on: rail, entry: true, phase: age / beatTime, seed: pulse.sequence + volley,
                                     ink: color, ports: ports, grains: grains, muted: pulse.stage == .failed)
                }
                let impact = age - leg.duration
                if impact >= 0, impact < beatTime {
                    Self.socketFlare(on: rail, entry: false, phase: impact / beatTime, seed: pulse.sequence + volley,
                                     ink: color, ports: ports, grains: grains, muted: pulse.stage == .failed)
                }
            }
        }
        guard hasInk else { return }
        func stroke(_ path: CGPath, _ width: CGFloat, _ color: CGColor) {
            guard !path.isEmpty else { return }
            cg.setLineWidth(width)
            cg.setStrokeColor(color)
            cg.addPath(path)
            cg.strokePath()
        }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.saveGState()
        cg.translateBy(x: 0.7, y: 1)
        for path in ink { stroke(path, 2.15, CGColor(gray: 0.12, alpha: dark ? 0.48 : 0.22)) }
        cg.restoreGState()
        stroke(tails,0.72,CGColor(gray:dark ? 0.96:0.14,alpha:0.48))
        for kind in TeamJetTint.allCases { stroke(ink[kind.rawValue],1.48,kind.ink(dark:dark)) }
        stroke(ports,0.8,CGColor(gray:dark ? 0.84:0.22,alpha:0.65))
        stroke(specular,0.78,CGColor(gray:0.99,alpha:0.95))
        cg.setFillColor(CGColor(gray: dark ? 0.99 : 1.0, alpha: 0.93))
        cg.addPath(grains)
        cg.fillPath()
    }

    private static func socketFlare(on rail: TeamFlightPath, entry: Bool, phase: Double, seed: Int,
                                    ink: CGMutablePath, ports: CGMutablePath, grains: CGMutablePath, muted: Bool) {
        let position = rail.point(entry ? 0 : 1)
        let inset = min(0.15, 3.0 / rail.length)
        let guide = rail.point(entry ? inset : 1 - inset)
        let heading = atan2(guide.y - position.y, guide.x - position.x)
        let age = max(0, min(1, phase))
        let radius = 1.1 + 2.2 * age
        if age < 0.85 {
            ports.move(to: CGPoint(x: position.x + radius * cos(heading + 1.7),
                                   y: position.y + radius * sin(heading + 1.7)))
            ports.addArc(center: position, radius: radius, startAngle: heading + 1.7,
                         endAngle: heading + 4.45, clockwise: false, transform: .identity)
        }
        if age < 0.48 {
            grains.addEllipse(in: CGRect(x: position.x - 0.88, y: position.y - 0.88, width: 1.76, height: 1.76))
        }
        let count = muted ? 2 : 4
        for strand in 0..<count {
            let side = Double(strand) - Double(count - 1) / 2
            let angle = heading + side * 0.27 + Double((seed % 5) - 2) * 0.022
            let reach = (muted ? 4.1 : 7.4) + Double((strand + seed) % 3)
            let tip = 1 + reach * (1 - pow(1 - age, 2))
            let tail = max(0.5, tip - (1 - age) * 3.8 - 0.1)
            ink.move(to: CGPoint(x: position.x + cos(angle) * tail, y: position.y + sin(angle) * tail))
            ink.addLine(to: CGPoint(x: position.x + cos(angle) * tip, y: position.y + sin(angle) * tip))
        }
    }
}
