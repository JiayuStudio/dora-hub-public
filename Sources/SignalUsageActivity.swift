import SwiftUI

struct SignalUsageActivity: View {
    @State private var update: Update?
    @State private var scope: UsageActivityScope = .all

    private struct Fingerprint: Equatable {
        let ledger: String
        let day: Date
        let accounts: [SignalUsageScopeOption]
    }

    private struct Update {
        let fingerprint: Fingerprint
        let options: [SignalUsageScopeOption]
        let snapshots: [UsageActivityScope: UsageActivitySnapshot]
    }

    var body: some View {
        SignalUsageCalendar(
            snapshot: update?.snapshots[scope] ?? update?.snapshots[.all] ?? UsageActivitySnapshot(
                calendar: UsageActivitySnapshot.reportingCalendar, asOf: Date(), days: [:]
            ),
            loading: update == nil,
            options: update?.options ?? [],
            sources: update?.snapshots ?? [:],
            scope: $scope
        )
        .task {
            let root = AppPaths().root
            var previous: Fingerprint?
            while !Task.isCancelled {
                let known = previous
                let next = await Task.detached(priority: .utility) {
                    Self.read(root: root, previous: known)
                }.value
                guard !Task.isCancelled else { return }
                if let next {
                    if next.snapshots[scope] == nil { scope = .all }
                    update = next
                    previous = next.fingerprint
                }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private nonisolated static func read(root: URL, previous: Fingerprint?) -> Update? {
        let calendar = UsageActivitySnapshot.reportingCalendar
        let now = Date()
        let accounts = teamAccounts(root)
        let primaryAccount = teamPrimaryAccountID(root)
        let visiblePlans: Set<String> = ["Pro20x", "Pro10x", "Pro", "Plus", "Business", "Enterprise", "Free"]
        let accountOptions = accounts.enumerated().map { index, account in
            let plan = teamPlanLabel(account, planType: nil)
            let label = account.id == primaryAccount ? "主账号" : "\(index + 1)·" + (visiblePlans.contains(plan) ? plan : "账号")
            return SignalUsageScopeOption(id: .account(account.id), label: label)
        }
        let fingerprint = Fingerprint(
            ledger: UsageOverview.usageSignature(root),
            day: calendar.startOfDay(for: now),
            accounts: accountOptions
        )
        guard fingerprint != previous else { return nil }
        let providers = (try? LibraryStore(root: root).load().providers) ?? []
        let overview = UsageOverview.read(root: root, providers: providers, savedAccounts: accounts, now: now)
        let known = Set(accounts.map(\.id))
        let previousAccounts = overview.accounts.filter { !known.contains($0.id) }.enumerated().map { index, source in
            SignalUsageScopeOption(id: .account(source.id), label: "历史官方账号 \(index + 1)")
        }
        let primary = [SignalUsageScopeOption(id: .all, label: "全部"), .init(id: .official, label: "官方合计")]
        let apiOptions = overview.sources.filter { $0.scope == .otherAPI && !$0.id.hasPrefix("review:") }.map { source in
            SignalUsageScopeOption(id: .api(source.id), label: source.name)
        }
        let options = primary + accountOptions + previousAccounts + SignalUsageScopeOption.groups + apiOptions
        let snapshots = options.reduce(into: [UsageActivityScope: UsageActivitySnapshot]()) { values, option in
            values[option.id] = overview.activitySnapshot(scope: option.id, calendar: calendar, now: now)
        }
        return Update(fingerprint: fingerprint, options: options, snapshots: snapshots)
    }

}

struct SignalUsageScopeOption: Identifiable, Equatable {
    let id: UsageActivityScope
    let label: String

    static let groups: [Self] = [
        .init(id: .stepPlan, label: "Step Plan"), .init(id: .otherAPI, label: "其他 API"), .init(id: .local, label: "本机")
    ]
}

struct SignalUsageCalendar: View {
    private let snapshot: UsageActivitySnapshot
    private let grid: SignalUsageGrid
    private let loading: Bool
    private let options: [SignalUsageScopeOption]
    private let sources: [UsageActivityScope: UsageActivitySnapshot]
    @Binding private var scope: UsageActivityScope
    @State private var selection: Date?
    @State private var hover: Date?
    @FocusState private var focused: Bool
    @Environment(\.signalSkin) private var skin
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(
        snapshot: UsageActivitySnapshot, loading: Bool = false,
        options: [SignalUsageScopeOption] = [], sources: [UsageActivityScope: UsageActivitySnapshot] = [:],
        scope: Binding<UsageActivityScope> = .constant(.all)
    ) {
        self.snapshot = snapshot
        self.grid = SignalUsageGrid(snapshot: snapshot)
        self.loading = loading
        self.options = options
        self.sources = sources
        self._scope = scope
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    heading
                    Spacer(minLength: 0)
                    detail(for: hover ?? selectedDay).fixedSize()
                }
                VStack(alignment: .leading, spacing: 5) {
                    heading
                    detail(for: hover ?? selectedDay)
                }
            }
            breakdown(for: hover ?? selectedDay)
            chart
            legend
        }
        .padding(13)
        .frame(maxWidth: 510, alignment: .leading)
        .modifier(SoftFace(inset: true, radius: 12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: scope) { _, _ in hover = nil }
    }

    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("活跃度").font(.headline).accessibilityAddTraits(.isHeader)
            if !options.isEmpty {
                Picker("统计范围", selection: scopeSelection) {
                    ForEach(options) { option in Text(option.label).tag(option.id) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
            }
        }
        .fixedSize()
    }

    private var scopeSelection: Binding<UsageActivityScope> {
        Binding(get: { scope }, set: { newScope in
            if newScope != scope {
                selection = selectedDay
                scope = newScope
            }
        })
    }

    private var selectedDay: Date {
        selection.map(grid.clamped) ?? grid.latestRecordedDay ?? grid.lastDay
    }

    private func detail(for day: Date) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(dateLabel(day))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Text(tokenLabel(day))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(tokenInk)
        }
        .accessibilityHidden(true)
    }

    private var tokenInk: Color {
        if let accent = SignalMaterial.accent(for: skin) { return accent }
        return scheme == .dark ? Color(red: 0.57, green: 0.85, blue: 0.64) :
                                 Color(red: 0.12, green: 0.39, blue: 0.25)
    }

    @ViewBuilder private func breakdown(for day: Date) -> some View {
        if !loading {
            VStack(alignment: .leading, spacing: 7) {
                if scope == .all, !sources.isEmpty {
                    let official = SignalUsageScopeOption(id: .official, label: "官方")
                    let channels = [official] + SignalUsageScopeOption.groups
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], alignment: .leading, spacing: 6) {
                        ForEach(channels) { option in
                            metric(option.label, value: sources[option.id]?.tokens(on: day), useShort: true)
                        }
                    }
                }
                if scope == .all || scope == .official {
                    let accounts = options.filter { if case .account = $0.id { return true }; return false }
                    if !accounts.isEmpty && !sources.isEmpty {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 126), spacing: 8)], alignment: .leading, spacing: 6) {
                            ForEach(accounts) { option in
                                metric("官方 " + option.label, value: sources[option.id]?.tokens(on: day), useShort: true)
                            }
                        }
                    }
                }
                let fields: [(UsageTokenField, String)] = [
                    (.input, "输入"), (.output, "输出"), (.cached, "缓存读取"), (.cacheWrite, "缓存写入"), (.reasoning, "推理")
                ]
                let detail = snapshot.detail(on: day)
                if detail.reported > 0 {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 85), spacing: 7)], alignment: .leading, spacing: 6) {
                        ForEach(fields, id: \.0) { field, title in
                            let hits = detail.count(for: field)
                            let partial = hits > 0 && (hits < detail.reported || detail.unreported > 0 ||
                                                       snapshot.tokens(on: day) != detail.tokens.total)
                            metric(title, value: hits > 0 ? detail.tokens.value(for: field) : nil, useShort: true, partial: partial)
                        }
                    }
                }
                let totalsOnly = snapshot.tokens(on: day).map { $0 > detail.tokens.total || detail.reported == 0 } ?? false
                let receiptLabel = detail.requestCount > 0
                    ? ["\(detail.reported.formatted()) 笔有用量", detail.unreported > 0 ? "\(detail.unreported.formatted()) 笔未报" : nil].compactMap { $0 }.joined(separator: " / ")
                    : nil
                if snapshot.lifetime != nil || receiptLabel != nil || totalsOnly {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            receiptSummary(label: receiptLabel, totalsOnly: totalsOnly).fixedSize()
                            Spacer(minLength: 0)
                            lifetime.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            receiptSummary(label: receiptLabel, totalsOnly: totalsOnly)
                            lifetime
                        }
                    }
                    .font(.caption2)
                }
            }
        }
    }

    private func receiptSummary(label: String?, totalsOnly: Bool) -> some View {
        HStack(spacing: 8) {
            if let label { Text(label) }
            if totalsOnly { Text("含仅有总量的旧记录") }
        }
        .foregroundStyle(.secondary)
    }

    @ViewBuilder private var lifetime: some View {
        if let total = snapshot.lifetime {
            Text("已记录累计 \(total.formatted()) Token")
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private func metric(_ label: String, value: Int64?, useShort: Bool, partial: Bool = false) -> some View {
        let exact = value.map { $0.formatted() + " Token" } ?? "无用量回执"
        let visible = value.map { (partial ? "≥" : "") + (useShort ? shortTokens($0) : $0.formatted()) } ?? "—"
        return VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(visible).font(.caption.weight(.medium).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(label + " " + (partial ? "已报 " : "") + exact)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue((partial ? "已报 " : "") + exact)
    }

    private func dateLabel(_ day: Date) -> String {
        day.formatted(Date.FormatStyle(
            date: .numeric, time: .omitted, locale: Locale(identifier: "zh_CN"),
            calendar: snapshot.calendar, timeZone: snapshot.calendar.timeZone
        ))
    }

    private func tokenLabel(_ day: Date) -> String {
        if loading { return "正在读取…" }
        guard let tokens = snapshot.tokens(on: day) else {
            return snapshot.detail(on: day).unreported > 0 ? "本日用量未报" : "无 Token 记录"
        }
        return tokens.formatted() + " Token"
    }

    private var chart: some View {
        GeometryReader { geometry in
            let labelWidth: CGFloat = 25
            let labelGap: CGFloat = 5
            let viewportWidth = max(0, geometry.size.width - labelWidth - labelGap)
            let spacing: CGFloat = 2
            let weekCount = CGFloat(grid.weeks.count)
            let cellSize = min(14, max(9, floor((viewportWidth - spacing * (weekCount - 1)) / weekCount)))
            HStack(alignment: .top, spacing: labelGap) {
                weekdayAxis(cellSize: cellSize, spacing: spacing)
                    .frame(width: labelWidth, alignment: .leading)
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: 3) {
                            monthAxis(cellSize: cellSize, spacing: spacing)
                            cells(cellSize: cellSize, spacing: spacing)
                        }
                        .frame(minWidth: viewportWidth, alignment: .leading)
                        .padding(.bottom, 2)
                    }
                    .defaultScrollAnchor(.trailing)
                    .onChange(of: selection) { _, date in
                        if let date { proxy.scrollTo(grid.weekIndex(for: date)) }
                    }
                }
            }
        }
        .frame(height: 129)
        .background {
            if focused {
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(SignalMaterial.accent(for: skin) ?? .accentColor,
                                  lineWidth: contrast == .increased ? 2 : 1.5)
                    .padding(-3)
            }
        }
        .focusable(interactions: .edit)
        .focused($focused)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { key in
            switch key.key {
            case .leftArrow: moveSelection(by: -7)
            case .rightArrow: moveSelection(by: 7)
            case .upArrow: moveSelection(by: -1)
            case .downArrow: moveSelection(by: 1)
            default: return .ignored
            }
            return .handled
        }
        .accessibilityRepresentation {
            Slider(value: accessibleDayIndex, in: 0...Double(grid.dayIndex(for: grid.lastDay)), step: 1) {
                Text("活跃度日历")
            }
            .accessibilityValue("\(dateLabel(selectedDay))，\(tokenLabel(selectedDay))")
            .accessibilityHint("方向键可选择日期。左右按周，上下按天。")
        }
    }

    private var accessibleDayIndex: Binding<Double> {
        Binding(get: { Double(grid.dayIndex(for: selectedDay)) }, set: { index in
            selectDay(at: Int(index))
        })
    }

    private func moveSelection(by days: Int) {
        selectDay(at: grid.dayIndex(for: selectedDay) + days)
    }

    private func selectDay(at index: Int) {
        hover = nil
        selection = grid.date(at: index)
    }

    private func weekdayAxis(cellSize: CGFloat, spacing: CGFloat) -> some View {
        let labels = ["周一", "", "周三", "", "周五", "", ""]
        return VStack(alignment: .leading, spacing: spacing) {
            ForEach(labels.indices, id: \.self) { index in
                Text(labels[index])
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .frame(height: cellSize)
            }
        }
        .padding(.top, 17)
    }

    private func monthAxis(cellSize: CGFloat, spacing: CGFloat) -> some View {
        let width = CGFloat(grid.weeks.count) * (cellSize + spacing) - spacing
        return ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(grid.months) { month in
                Text("\(month.number)月")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .offset(x: min(CGFloat(month.id) * (cellSize + spacing), width - 28))
            }
        }
        .frame(width: width, height: 14)
    }

    private func cells(cellSize: CGFloat, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            ForEach(grid.weeks.indices, id: \.self) { week in
                VStack(spacing: spacing) {
                    ForEach(0..<7) { weekday in
                        Group {
                            if let day = grid.day(week: week, weekday: weekday) {
                                cell(level: grid.level(snapshot.tokens(on: day)))
                                    .overlay {
                                        if day == hover || day == selectedDay {
                                            activeDayOutline
                                        }
                                    }
                            } else {
                                Color.clear
                            }
                        }
                        .frame(width: cellSize, height: cellSize)
                    }
                }
                .id(week)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let location): hover = date(at: location, pitch: cellSize + spacing)
            case .ended: hover = nil
            }
        }
        .gesture(SpatialTapGesture().onEnded { event in
            if let day = date(at: event.location, pitch: cellSize + spacing) {
                selection = day
            }
        })
    }

    @ViewBuilder private var activeDayOutline: some View {
        let shape = RoundedRectangle(cornerRadius: 2)
        let width: CGFloat = contrast == .increased ? 1.5 : 1
        if SignalMaterial.accent(for: skin) != nil {
            shape.strokeBorder(Color.black, lineWidth: width + 1)
                .overlay { shape.strokeBorder(Color.white, lineWidth: width) }
        } else {
            shape.strokeBorder(Color.primary, lineWidth: width)
        }
    }

    private func date(at point: CGPoint, pitch: CGFloat) -> Date? {
        guard point.x >= 0, point.y >= 0 else { return nil }
        return grid.day(week: Int(point.x / pitch), weekday: Int(point.y / pitch))
    }

    private var legend: some View {
        HStack(spacing: 5) {
            Text("近 6 个月")
            Spacer(minLength: 12)
            cell(level: nil).frame(width: 9, height: 9)
            Text("无记录")
            Spacer().frame(width: 4)
            Text("少")
            ForEach(0...4, id: \.self) { level in cell(level: level).frame(width: 9, height: 9) }
            Text("多")
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("近六个月。空心方格无记录，实心方格表示 Token 从少到多。")
    }

    @ViewBuilder
    private func cell(level: Int?) -> some View {
        let shape = RoundedRectangle(cornerRadius: 2)
        if let level {
            shape.fill(palette[level])
        } else {
            let themed = SignalMaterial.accent(for: skin) != nil
            let ink = themed ? Color.white : Color.primary
            let opacity = contrast == .increased ? 0.65 : (themed ? 0.40 : 0.32)
            shape.strokeBorder(ink.opacity(opacity), lineWidth: 0.75)
        }
    }

    private var palette: [Color] {
        if let accent = SignalMaterial.accent(for: skin) {
            return [
                Color(white: contrast == .increased ? 0.41 : 0.36),
                accent.opacity(0.60),
                accent.opacity(0.73),
                accent.opacity(0.86),
                accent
            ]
        }
        if scheme == .dark {
            return [
                Color(red: 0.25, green: 0.30, blue: 0.37),
                Color(red: 0.19, green: 0.35, blue: 0.55),
                Color(red: 0.26, green: 0.48, blue: 0.73),
                Color(red: 0.32, green: 0.61, blue: 0.86),
                Color(red: 0.50, green: 0.73, blue: 0.98)
            ]
        }
        return [
            Color(red: 0.78, green: 0.82, blue: 0.87),
            Color(red: 0.65, green: 0.78, blue: 1.00),
            Color(red: 0.42, green: 0.63, blue: 0.94),
            Color(red: 0.20, green: 0.47, blue: 0.85),
            Color(red: 0.10, green: 0.30, blue: 0.65)
        ]
    }
}

