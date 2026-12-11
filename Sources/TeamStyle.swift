import SwiftUI

enum TeamSkin: String, CaseIterable, Identifiable {
    case instrument = "westworld"
    case marker, soft, orbitGlass, deepBlue, blackOrange, graphiteCoral

    static let preferenceKey = "TeamUI.skin"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .instrument: "仪表蓝"
        case .marker: "马克笔"
        case .soft: "SIGNAL 新拟态"
        case .orbitGlass: "Dora 轨道玻璃"
        case .deepBlue: "深蓝新拟态"
        case .blackOrange: "黑橙新拟态"
        case .graphiteCoral: "石墨珊瑚"
        }
    }
    var signalSkin: SignalSkin {
        switch self {
        case .deepBlue: .deepBlue
        case .orbitGlass: .orbitGlass
        case .blackOrange: .blackOrange
        case .graphiteCoral: .graphiteCoral
        default: .standard
        }
    }
    var usesSoftMaterial: Bool { self == .soft || signalSkin != .standard }
    var headingDesign: Font.Design { self == .instrument || self == .graphiteCoral ? .default : .rounded }
    var green: Color {
        switch self {
        case .blackOrange: .white
        case .graphiteCoral: SignalMaterial.graphiteForeground
        case .soft, .deepBlue, .orbitGlass: Color(nsColor: .systemGreen)
        case .instrument: TeamInstrumentTheme.cache
        case .marker: TeamMarker.mint
        }
    }
    var blue: Color { SignalMaterial.accent(for: signalSkin) ?? (self == .instrument ? TeamInstrumentTheme.blue : TeamMarker.blue) }
    var violet: Color {
        switch self {
        case .orbitGlass: SignalMaterial.orbitViolet
        case .blackOrange: .white.opacity(0.72)
        case .graphiteCoral: SignalMaterial.graphiteForeground.opacity(0.72)
        case .instrument: TeamInstrumentTheme.externalAPI
        default: TeamMarker.violet
        }
    }
    var amber: Color { self == .orbitGlass ? SignalMaterial.orbitGold : SignalMaterial.accent(for: signalSkin) ?? (self == .instrument ? TeamInstrumentTheme.amber : TeamMarker.orange) }

    func accountColor(_ index: Int) -> Color {
        let accents: [Color] = switch self {
        case .orbitGlass: [SignalMaterial.orbitCyan, SignalMaterial.orbitViolet, SignalMaterial.orbitGold]
        case .blackOrange: [SignalMaterial.orange, .white, .white.opacity(0.64)]
        case .graphiteCoral: [SignalMaterial.coral, SignalMaterial.graphiteForeground, SignalMaterial.graphiteForeground.opacity(0.64)]
        case .instrument: Self.instrumentAccents
        default: TeamMarker.colors
        }
        return accents[index % accents.count]
    }

    private static let instrumentAccents = [
        TeamInstrumentTheme.cache, TeamInstrumentTheme.blue, TeamInstrumentTheme.externalAPI,
        TeamInstrumentTheme.stop, TeamInstrumentTheme.amber, TeamInstrumentTheme.annotation
    ]
}

private struct TeamSkinKey: EnvironmentKey {
    static let defaultValue: TeamSkin = .soft
}

extension EnvironmentValues {
    var teamSkin: TeamSkin {
        get { self[TeamSkinKey.self] }
        set { self[TeamSkinKey.self] = newValue }
    }
}

private struct TeamSkinScope: ViewModifier {
    @AppStorage(TeamSkin.preferenceKey) private var skin: TeamSkin = .orbitGlass
    @Environment(\.colorScheme) private var systemScheme

    func body(content: Content) -> some View {
        let selected = CommandLine.arguments.contains("--legacy-launcher") || skin.usesSoftMaterial ? skin : .soft
        let palette = selected.signalSkin
        content.environment(\.teamSkin, selected)
            .environment(\.signalSkin, palette)
            .environment(\.colorScheme, palette == .standard ? systemScheme : .dark)
            .foregroundColor(palette == .graphiteCoral ? SignalMaterial.graphiteForeground : nil)
            .tint(SignalMaterial.accent(for: palette))
    }
}

extension View {
    func teamSkinScope() -> some View { modifier(TeamSkinScope()) }
}

struct TeamSkinPicker: View {
    var signalOnly = false
    @AppStorage(TeamSkin.preferenceKey) private var skin: TeamSkin = .orbitGlass

    var body: some View {
        let selected = signalOnly && !skin.usesSoftMaterial ? .soft : skin
        ForEach(signalOnly ? [.orbitGlass, .soft, .deepBlue, .blackOrange, .graphiteCoral] : TeamSkin.allCases) { option in
            Button { skin = option } label: {
                if selected == option { Label(option.title, systemImage: "checkmark") }
                else { Text(option.title) }
            }
        }
    }
}

struct TeamTitleSurface: View {
    @Environment(\.teamSkin) private var skin

