// Shared static instrument styling for the legacy launcher and route views.
import SwiftUI

enum TeamInstrumentTheme {
    // 浅纸用深色油墨，深纸用浅墨。SwiftUI 和粒子画布共享两版色样。
    struct Swatch {
        let light, dark: CGColor
        let color: Color

        init(_ day: UInt32, _ night: UInt32) {
            func rgb(_ value: UInt32) -> NSColor {
                NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                        green: CGFloat((value >> 8) & 255) / 255,
                        blue: CGFloat(value & 255) / 255, alpha: 1)
            }
            let a = rgb(day), b = rgb(night)
            light = a.cgColor; dark = b.cgColor
            color = Color(nsColor: NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? b : a
            })
        }
    }
    static let annotation = Swatch(0x3C535F, 0xBCD3DE).color
    static let quiet = Swatch(0x526975, 0x9BB4C1).color
    static let amber = Swatch(0x9A4E16, 0xFFBB78).color
    static let blue = Swatch(0x086C86, 0x6BE2F4).color
    static let stop = Swatch(0xA2373C, 0xFF9D96).color
    static let cache = Swatch(0x326E55, 0x7DDBAF).color
    static let delegate = Swatch(0x78568F, 0xC4A4E2).color
    static let face = Swatch(0xFAFCFD, 0x263946).color
    static let metal = Swatch(0xDDE8ED, 0x182630).color
    static let glass = Swatch(0xD5E7ED, 0x101F2A).color
    static let chassis = Swatch(0xECF2F5, 0x15212B).color
    static let pipeLining = Swatch(0xEFF8FA, 0x334F60).color
    static let shadow = Color(red: 0.079, green: 0.14, blue: 0.20)
    static let jetAmber = Swatch(0xB25B0A, 0xFFB43E)
    static let jetGold = Swatch(0xB56823, 0xFFC17D)
    static let jetGreen = Swatch(0x377650, 0x93DCAB)
    static let jetRed = Swatch(0xA83F35, 0xFF9B8D)
    static let jetBlue = Swatch(0x117D9A, 0x70DFEF)
    static let jetViolet = Swatch(0x733AB8, 0xDAB1FF)
    static let externalAPI = Swatch(0x60328B, 0xD6ADFF).color
}

struct TeamInstrumentPaper: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        LinearGradient(colors: scheme == .dark
            ? [Color(red: 0.12, green: 0.18, blue: 0.22), Color(red: 0.063, green: 0.10, blue: 0.14)]
            : [Color(red: 0.95, green: 0.974, blue: 0.98), Color(red: 0.84, green: 0.89, blue: 0.92)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                Canvas { context, size in
                    var points = Path()
                    for x in stride(from: 6.0, to: size.width, by: 8) {
                        for y in stride(from: 6.0, to: size.height, by: 8) {
                            points.addEllipse(in: CGRect(x: x, y: y, width: 1.05, height: 1.05))
                        }
                    }
                    context.fill(points, with: .color(TeamInstrumentTheme.quiet.opacity(scheme == .dark ? 0.26 : 0.30)))
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
    }
}

struct TeamSignalFace: Shape {
    var corner: CGFloat = 7

    func path(in rect: CGRect) -> Path {
        let cut = min(corner, rect.width / 8, rect.height / 5)
        return Path { p in
            p.move(to: CGPoint(x: rect.minX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX - cut, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + cut))
            p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX + cut, y: rect.maxY))
            p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - cut))
            p.closeSubpath()
        }
    }
}

struct TeamInstrumentPanel: ViewModifier {
    var tint = TeamInstrumentTheme.quiet
    var engaged = false
    func body(content: Content) -> some View {
        let face = TeamSignalFace()
        content.background {
            face.fill(LinearGradient(colors: [TeamInstrumentTheme.face, TeamInstrumentTheme.chassis],
                startPoint: .top, endPoint: .bottom))
                .shadow(color: TeamInstrumentTheme.shadow.opacity(engaged ? 0.24 : 0.13), radius: 1.6, x: 0.8, y: 1.9)
                .overlay {
                    if engaged {
                        face.fill(LinearGradient(colors: [tint.opacity(0.16), tint.opacity(0.02)],
                            startPoint: .leading, endPoint: .center))
                    }
                }
        }.overlay {
            face.stroke(tint.opacity(engaged ? 0.74 : 0.35), lineWidth: engaged ? 0.9 : 0.65)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}
