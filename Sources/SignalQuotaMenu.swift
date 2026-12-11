import AppKit
import SwiftUI

func quotaTiming(_ date: Date?, expiry: Bool, now: Date = Date()) -> String {
    guard let date else { return "+∞" }
    let when = date.formatted(date: .abbreviated, time: .shortened)
    if expiry { return "+∞ · 到期 " + when }
    return (date <= now ? "已到重置时间 " : "重置 ") + when
}

func quotaValue(_ value: String, fraction: Double?) -> String {
    guard !value.hasSuffix("%"), let fraction, fraction.isFinite else { return value }
    return value + " · " + (fraction * 100).formatted(.number.precision(.fractionLength(0))) + "%"
}

struct MenuQuotaLine: Identifiable {
    var id: String
    var group: String
    var title: String
    var compact: String
    var value: String = "—"
    var fraction: Double?
    var sampled: Date?
    var resets: Date?
    var expires = false
    var issue: String?
    var maxAge: TimeInterval = 180
    var showsReset = true
    var resetCards: Int?

    func statusLabel(at now: Date) -> String {
        guard !compact.isEmpty else { return value }
        let units = [" Credits", " Tok"]
        let amount = units.first(where: { value.hasSuffix($0) }).map {
            String(value.dropLast($0.count))
        } ?? value
        return "\(compact) \(amount)\(stale(now) ? "*" : "")"
    }

    func stale(_ now: Date) -> Bool {
        sampled.map { now.timeIntervalSince($0) > maxAge } == true ||
        (!expires && (sampled ?? .distantFuture) < (resets ?? .distantPast) && (resets ?? .distantFuture) <= now)
    }

    @MainActor static func read(_ monitor: RouteMonitor, includeDisabled: Bool = false, abbreviated: Bool = true) -> [Self] {
        var rows: [Self] = []
        let primary = monitor.loginAccountID ?? monitor.accounts.first?.id
        if primary == nil { rows.append(contentsOf: official(nil, id: "main", name: "Codex 主账号", short: "Cdx·1", issue: "尚未配置账号")) }
        let accounts = monitor.accounts.filter { $0.id == primary } + monitor.accounts.filter { $0.id != primary }
        for (index, account) in accounts.enumerated() {
            let main = account.id == primary
            rows += official(monitor.quotas[account.id], id: main ? "main" : "account/" + account.id,
                             name: main ? "Codex 主账号" : monitor.accountLabel(account, index: index),
                             short: "Cdx·\(index + 1)", issue: monitor.quotaErrors[account.id])
        }
        for channel in monitor.apiQuotaChannels where channel.enabled || includeDisabled {
            let shortName = Self.shortName(channel)
            if !channel.enabled {
                rows.append(Self(id: "api/" + channel.id, group: channel.name, title: "额度", compact: shortName, issue: "已停用"))
                continue
            }
            if channel.isJuAPIWallet {
                let balance = monitor.juapiBalance
                let value = balance.map { TeamAPIQuotaLine.Unit.credits.text($0.available, abbreviated: abbreviated) } ?? "—"
                rows.append(Self(id: "api/" + channel.id, group: channel.name, title: "余额",
                                 compact: shortName, value: value, sampled: balance?.updatedAt, issue: monitor.juapiError))
                continue
            }
            let quota = monitor.apiQuotaSnapshots[channel.id]
            let issue = monitor.apiQuotaErrors[channel.id]
            guard let quota, !quota.lines.isEmpty else {
                rows.append(Self(id: "api/" + channel.id, group: channel.name, title: "额度",
                                 compact: shortName, issue: issue ?? (channel.scope == nil ? "待配置" : channel.reader == nil ? "渠道未提供额度" : nil)))
                continue
            }
            var occurrences: [String: Int] = [:]
            for line in quota.lines {
                let key = line.title + "/" + line.unit.rawValue
                let occurrence = occurrences[key, default: 0]
                occurrences[key] = occurrence + 1
                let id = occurrence > 0 ? key + "/\(occurrence)" : key
                // Keep the previous weekly selection when the API channel changes from two windows to one.
                let suffix = quota.lines.count == 1 && channel.reader != .minimax ? "" : "/" + id
                let compact: String
                if channel.reader == .minimax {
                    compact = shortName + "/w"
                } else if quota.lines.count == 1 {
                    compact = shortName
                } else {
                    let period: String
                    switch line.title {
                    case "5 小时": period = "5h"
                    case "周", "每周": period = "w"
                    case "可用余额", "余额": period = shortName
                    default: period = String(line.title.prefix(4))
                    }
                    compact = period == shortName ? shortName : shortName + "/" + period
                }
                rows.append(Self(id: "api/" + channel.id + suffix, group: channel.name,
                                 title: line.title, compact: compact,
                                 value: line.unit.text(line.amount, abbreviated: abbreviated), fraction: line.fraction,
                                 sampled: quota.at, resets: line.until, expires: line.expiry, issue: issue))
            }
        }
        return rows
    }