    var body: some View {
        if skin == .graphiteCoral { SignalMaterial.graphiteSidebar }
        else if skin.usesSoftMaterial { SignalSurface() }
        else if skin == .instrument {
            LinearGradient(colors: [TeamInstrumentTheme.face, TeamInstrumentTheme.metal],
                           startPoint: .top, endPoint: .bottom)
        } else {
            Color.clear
        }
    }
}

enum TeamMarker {
    static let ink = Color(red: 0.20, green: 0.13, blue: 0.11)
    static let mint = Color(red: 0.35, green: 0.84, blue: 0.74)
    static let blue = Color(red: 0.37, green: 0.68, blue: 0.96)
    static let violet = Color(red: 0.72, green: 0.54, blue: 0.93)
    static let pink = Color(red: 0.97, green: 0.49, blue: 0.69)
    static let orange = Color(red: 0.99, green: 0.65, blue: 0.35)
    static let yellow = Color(red: 1, green: 0.80, blue: 0.26)
    static let colors = [mint, blue, violet, pink, orange, yellow]
    static func color(_ index: Int) -> Color { colors[index % colors.count] }
}

// Slight variation in corner radii makes the outline feel drawn without affecting layout or hit targets.
struct MarkerOutline: Shape {
    func path(in frame: CGRect) -> Path {
        let rect = frame.insetBy(dx: 1.4, dy: 1.5)
        let w = rect.width, h = rect.height, x = rect.minX, y = rect.minY
        let r = min(16, min(w, h) * 0.23)
        guard r > 0 else { return Path() }
        var p = Path()
        p.move(to: CGPoint(x: x + r, y: y + 1))
        p.addQuadCurve(to: CGPoint(x: x + w - r, y: y), control: CGPoint(x: x + w * 0.55, y: y - 1))
        p.addQuadCurve(to: CGPoint(x: x + w, y: y + r * 1.08), control: CGPoint(x: x + w + 0.6, y: y + 1))
        p.addLine(to: CGPoint(x: x + w - 0.6, y: y + h - r))
        p.addQuadCurve(to: CGPoint(x: x + w - r * 0.9, y: y + h - 0.4), control: CGPoint(x: x + w, y: y + h))
        p.addQuadCurve(to: CGPoint(x: x + r * 0.87, y: y + h), control: CGPoint(x: x + w * 0.42, y: y + h + 0.8))
        p.addQuadCurve(to: CGPoint(x: x + 0.5, y: y + h - r), control: CGPoint(x: x, y: y + h - 0.4))
        p.addLine(to: CGPoint(x: x, y: y + r))
        p.addQuadCurve(to: CGPoint(x: x + r, y: y + 1), control: CGPoint(x: x + 1, y: y + 0.6))
        p.closeSubpath()
        return p
    }
}

struct TeamPaper: View {
    @Environment(\.teamSkin) private var skin
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            if skin.usesSoftMaterial { SignalSurface() }
            else if skin == .instrument { TeamInstrumentPaper() }
            else { markerPaper }
        }.ignoresSafeArea()
    }

    private var markerPaper: some View {
        let dark = scheme == .dark
        return (dark ? Color(red: 0.16, green: 0.13, blue: 0.13) : Color(red: 1, green: 0.97, blue: 0.92))
            .overlay(alignment: .topLeading) {
                Canvas { context, size in
                    var marks = Path()
                    for i in 0..<22 {
                        let x = CGFloat(i) * 13 - 40
                        marks.move(to: CGPoint(x: x, y: 0))
                        marks.addLine(to: CGPoint(x: x - 52, y: min(96, size.height)))
                    }
                    context.stroke(marks, with: .color(TeamMarker.orange.opacity(dark ? 0.08 : 0.09)), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
    }
}

struct TeamSwatches: View {
    @Environment(\.teamSkin) private var skin

    var body: some View {
        if skin == .marker {
            HStack(spacing: 3) {
                ForEach(Array(TeamMarker.colors.enumerated()), id: \.offset) { index, color in
                    Capsule().fill(color).frame(width: 13 + CGFloat(index % 3) * 2, height: 4)
                        .rotationEffect(.degrees(index.isMultiple(of: 2) ? -4 : 4))
                }
            }.accessibilityHidden(true)
        }
    }
}

private struct TeamStatusArc: Shape {
    var fraction: Double
    var sketch: Bool
    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let end = min(1, max(0, fraction))
        let count = max(1, Int(50 * end))
        var path = Path()
        for index in 0...count {
            let t = Double(index) / Double(count) * end
            let angle = (145 + 250 * t) * .pi / 180
            let irregularity = sketch ? 0.012 * sin(t * 13) + 0.007 * sin(t * 32) : 0
            let radius = rect.width * (0.405 + irregularity)
            let point = CGPoint(x: rect.midX + radius * cos(angle), y: rect.height * 0.46 + radius * sin(angle))
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}

struct TeamStatusRing<Content: View>: View {
    var fraction: Double?
    var color: Color
    var size: CGFloat
    @ViewBuilder var content: () -> Content
    @Environment(\.teamSkin) private var skin
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let fill = fraction.flatMap { $0.isFinite ? min(1, max(0, $0)) : nil }
        let stroke = max(2, size * 0.065)
        let dots = Int(ceil((fill ?? 0) * 4))
        let sketch = skin == .marker
        ZStack {
            Circle().fill(color.opacity(0.08)).padding(size * 0.11)
            if !sketch {
                Circle().strokeBorder(TeamInstrumentTheme.quiet.opacity(0.22), lineWidth: 0.7)
                    .padding(size * 0.025).offset(y: -size * 0.025)
            }
            TeamStatusArc(fraction: 1, sketch: sketch)
                .stroke(color.opacity(0.24), style: StrokeStyle(lineWidth: stroke, lineCap: .round))
            if let fill, fill > 0 {
                TeamStatusArc(fraction: fill, sketch: sketch)
                    .stroke(color.opacity(0.86), style: StrokeStyle(lineWidth: stroke, lineCap: .round, lineJoin: .round))
                if sketch {
                    TeamStatusArc(fraction: fill, sketch: true)
                        .stroke(color.opacity(0.28), style: StrokeStyle(lineWidth: stroke * 0.40, lineCap: .round))
                        .offset(x: 0.55, y: -0.4)
                }
            }
            content().offset(y: -size * 0.045)
            HStack(spacing: size * 0.043) {
                ForEach(0..<4) { index in
                    Circle().fill(index < dots ? color.opacity(0.93) : color.opacity(0.24))
                        .frame(width: max(1.8, size * 0.067), height: max(1.8, size * 0.067))
                        .offset(y: index == 0 || index == 3 ? -size * 0.024 : size * 0.01)
                }
            }.offset(y: size * 0.39).accessibilityHidden(true)
        }.frame(width: size, height: size)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.38), value: fill)
    }
}

