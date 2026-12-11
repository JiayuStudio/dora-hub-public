import SwiftUI

enum SignalSkin {
    case standard, orbitGlass, deepBlue, blackOrange, graphiteCoral
}

private struct SignalSkinKey: EnvironmentKey {
    static let defaultValue = SignalSkin.standard
}

extension EnvironmentValues {
    var signalSkin: SignalSkin {
        get { self[SignalSkinKey.self] }
        set { self[SignalSkinKey.self] = newValue }
    }
}

enum SignalMaterial {
    static let orbitBase = Color(.sRGB, red: 0.035, green: 0.09, blue: 0.22)
    static let orbitGlass = Color(.sRGB, red: 0.14, green: 0.26, blue: 0.51)
    static let orbitCyan = Color(.sRGB, red: 0.49, green: 0.88, blue: 1)
    static let orbitViolet = Color(.sRGB, red: 0.64, green: 0.57, blue: 1)
    static let orbitGold = Color(.sRGB, red: 1, green: 0.80, blue: 0.34)
    private static let deepBlue = NSColor(srgbRed: 0.17, green: 0.20, blue: 0.24, alpha: 1)
    static let baseColor = NSColor(name:nil) { appearance in
        appearance.bestMatch(from:[.aqua,.darkAqua]) == .darkAqua
            ? deepBlue
            : NSColor(srgbRed:0.88,green:0.90,blue:0.93,alpha:1)
    }
    static let surface = Color(nsColor:baseColor)
    static let orange = Color(nsColor: NSColor(srgbRed: 1, green: 138.0 / 255, blue: 61.0 / 255, alpha: 1))
    static let coral = Color(.sRGB, red: 1, green: 99.0 / 255, blue: 99.0 / 255)
    static let graphiteCanvas = neutral(0x10)
    static let graphiteSidebar = neutral(0x1B)
    static let graphiteForeground = neutral(0xFE)

    fileprivate static let graphiteInset = neutral(0x15)
    fileprivate static let graphiteFaceTop = neutral(0x21)
    fileprivate static let graphiteFaceBottom = neutral(0x1B)

    private static func neutral(_ component: UInt8) -> Color {
        Color(.sRGB, white: Double(component) / 255)
    }

    static func color(for skin: SignalSkin) -> Color {
        switch skin {
        case .standard: surface
        case .orbitGlass: orbitBase
        case .deepBlue: Color(nsColor: deepBlue)
        case .blackOrange: .black
        case .graphiteCoral: graphiteCanvas
        }
    }

    static func accent(for skin: SignalSkin) -> Color? {
        switch skin {
        case .standard, .deepBlue: nil
        case .orbitGlass: orbitCyan
        case .blackOrange: orange
        case .graphiteCoral: coral
        }
    }

    static func warning(for skin: SignalSkin) -> Color {
        skin == .orbitGlass ? orbitGold : (accent(for: skin) ?? .red)
    }
}

struct SignalSurface: View {
    @Environment(\.signalSkin) private var skin
    var body: some View {
        if skin == .orbitGlass {
            SignalMaterial.orbitBase
                .overlay {
                    RadialGradient(colors: [SignalMaterial.orbitCyan.opacity(0.22), .clear],
                                   center: .topLeading, startRadius: 0, endRadius: 470)
                }
                .overlay {
                    RadialGradient(colors: [SignalMaterial.orbitViolet.opacity(0.24), .clear],
                                   center: .bottomTrailing, startRadius: 0, endRadius: 510)
                }
        } else { SignalMaterial.color(for: skin) }
    }
}