    static func shortName(_ channel: TeamAPIQuotaChannel) -> String {
        let name = channel.name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch channel.reader {
        case .step: return "StepPlan"
        case .minimax: return "MiniMax"
        case .glm: return "GLMCode"
        case .bigModel: return "GLMVideo"
        case .deepseek: return "DeepSeek"
        case .nowCoding: return "NowCode"
        case .cehwa: return "CEHWA"
        case nil: break
        }
        if channel.isJuAPIWallet { return "JuAPI" }
        let known = ["JuAPI": "JuAPI", "DeepSeek": "DeepSeek", "NowCoding": "NowCode",
                     "CEHWA·词花": "CEHWA", "阶跃星辰 Step Plan": "StepPlan", "MiniMax M Plan": "MiniMax",
                     "智谱 Coding Plan": "GLMCode", "智谱标准 API·视频": "GLMVideo", "ZCode": "ZCode"]
        if let label = known[name] { return label }
        let collapsed = name.filter { !$0.isWhitespace }
        return String(collapsed.prefix(8))
    }

    private static func official(_ quota: OfficialQuotaSnapshot?, id: String, name: String, short: String, issue: String?) -> [Self] {
        let windows = quota?.limits.windows ?? []
        var pairs: [(String, String, String, QuotaWindow?)] = [
            ("5h", "5 小时", "5h", windows.first { $0.windowDurationMins == 300 }),
            ("week", "每周", "w", windows.first { $0.windowDurationMins == 10080 })
        ]
        for (index, window) in windows.filter({ ![300, 10080].contains($0.windowDurationMins ?? 0) }).enumerated() {
            let name = window.windowDurationMins.map { "\($0) 分钟" } ?? "窗口 \(index + 1)"
            let suffix = window.windowDurationMins.map { "\($0)m" } ?? "p\(index + 1)"
            pairs.append(("other/\(index)", name, suffix, window))
        }
        if !windows.isEmpty, !id.hasPrefix("main") { pairs.removeAll { $0.3 == nil } }
        return pairs.map { key, title, suffix, window in
            Self(id: id + "/" + key, group: name, title: title, compact: short + "/" + suffix,
                 value: window.map { "\(Int($0.remaining.rounded(.down)))%" } ?? "—",
                 fraction: window.map { $0.remaining / 100 }, sampled: window == nil ? nil : quota?.at,
                 resets: window?.resetsAt.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil },
                 issue: issue ?? (quota != nil && window == nil ? "账号未报告此窗口" : nil), maxAge: 90,
                 resetCards: quota?.limits.resetCredits.map { max(0, $0.availableCount) })
        }
    }
}

enum MenuQuotaArtwork {
    static let barHeight: CGFloat = 4

