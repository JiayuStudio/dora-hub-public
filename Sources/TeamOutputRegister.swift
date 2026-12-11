import SwiftUI

struct TeamOutputRegister: View {
    let rate: Double
    let tokens: Int64?
    // Per request prefer the reported output count; streaming estimates fill the gap until then.
    static func total(for lanes: [TeamRouteLane]) -> Int64? {
        let counts = lanes.compactMap { lane in
            lane.event.tokens?.output ?? lane.event.estimatedOutputTokens.map { Int64($0) }
        }
        return counts.isEmpty ? nil : counts.reduce(0, +)
    }
    let compact, moving: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let speed = max(0, rate)
        let reading = speed > 0 && speed < 1 ? "<1" : String(format: "%.0f", speed)
        let digits = tokens.map { $0 < 1_000_000 ? String(format: "%06lld", $0) : shortTokens($0) } ?? "——————"
        let countLabel = tokens.map { $0.formatted() + " Token" } ?? "尚无读数"
        HStack(spacing: compact ? 3 : 5) {
            TeamTachDial(load: min(speed / 500, 1))
                .animation(moving && !reduceMotion ? .easeOut(duration: 0.32) : nil, value: speed)
                .frame(width: compact ? 24 : 30)
            Text("输出").foregroundStyle(TeamInstrumentTheme.annotation)
            HStack(spacing: 2) {
                Text(reading).fontWeight(.semibold)
                Text("tok/s").foregroundStyle(TeamInstrumentTheme.annotation)
            }
            Spacer(minLength: 2)
            HStack(spacing: 0) {
                ForEach(Array(digits.enumerated()), id: \.offset) { _, glyph in
                    Text(String(glyph))
                        .font(.system(size: compact ? 8 : 10, weight: .semibold, design: .monospaced))
                        .frame(minWidth: compact ? 6 : 8, maxHeight: .infinity)
                        .overlay(alignment: .trailing) { Rectangle().fill(.black.opacity(0.19)).frame(width: 0.55) }
                }
            }
            .foregroundStyle(Color(white: 0.94))
            .padding(.horizontal, 2).frame(height: compact ? 12 : 15)
            .background(LinearGradient(colors: [Color(white: 0.18), Color(white: 0.29), Color(white: 0.20)], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 1.5))
            .overlay { RoundedRectangle(cornerRadius: 1.5).strokeBorder(Color.primary.opacity(0.43), lineWidth: 0.65) }
            Text("tok").foregroundStyle(TeamInstrumentTheme.annotation)
        }
        .font(.system(size: compact ? 8 : 9, design: .monospaced)).monospacedDigit()
        .lineLimit(1).padding(.horizontal, compact ? 6 : 8).frame(height: compact ? 19 : 25)
        .background {
            Canvas { c, size in
                let dark = scheme == .dark
                let r = CGRect(x: 0.5, y: 0.6, width: size.width - 1, height: size.height - 1.8)
                let shell = Path(roundedRect: r, cornerRadius: 2.7)
                c.fill(shell.offsetBy(dx: 0, dy: 1.1), with: .color(.black.opacity(0.17)))
                c.fill(shell, with: .linearGradient(Gradient(colors: [dark ? Color(white: 0.27) : .white, TeamInstrumentTheme.pipeLining, dark ? Color(white: 0.20) : Color(white: 0.88)]), startPoint: .zero, endPoint: CGPoint(x: 0, y: r.maxY)))
                c.stroke(shell, with: .color(TeamInstrumentTheme.quiet.opacity(0.75)), lineWidth: 0.65)
                for x in [2.8, size.width - 2.8] {
                    for y in [3.1, r.maxY - 2.3] {
                        c.fill(Path(ellipseIn: CGRect(x: x-0.8, y: y-0.8, width: 1.6, height: 1.6)), with: .color(TeamInstrumentTheme.quiet))
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("机械输出表")
        .accessibilityValue("估算输出速度 " + reading + " Token 每秒，当前所列线路估算输出 " + countLabel)
        .help("指针量程 0–500 tok/s，超过量程以数字为准。字轮合计当前所列线路，优先用回执，没有回执时用估算值：" + countLabel + "。")
    }
}

private struct TeamTachDial: View, Animatable {
    var load: Double
    var animatableData: Double { get { load } set { load = newValue } }

    var body: some View {
        Canvas { c, s in
            let r = min(s.width * 0.48, s.height * 0.66), hub = CGPoint(x: s.width/2, y: s.height * 0.76)
            func point(_ fraction: Double, _ radius: CGFloat) -> CGPoint {
                let a = (201 + 138 * fraction) * .pi/180
                return CGPoint(x: hub.x + radius*cos(a), y: hub.y + radius*sin(a))
            }
            func stroke(_ a: CGPoint, _ b: CGPoint, _ color: Color, _ w: CGFloat) {
                var p = Path(); p.move(to: a); p.addLine(to: b)
                c.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: w, lineCap: .round))
            }
            var dial = Path(); dial.move(to: CGPoint(x: hub.x-r, y: hub.y+0.4))
            for i in 0...28 { dial.addLine(to: point(Double(i)/28, r)) }
            dial.addLine(to: CGPoint(x: hub.x+r,y: hub.y+0.4)); dial.closeSubpath()
            c.fill(dial, with: .color(Color(nsColor: .textBackgroundColor)))
            c.stroke(dial, with: .color(TeamInstrumentTheme.quiet.opacity(0.85)), lineWidth: 0.65)
            for i in 0...10 {
                let n = Double(i)/10, major = i.isMultiple(of: 5)
                stroke(point(n,r-1.0), point(n,r*(major ? 0.67 : 0.80)), i >= 9 ? TeamInstrumentTheme.amber : TeamInstrumentTheme.annotation, major ? 0.85 : 0.55)
            }
            let tip = point(load, r * 0.84)
            stroke(CGPoint(x:hub.x+0.6,y:hub.y+0.8), CGPoint(x:tip.x+0.6,y:tip.y+0.8), .black.opacity(0.23), 1)
            stroke(hub, tip, load > 0 ? TeamInstrumentTheme.blue : TeamInstrumentTheme.annotation, 1.2)
            let boss = Path(ellipseIn: CGRect(x: hub.x-1.4, y: hub.y-1.4, width: 2.8, height: 2.8))
            c.fill(boss,with:.color(TeamInstrumentTheme.pipeLining)); c.stroke(boss,with:.color(TeamInstrumentTheme.annotation),lineWidth:0.7)
        }.accessibilityHidden(true)
    }
}
