import AppKit

@MainActor final class TeamPanelGeometry: NSObject, NSWindowDelegate {
    struct Display {
        let id: String
        let visible: NSRect

        init(id: String, visible: NSRect) {
            self.id = id
            self.visible = visible
        }

        init(_ screen: NSScreen) {
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            if let number, let uuid = CGDisplayCreateUUIDFromDisplayID(number.uint32Value)?.takeRetainedValue() {
                id = CFUUIDCreateString(nil, uuid) as String
            } else {
                id = screen.localizedName
            }
            visible = screen.visibleFrame
        }
    }

    struct Placement: Codable, Equatable {
        let frame: NSRect
        let displayID: String?
        let visible: NSRect?
    }

    private struct Saved: Codable {
        var vertical: Placement?
        var bar: Placement?
    }

    private static let verticalMinimum = NSSize(width: 268, height: 394)
    private static let barMinimum = NSSize(width: 320, height: 36)
    private var saved: Saved
    private let file: URL
    private let write: (Data, URL) throws -> Void
    private var currentMode: Bool?
    private var applying = false
    var didClose: (() -> Void)?

    init(file: URL, legacy: String?, write: @escaping (Data, URL) throws -> Void) {
        self.file = file
        self.write = write
        if let data = try? Data(contentsOf: file), let stored = try? JSONDecoder().decode(Saved.self, from: data) {
            saved = stored
        } else {
            saved = Saved()
            // 旧版以同一个 AppKit 名称保存两种模式。只将有效尺寸归到其对应模式。
            let numbers = (legacy ?? "").split(whereSeparator: { $0.isWhitespace }).prefix(4).compactMap { Double($0) }
            if numbers.count == 4 && numbers.allSatisfy(\.isFinite) {
                let frame = NSRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3])
                let placement = Placement(frame: frame, displayID: nil, visible: nil)
                if frame.width >= Self.verticalMinimum.width && frame.height >= Self.verticalMinimum.height {
                    saved.vertical = placement
                } else if frame.width >= Self.barMinimum.width && (Self.barMinimum.height...100).contains(frame.height) {
                    saved.bar = placement
                }
            }
        }
    }

    static func restored(_ placement: Placement?, dock: Bool, screens: [Display], preferred: Display?) -> NSRect? {
        let display = screens.first { placement?.displayID == $0.id } ?? {
            if placement?.displayID == nil, let frame = placement?.frame {
                // 旧数据只有全局坐标，优先沿用覆盖面积最大的显示器。
                let overlaps = screens.map { display -> (Display, CGFloat) in
                    let overlap = frame.intersection(display.visible)
                    return (display, overlap.isNull ? 0 : overlap.width * overlap.height)
                }
                if let best = overlaps.max(by: { $0.1 < $1.1 }), best.1 > 0 { return best.0 }
            }
            return preferred ?? screens.first
        }()
        guard let display else { return nil }
        let available = display.visible
        let minimum = dock ? barMinimum : verticalMinimum
        let size = placement?.frame.size ?? (dock ? NSSize(width: 1000, height: 40) : NSSize(width: 400, height: 485))
        let width = min(available.width, max(minimum.width, size.width))
        let height = min(available.height, max(minimum.height, size.height))
        var left = available.midX - width / 2
        var top = dock ? available.minY + height : available.midY + height / 2
        if let placement {
            left = placement.frame.minX
            top = placement.frame.maxY
            if let previous = placement.visible {
                left += available.minX - previous.minX
                // 贴底的横条跟随 Dock 边界；其他窗口保留距上沿的距离。
                if dock && abs(placement.frame.minY - previous.minY) <= 1 {
                    top = available.minY + height
                } else {
                    top += available.maxY - previous.maxY
                }
            }
        }
        return NSRect(x: min(max(available.minX, left), available.maxX - width),
                      y: min(max(available.minY, top - height), available.maxY - height),
                      width: width, height: height)
    }

    func present(_ panel: NSPanel, dock: Bool) {
        let preferred = (currentMode == nil ? NSScreen.main : panel.screen ?? NSScreen.main).map(Display.init)
        if let oldMode = currentMode { remember(panel, dock: oldMode) }
        applying = true
        defer { applying = false }
        panel.delegate = self
        if dock { panel.styleMask.remove(.titled) }
        else { panel.styleMask.insert(.titled) }
        currentMode = dock
        panel.minSize = dock ? Self.barMinimum : Self.verticalMinimum
        if let target = Self.restored(dock ? saved.bar : saved.vertical, dock: dock,
                                      screens: NSScreen.screens.map(Display.init), preferred: preferred) {
            panel.setFrame(target, display: true)
        }
    }

    private func remember(_ panel: NSWindow, dock: Bool) {
        guard !applying, let screen = panel.screen else { return }
        let display = Display(screen)
        let position = Placement(frame: panel.frame, displayID: display.id, visible: display.visible)
        guard position != (dock ? saved.bar : saved.vertical) else { return }
        if dock { saved.bar = position } else { saved.vertical = position }
        // 配置暂不可写时仍在本次运行中保留位置。
        if let data = try? JSONEncoder().encode(saved) { try? write(data, file) }
    }

    private func remember(_ notification: Notification) {
        if let mode = currentMode, let window = notification.object as? NSWindow, !window.inLiveResize {
            remember(window, dock: mode)
        }
    }

    func windowDidMove(_ notification: Notification) { remember(notification) }
    func windowDidResize(_ notification: Notification) { remember(notification) }
    func windowDidEndLiveResize(_ notification: Notification) { remember(notification) }
    func windowWillClose(_ notification: Notification) {
        remember(notification)
        didClose?()
    }
}