    static func fill(_ remaining: Double, highlight: Bool = false) -> NSColor {
        let hue = 0.34 * min(1, max(0, (remaining - 0.10) / 0.70))
        return NSColor(calibratedHue: hue, saturation: highlight ? 0.66 : 0.86,
                       brightness: highlight ? 0.97 : 0.78, alpha: 1)
    }

    static func image(_ lines: [(String, MenuQuotaLine)], dark: Bool) -> NSImage {
        let ink: NSColor = dark ? .white : NSColor(srgbRed: 0.06, green: 0.08, blue: 0.10, alpha: 1)
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                                                        .foregroundColor: ink]
        let labels = lines.map { (String($0.0.prefix(25)) as NSString, $0.1) }
        let widths = labels.map { ceil($0.0.size(withAttributes: attributes).width) }
        let width = widths.reduce(10, +) + CGFloat(max(0, labels.count - 1) * 10)
        let image = NSImage(size: NSSize(width: width, height: 22), flipped: true) { _ in
            var x: CGFloat = 5
            for (index, pair) in labels.enumerated() {
                let column = widths[index]
                pair.0.draw(at: NSPoint(x: x, y: pair.1.fraction == nil ? 4 : 2), withAttributes: attributes)
                if let fraction = pair.1.fraction, fraction.isFinite {
                    let length = column * min(1, max(0, fraction))
                    let track = NSRect(x: x, y: 16, width: column, height: barHeight)
                    let radius = barHeight / 2
                    let low = fraction <= 0.10
                    (low ? fill(fraction).withAlphaComponent(dark ? 0.42 : 0.28)
                         : ink.withAlphaComponent(dark ? 0.22 : 0.19)).setFill()
                    NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
                    if length > 0 {
                        let path = NSBezierPath(roundedRect: NSRect(x: x, y: track.minY, width: length, height: barHeight),
                                                xRadius: min(radius, length / 2), yRadius: radius)
                        if let gradient = NSGradient(starting: fill(fraction, highlight: true), ending: fill(fraction)) {
                            gradient.draw(in: path, angle: 90)
                        } else {
                            fill(fraction).setFill()
                            path.fill()
                        }
                    }
                }
                x += column + 10
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}

enum MenuTokenMetric: String, CaseIterable {
    case minute = "usage/minute"
    case output = "usage/output"

    var title: String {
        switch self {
        case .minute: "平均每分钟 Token"
        case .output: "每秒输出 Token"
        }
    }

    static func minuteLabel(_ count: Int64?) -> String {
        (count.map(shortTokens) ?? "—") + " tokm"
    }

    static func outputLabel(_ rate: Double?) -> String {
        (rate.map { $0.formatted(.number.grouping(.never).precision(.fractionLength(0))) } ?? "—") + " toks"
    }

    @MainActor func reading(_ monitor: RouteMonitor, at now: Date) -> MenuQuotaLine {
        let value: String
        let note: String
        switch self {
        case .minute:
            let minute = monitor.menuMinuteUsage(at: now)
            value = Self.minuteLabel(minute.total)
            note = minute.partial ? "最近 60 秒，部分请求缺少用量回执" : "最近 60 秒已回传的总 Token"
        case .output:
            value = Self.outputLabel(monitor.menuOutputRate(at: now))
            note = "Codex 桥接流的实时输出估算"
        }
        return MenuQuotaLine(id: rawValue, group: "Token 速率", title: title, compact: "", value: value,
                             issue: note, showsReset: false)
    }
}

@MainActor final class SignalQuotaMenu: NSObject, ObservableObject, NSPopoverDelegate {
    private let monitor: RouteMonitor
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let popover = NSPopover()
    private var timer: Timer?
    private var presentation = ""
    private var lastOpenedRefresh = Date.distantPast
    @Published private(set) var count: Int
    @Published private(set) var selected: [String]
    @Published private(set) var now = Date()
    private static let countKey = "SignalQuotaMenuCount"
    private static let selectionKey = "SignalQuotaMenuSelection"

    init(_ monitor: RouteMonitor) {
        self.monitor = monitor
        let defaults = UserDefaults.standard
        count = defaults.object(forKey: Self.countKey) == nil ? 2 : min(6, max(0, defaults.integer(forKey: Self.countKey)))
        selected = defaults.stringArray(forKey: Self.selectionKey) ?? ["main/5h", "main/week"]
        super.init()
        item.autosaveName = "TokenBridgeQuota"
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.setAccessibilityLabel("Token·Bridge 额度")
        popover.behavior = .transient
        popover.delegate = self
        updatePolling()
        draw()
        timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in Task { @MainActor in self?.draw() } }
        if let timer { RunLoop.main.add(timer, forMode: .common) }
    }

    func stop() {
        timer?.invalidate()
        popover.close()
        monitor.menuMinuteActive = false
        NSStatusBar.system.removeStatusItem(item)
    }

    fileprivate func pick(_ id: String) {
        if selected.contains(id) { selected.removeAll { $0 == id } } else { selected.append(id) }
        UserDefaults.standard.set(selected, forKey: Self.selectionKey)
        updatePolling()
        draw()
    }

    fileprivate func setCount(_ count: Int) {
        self.count = count
        UserDefaults.standard.set(count, forKey: Self.countKey)
        updatePolling()
        draw()
    }

    @objc func togglePopover() {
        if popover.isShown { popover.performClose(nil); return }
        guard let button = item.button else { return }
        let screen = button.window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        let size = NSSize(width: min(380, (screen?.width ?? 404) - 24),
                          height: min(405, (screen?.height ?? 465) - 60))
        let host = NSHostingController(rootView: SignalQuotaMenuView(menu: self, monitor: monitor))
        host.sizingOptions = []
        popover.contentViewController = host
        popover.contentSize = size
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        updatePolling()
        if Date().timeIntervalSince(lastOpenedRefresh) >= 15 { refresh() }
    }

    fileprivate func refresh() {
        lastOpenedRefresh = Date()
        monitor.refreshMenuQuotas()
    }

    func popoverDidClose(_ notification: Notification) {
        popover.contentViewController = nil
        updatePolling()
    }

    private func updatePolling() {
        monitor.quotaMenuActive = count > 0 || popover.isShown
        monitor.menuMinuteActive = popover.isShown || selected.contains(MenuTokenMetric.minute.rawValue)
    }

    static func visibleRows(selected: [String], count: Int, quotas: [MenuQuotaLine], metrics: [MenuQuotaLine]) -> [MenuQuotaLine] {
        let byID = Dictionary(uniqueKeysWithValues: quotas.map { ($0.id, $0) })
        let metricsByID = Dictionary(uniqueKeysWithValues: metrics.map { ($0.id, $0) })
        return Array(selected.compactMap { byID[$0] }.prefix(count)) + selected.compactMap { metricsByID[$0] }
    }

    private func draw() {
        let instant = Date()
        if popover.isShown { now = instant }
        guard let button = item.button else { return }
        let metrics = selected.compactMap(MenuTokenMetric.init(rawValue:)).map { $0.reading(monitor, at: instant) }
        let visible = Self.visibleRows(selected: selected, count: count, quotas: MenuQuotaLine.read(monitor), metrics: metrics)
        let lines = visible.map { row in
            (row.statusLabel(at: instant), row)
        }
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let signature = String(dark) + lines.map { "\($0.0)|\($0.1.fraction ?? -1)|\($0.1.issue ?? "")" }.joined(separator: "\n")
        guard presentation != signature || button.image == nil else { return }
        presentation = signature
        button.setAccessibilityValue(lines.map { _, row in
            let name = row.showsReset ? "\(row.group) \(row.title)" : row.title
            return "\(name) \(row.value)" + (row.stale(instant) ? "，旧读数" : "")
        }.joined(separator: "，"))
        button.toolTip = lines.isEmpty ? "Token·Bridge 额度" : lines.map(\.0).joined(separator: " · ")
        guard !lines.isEmpty else {
            button.image = NSImage(systemSymbolName: "gauge.with.dots.needle.50percent", accessibilityDescription: nil)
            return
        }
        button.image = MenuQuotaArtwork.image(lines, dark: dark)
    }
}

@MainActor private struct SignalQuotaMenuView: View {
    @ObservedObject var menu: SignalQuotaMenu
    @ObservedObject var monitor: RouteMonitor

