import SwiftUI
import AppKit

@main struct TeamEntry {
    @MainActor static func main() {
        do { try PublicEdition.prepare() } catch { fputs((error.localizedDescription + "\n"), stderr); exit(78) }
        let arguments = CommandLine.arguments
        if Array(arguments.dropFirst()) == ["--open-side"] {
            Task { @MainActor in
                do {
                    let app = try await CodexSide.local.open(activate: false)
                    print(app.processIdentifier)
                    exit(0)
                } catch { fputs((error.localizedDescription + "\n"), stderr); exit(1) }
            }
            RunLoop.main.run()
            return
        }
        if arguments.contains("--legacy-launcher") {
            NSApplication.shared.setActivationPolicy(.regular)
            CodexTeamApp.main()
            return
        }
        let target = SignalLaunchTarget(arguments: arguments)
        let app = NSApplication.shared
        app.setActivationPolicy([.console, .backgroundConsole].contains(target) ? .regular : .accessory)
        let lifecycle = SignalLaunch(initial: target, startConsole: {SignalWindows.shared.startMainServices()},
                                     stop: {SignalWindows.shared.stopTeam()}) { destination in
            switch destination {
            case .console: SignalWindows.shared.showConsole()
            case .backgroundConsole: SignalWindows.shared.showConsole(activate: false)
            case .monitor: TeamReviewWindow.shared.show()
            case .strip: SignalWindows.shared.showStrip()
            }
        }
        app.delegate = lifecycle
        withExtendedLifetime(lifecycle) { app.run() }
    }
}