private struct SignalUsageGrid {
    struct Month: Identifiable {
        let id: Int
        let number: Int
    }

    let firstDay: Date
    let lastDay: Date
    let latestRecordedDay: Date?
    let weeks: [[Date?]]
    let months: [Month]
    private let calendar: Calendar
    private let leading: Int
    private let thresholds: [Int64]

    init(snapshot: UsageActivitySnapshot) {
        let calendar = snapshot.calendar
        let lastDay = calendar.startOfDay(for: snapshot.asOf)
        let sixMonthsAgo = calendar.date(byAdding: .month, value: -6, to: lastDay) ?? lastDay
        let firstDay = calendar.date(byAdding: .day, value: 1, to: sixMonthsAgo) ?? lastDay
        let dayCount = (calendar.dateComponents([.day], from: firstDay, to: lastDay).day ?? 0) + 1
        let leading = (calendar.component(.weekday, from: firstDay) + 5) % 7
        let dates = (0..<dayCount).compactMap { calendar.date(byAdding: .day, value: $0, to: firstDay) }
        var padded = Array<Date?>(repeating: nil, count: leading) + dates.map(Optional.some)
        padded += Array<Date?>(repeating: nil, count: (7 - padded.count % 7) % 7)
        let recorded = snapshot.days.filter { firstDay...lastDay ~= $0.key }
        let positives = recorded.values.filter { $0 > 0 }.sorted()
        let monthStarts = dates.enumerated().compactMap { offset, date -> Month? in
            guard calendar.component(.day, from: date) == 1 else { return nil }
            return Month(id: (leading + offset) / 7, number: calendar.component(.month, from: date))
        }
        self.calendar = calendar
        self.firstDay = firstDay
        self.lastDay = lastDay
        self.leading = leading
        latestRecordedDay = (Array(recorded.keys) + snapshot.details.keys.filter { firstDay...lastDay ~= $0 }).max()
        weeks = stride(from: 0, to: padded.count, by: 7).map { Array(padded[$0..<$0 + 7]) }
        // The initial partial month label belongs only if there is room before the first full month.
        if let first = monthStarts.first, first.id >= 3, calendar.component(.month, from: firstDay) != first.number {
            months = [Month(id: 0, number: calendar.component(.month, from: firstDay))] + monthStarts
        } else {
            months = monthStarts
        }
        thresholds = positives.isEmpty ? [] : (1...3).map { positives[($0 * positives.count - 1) / 4] }
    }

    func clamped(_ day: Date) -> Date { min(lastDay, max(firstDay, day)) }

    func day(week: Int, weekday: Int) -> Date? {
        guard weeks.indices.contains(week), weeks[week].indices.contains(weekday) else { return nil }
        return weeks[week][weekday]
    }

    func dayIndex(for day: Date) -> Int {
        calendar.dateComponents([.day], from: firstDay, to: clamped(day)).day ?? 0
    }

    func date(at index: Int) -> Date {
        clamped(calendar.date(byAdding: .day, value: index, to: firstDay) ?? firstDay)
    }

    func weekIndex(for day: Date) -> Int {
        (leading + dayIndex(for: day)) / 7
    }

    func level(_ tokens: Int64?) -> Int? {
        guard let tokens else { return nil }
        guard tokens > 0 else { return 0 }
        return 1 + thresholds.filter { tokens > $0 }.count
    }
}