    var body: some View {
        let rows = MenuTokenMetric.allCases.map { $0.reading(monitor, at: menu.now) } + MenuQuotaLine.read(monitor)
        let groups = uniqueStrings(rows.map(\.group))
        VStack(spacing: 0) {
            HStack {
                Text("队伍额度").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { menu.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .help("立即刷新").accessibilityLabel("立即刷新额度")
                    .disabled(!monitor.networkPermitted || monitor.refreshing || monitor.juapiRefreshing || !monitor.refreshingAPIQuotas.isEmpty)
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
            Divider()
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(groups, id: \.self) { group in
                        VStack(alignment: .leading, spacing: 6) {
                            TeamPortraitStatPair {
                                Text(group).font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                            } trailing: {
                                if let count = rows.first(where: { $0.group == group })?.resetCards {
                                    ResetCardReading(count: count).font(.caption)
                                }
                            }
                            ForEach(rows.filter { $0.group == group }) { row in
                                HStack(spacing: 8) {
                                    Toggle(isOn: Binding(get: { menu.selected.contains(row.id) }, set: { _ in menu.pick(row.id) })) {
                                        Text(row.title).lineLimit(2)
                                    }
                                    .toggleStyle(.checkbox)
                                    .accessibilityLabel("在菜单栏显示\(row.group)\(row.title)")
                                    Spacer(minLength: 0)
                                    if let fraction = row.fraction, fraction.isFinite {
                                        SignalQuotaFill(fraction: fraction, color: Color(nsColor: MenuQuotaArtwork.fill(fraction)))
                                            .frame(width: 38, height: MenuQuotaArtwork.barHeight)
                                            .background {
                                                if fraction <= 0.10 {
                                                    Capsule().fill(Color(nsColor: MenuQuotaArtwork.fill(fraction)).opacity(0.28))
                                                }
                                            }
                                            .accessibilityHidden(true)
                                    }
                                    Text(row.value).monospacedDigit()
                                        .lineLimit(1).minimumScaleFactor(0.85).layoutPriority(1)
                                }
                                if let detail = detail(row) {
                                    Text(detail).font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true).padding(.leading, 22)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, 16).padding(.trailing, 22).padding(.vertical, 12)
            }
            .frame(maxHeight: .infinity)
            Divider()
            HStack(spacing: 8) {
                Picker("菜单栏显示", selection: Binding(get: { menu.count }, set: { menu.setCount($0) })) {
                    ForEach(0...6, id: \.self) { Text($0 == 0 ? "不显示额度" : "额度最多 \($0) 项").tag($0) }
                }.pickerStyle(.menu)
                Spacer(minLength: 0)
                if !monitor.networkPermitted {
                    Text("离线读数").font(.caption).foregroundStyle(.secondary).fixedSize()
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 11)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func detail(_ row: MenuQuotaLine) -> String? {
        var parts: [String] = []
        if let sampled = row.sampled {
            parts.append((row.stale(menu.now) ? "旧读数 " : "更新 ") + sampled.formatted(date: .omitted, time: .standard))
        }
        if row.showsReset, let resets = row.resets {
            parts.append(quotaTiming(resets, expiry: row.expires, now: menu.now))
        }
        if let issue = row.issue { parts.append(issue) }
        return parts.isEmpty ? nil : parts.joined(separator: "  ·  ")
    }
}
