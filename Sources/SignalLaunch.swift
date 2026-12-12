import AppKit

enum SignalLaunchTarget: Equatable {
    case console, backgroundConsole, monitor, strip

    init(arguments: [String]) {
        if arguments.contains("--background-console") { self = .backgroundConsole }
        else if arguments.contains("--team-monitor-only") { self = .monitor }
        else if arguments.contains("--signal-strip") { self = .strip }
        else { self = .console }
    }
}

@MainActor final class SignalLaunch: NSObject, NSApplicationDelegate {
    private let initial: SignalLaunchTarget
    private let present: (SignalLaunchTarget) -> Void
    private let startConsole: () -> Void
    private let stop: () -> Void
    private var waitingForActivation = false

    init(initial: SignalLaunchTarget, startConsole: @escaping () -> Void = {},
         stop: @escaping () -> Void = {}, present: @escaping (SignalLaunchTarget) -> Void) {
        self.stop = stop
        self.startConsole = startConsole
        self.initial = initial
        self.present = present
    }

    func applicationWillTerminate(_ notification: Notification) { stop() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if initial == .backgroundConsole { startConsole() }
        if initial == .console {
            startConsole()
            if let app = notification.object as? NSApplication, !app.isActive || app.isHidden {
                waitingForActivation = true
                return
            }
        }
        present(initial)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard waitingForActivation else { return }
        waitingForActivation = false
        present(.console)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if waitingForActivation && !sender.isActive { return false }
        waitingForActivation = false
        startConsole()
        present(.console)
        return false
    }

    static func mainWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary]
        window.title = "Dora Hub Public"
        window.minSize = NSSize(width: 630, height: 430)
        return window
    }

    static func titleBarIsReachable(_ frame: NSRect, on displays: [NSRect]) -> Bool {
        let titleBar = NSRect(x: frame.minX, y: frame.maxY - 24, width: frame.width, height: 24)
        return displays.contains {
            let visible = $0.intersection(titleBar)
            return visible.width >= 90 && visible.height >= 12
        }
    }
}