struct TeamCard: ViewModifier {
    var color: Color
    var emphasized = false
    @Environment(\.teamSkin) private var skin
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        let dark = scheme == .dark
        return content.background {
            Group {
                if skin.usesSoftMaterial { Color.clear.modifier(SoftFace(accent: emphasized)) }
                else if skin == .instrument {
                    Color.clear.modifier(TeamInstrumentPanel(tint: color, engaged: emphasized))
                } else {
                    MarkerOutline().fill(color.opacity(emphasized ? (dark ? 0.22 : 0.29) : (dark ? 0.10 : 0.15)))
                        .overlay {
                            MarkerOutline().strokeBorderLike((dark ? Color.white : TeamMarker.ink)
                                .opacity(emphasized ? 0.65 : 0.31))
                        }
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private extension MarkerOutline {
    func strokeBorderLike(_ color: Color) -> some View {
        stroke(color, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
    }
}

struct TeamButton: ButtonStyle {
    var prominent = false
    @Environment(\.teamSkin) private var skin
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.colorScheme) private var scheme

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if skin.usesSoftMaterial {
            SoftButton(selected: prominent && skin.signalSkin != .standard).makeBody(configuration: configuration)
        } else {
        configuration.label
            .font(.system(.callout, design: skin.headingDesign).weight(prominent ? .semibold : .medium))
            .foregroundStyle(prominent ? (skin == .instrument ? .white : TeamMarker.ink) : Color.primary)
            .padding(.horizontal, prominent ? 14 : 10).padding(.vertical, 7)
            .background { face(pressed: configuration.isPressed) }
            .opacity(enabled ? 1 : 0.52)
            .contentShape(Rectangle())
        }
    }

    @ViewBuilder private func face(pressed: Bool) -> some View {
        if skin == .instrument {
            let face = TeamSignalFace(corner: 4)
            let colors = prominent
                ? [Color(nsColor: .systemBlue), Color(red: 0.02, green: 0.31, blue: 0.67)]
                : [TeamInstrumentTheme.face, TeamInstrumentTheme.metal]
            face.fill(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                .overlay { face.stroke(focused ? Color.accentColor : TeamInstrumentTheme.quiet.opacity(0.55),
                                       lineWidth: focused ? 1.7 : 0.7) }
                .overlay { if pressed { face.fill(.black.opacity(0.14)) } }
                .shadow(color: TeamInstrumentTheme.shadow.opacity(0.14), radius: 0.8, x: 0, y: 1)
                .allowsHitTesting(false).accessibilityHidden(true)
        } else {
            let dark = scheme == .dark
            MarkerOutline().fill(prominent ? TeamMarker.yellow : Color.white.opacity(dark ? 0.065 : 0.45))
                .overlay {
                    MarkerOutline().strokeBorderLike((prominent || !dark ? TeamMarker.ink : Color.white)
                        .opacity(prominent ? 0.88 : 0.43))
                }
                .opacity(pressed ? 0.76 : 1)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