struct SoftFace: ViewModifier {
    var inset = false
    var radius: CGFloat = 16
    var accent = false
    @Environment(\.signalSkin) private var skin
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let blackOrange = skin == .blackOrange
        let border = accent && blackOrange ? SignalMaterial.orange
            : Color.primary.opacity(contrast == .increased ? 0.60 : (blackOrange ? 0.28 : 0.13))
        return content.background {
            if skin == .graphiteCoral { graphiteFace(shape) }
            else if skin == .orbitGlass { orbitFace(shape) }
            else { standardFace(shape) }
        }.overlay {
            if skin != .graphiteCoral && skin != .orbitGlass {
                shape.strokeBorder(border, lineWidth: accent && blackOrange ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private func standardFace(_ shape: RoundedRectangle) -> some View {
        let blackOrange = skin == .blackOrange
        let light = Color.white.opacity(blackOrange ? 0.17 : (scheme == .dark ? 0.09 : 0.90))
        let shade = Color.black.opacity(blackOrange ? 0.85 : (scheme == .dark ? 0.45 : 0.15))
        let face = blackOrange ? Color(white: inset ? 0.033 : 0.067) : SignalMaterial.color(for: skin)
        if inset {
            shape.fill(face)
                .overlay { shape.stroke(shade,lineWidth:3).blur(radius:2).offset(x:2,y:2).clipShape(shape) }
                .overlay { shape.stroke(light,lineWidth:3).blur(radius:2).offset(x:-2,y:-2).clipShape(shape) }
        } else {
            shape.fill(face)
                .shadow(color:light,radius:4,x:-4,y:-4)
                .shadow(color:shade,radius:5,x:4,y:5)
        }
    }

    private func orbitFace(_ shape: RoundedRectangle) -> some View {
        let lit = SignalMaterial.orbitCyan
        let face = inset ? SignalMaterial.orbitBase : SignalMaterial.orbitGlass
        return shape.fill(LinearGradient(colors: [face.opacity(inset ? 0.92 : 0.70),
                                                  SignalMaterial.orbitBase.opacity(0.83)],
                                        startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                shape.strokeBorder(LinearGradient(colors: [lit.opacity(accent ? 0.8 : (contrast == .increased ? 0.65 : 0.33)),
                                                          SignalMaterial.orbitViolet.opacity(contrast == .increased ? 0.6 : 0.20)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing),
                                   lineWidth: accent ? 1.4 : 1)
            }
            .shadow(color: .black.opacity(inset ? 0 : 0.16), radius: 5, y: 3)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func graphiteFace(_ shape: RoundedRectangle) -> some View {
        let rim = Color.white.opacity(contrast == .increased ? 0.56 : 0.14)
        let lowRim = Color.white.opacity(contrast == .increased ? 0.38 : 0.05)
        let edge = LinearGradient(colors: [inset ? lowRim : rim, inset ? rim : lowRim],
                                  startPoint: .topLeading, endPoint: .bottomTrailing)
        let fill = LinearGradient(colors: inset ? [SignalMaterial.graphiteInset, SignalMaterial.graphiteInset]
                                  : [SignalMaterial.graphiteFaceTop, SignalMaterial.graphiteFaceBottom],
                                  startPoint: .topLeading, endPoint: .bottomTrailing)
        return shape.fill(fill)
            .shadow(color: .white.opacity(inset ? 0 : 0.035), radius: 2, x: -1, y: -1)
            .shadow(color: .black.opacity(inset ? 0 : 0.34), radius: 3, x: 1, y: 2)
            .overlay {
                if inset {
                    shape.stroke(.black.opacity(0.65), lineWidth: 3)
                        .blur(radius: 2).offset(x: 1, y: 2).clipShape(shape)
                }
            }
            .overlay { shape.strokeBorder(edge, lineWidth: 1) }
            .overlay {
                if accent { shape.strokeBorder(SignalMaterial.coral, lineWidth: 1.25) }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
struct SoftButton: ButtonStyle {
    var selected = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    @Environment(\.signalSkin) private var skin
    @ViewBuilder private func label(_ configuration: Configuration) -> some View {
        if selected, let tint = SignalMaterial.accent(for: skin) {
            configuration.label.foregroundStyle(tint)
        } else {
            configuration.label
        }
    }
    func makeBody(configuration: Configuration) -> some View {
        label(configuration).font(.system(size:13,weight:selected ? .bold : .medium))
            .padding(.horizontal,11).padding(.vertical,7)
            .modifier(SoftFace(inset:selected || configuration.isPressed,radius:10,accent:selected || focused))
            .contentShape(Rectangle()).opacity(enabled ? 1 : 0.48)
    }
}
