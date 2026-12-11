import SwiftUI
import IOKit
import Darwin

enum TeamMachineMetric: String, CaseIterable {
    case cpu = "CPU", gpu = "GPU", memory = "内存", disk = "磁盘"

    var icon: String {
        switch self {
        case .cpu: return "waveform.path"
        case .gpu: return "circle.hexagongrid.fill"
        case .memory: return "memorychip"
        case .disk: return "internaldrive"
        }
    }

    func color(_ sample: TeamMachineSample?) -> Color {
        switch self {
        case .cpu: return .teal
        case .gpu: return .purple
        case .memory:
            switch sample?.pressure {
            case 4: return .red
            case 2: return .orange
            case 1: return .green
            default: return .secondary
            }
        case .disk: return .blue
        }
    }

    func value(_ sample: TeamMachineSample) -> Double? {
        switch self {
        case .cpu: return sample.cpu
        case .gpu: return sample.gpu
        case .memory: return sample.memory
        case .disk: return sample.diskRate.map { $0.read + $0.write }
        }
    }

    func label(_ sample: TeamMachineSample?) -> String {
        guard let sample else { return "—" }
        if self == .disk { return sample.diskFree.map { "\(Int($0))GB" } ?? "—" }
        return value(sample).map { "\(Int($0.rounded()))%" } ?? "—"
    }

    func detail(_ sample: TeamMachineSample?) -> String {
        guard let sample else { return "正在读取…" }
        switch self {
        case .cpu, .gpu:
            return "整机占用 " + label(sample)
        case .memory:
            let amount = sample.memory.map { String(format: "%.1f/%.0f GB", $0 / 100 * sample.memoryGB, sample.memoryGB) } ?? "—"
            let pressure = [1: "正常", 2: "升高", 4: "高"][sample.pressure ?? 0] ?? "—"
            return "\(amount) · 压力\(pressure)"
        case .disk:
            let free = sample.diskFree.map { String(format: "系统盘可用 %.0f GB", $0) } ?? "容量 —"
            return free + (sample.diskRate.map { String(format: " · ↑ %.1f ↓ %.1f MB/s", $0.write, $0.read) } ?? " · 读写 —")
        }
    }
}

struct TeamMachineSample: Sendable {
    let at: Date
    var cpu: Double?
    var gpu: Double?
    var memory: Double?
    var pressure: Int32?
    var diskFree: Double?
    var diskTotal: Double?
    var diskRate: (read: Double, write: Double)?
    let memoryGB = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
}

// This sampler is called on a utility task. No subprocess or network polling.
struct TeamMachineSampler: Sendable {
    private var ticks: [UInt32]?
    private var disks: [UInt64: (read: UInt64, write: UInt64)] = [:]
    private var lastIO: TimeInterval?
    private var capacityDate = Date.distantPast
    private var diskFree: Double?
    private var diskTotal: Double?

    mutating func sample() -> TeamMachineSample {
        let now = Date(), uptime = ProcessInfo.processInfo.systemUptime
        var sample = TeamMachineSample(at: now)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var cpu = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(CPU_STATE_MAX)
        if withUnsafeMutablePointer(to: &cpu, { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(CPU_STATE_MAX)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }) == KERN_SUCCESS {
            let next = [cpu.cpu_ticks.0, cpu.cpu_ticks.1, cpu.cpu_ticks.2, cpu.cpu_ticks.3]
            if let ticks {
                let delta = zip(next, ticks).map { Double($0 &- $1) }
                let total = delta.reduce(0, +)
                if total > 0 { sample.cpu = 100 * (1 - delta[Int(CPU_STATE_IDLE)] / total) }
            }
            ticks = next
        }

        var vm = vm_statistics64_data_t()
        let vmCapacity = MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride
        count = mach_msg_type_number_t(vmCapacity)
        if withUnsafeMutablePointer(to: &vm, { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: vmCapacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }) == KERN_SUCCESS {
            let pages = max(0, Double(vm.internal_page_count) - Double(vm.purgeable_count)) +
                Double(vm.wire_count) + Double(vm.compressor_page_count)
            let used = pages * Double(vm_kernel_page_size)
            sample.memory = min(100, used / Double(ProcessInfo.processInfo.physicalMemory) * 100)
        }
        var pressure: Int32 = 0, length = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &length, nil, 0) == 0,
           [1, 2, 4].contains(pressure) { sample.pressure = pressure }

        sample.gpu = entries("IOAccelerator", property: "PerformanceStatistics").compactMap {
            ($0.values["Device Utilization %"] as? NSNumber)?.doubleValue
        }.filter { (0...100).contains($0) }.max()

        var nextDisks: [UInt64: (read: UInt64, write: UInt64)] = [:]
        for entry in entries("IOBlockStorageDriver", property: "Statistics") {
            guard let read = entry.values["Bytes (Read)"] as? NSNumber,
                  let write = entry.values["Bytes (Write)"] as? NSNumber else { continue }
            nextDisks[entry.id] = (read.uint64Value, write.uint64Value)
        }
        if let lastIO, uptime > lastIO, uptime - lastIO < 10 {
            var read = 0.0, write = 0.0, matched = false
            for (id, next) in nextDisks {
                guard let old = disks[id], next.read >= old.read, next.write >= old.write else { continue }
                matched = true
                read += Double(next.read - old.read); write += Double(next.write - old.write)
            }
            if matched { sample.diskRate = (read / (uptime - lastIO) / 1_000_000, write / (uptime - lastIO) / 1_000_000) }
        }
        disks = nextDisks; lastIO = uptime
        if now.timeIntervalSince(capacityDate) >= 15 {
            let values = try? URL(fileURLWithPath: "/System/Volumes/Data").resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
            diskFree = values?.volumeAvailableCapacity.map { Double($0) / 1_000_000_000 }
            diskTotal = values?.volumeTotalCapacity.map { Double($0) / 1_000_000_000 }
            capacityDate = now
        }
        sample.diskFree = diskFree
        sample.diskTotal = diskTotal
        return sample
    }

    private func entries(_ type: String, property: String) -> [(id: UInt64, values: [String: Any])] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(type), &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }
        var result: [(UInt64, [String: Any])] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var id: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS,
                  let values = IORegistryEntryCreateCFProperty(service, property as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? [String: Any] else { continue }
            result.append((id, values))
        }
        return result
    }
}

@MainActor final class TeamPerformanceMonitor: ObservableObject {
    @Published private(set) var samples: [TeamMachineSample] = []
    @Published private(set) var calls = DoraCallActivity()
    private var sampling: Task<Void, Never>?

    func setActive(_ active: Bool) {
        if !active {
            sampling?.cancel(); sampling = nil
        } else if sampling == nil {
            sampling = Task.detached(priority: .utility) { [weak self] in
                var sampler = TeamMachineSampler()
                var callSampler = DoraCallSampler()
                while !Task.isCancelled {
                    let sample = sampler.sample()
                    guard !Task.isCancelled, let self else { return }
                    await self.append(sample, calls: callSampler.sample(now: sample.at))
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
    }

    private func append(_ sample: TeamMachineSample, calls: DoraCallActivity) {
        guard sampling != nil, !Task.isCancelled else { return }
        if self.calls != calls { self.calls = calls }
        samples = Array(samples.filter { sample.at.timeIntervalSince($0.at) < 60 }.suffix(59)) + [sample]
    }

    deinit { sampling?.cancel() }
}

struct TeamPerformanceStrip: View {
    @ObservedObject var monitor: TeamPerformanceMonitor
    var open: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            metrics(TeamMachineMetric.allCases[...])
            VStack(alignment: .leading, spacing: 3) {
                metrics(TeamMachineMetric.allCases.prefix(2))
                metrics(TeamMachineMetric.allCases.suffix(2))
            }.fixedSize()
        }.buttonStyle(.plain).font(.system(size: 9, weight: .medium))
    }

    private func metrics(_ metrics: ArraySlice<TeamMachineMetric>) -> some View {
        HStack(spacing: 3) {
            ForEach(metrics, id: \.self) { metric in
                let sample = monitor.samples.last
                let tint = metric.color(sample)
                Button(action: open) {
                    HStack(spacing: 2) {
                        Image(systemName: metric.icon).foregroundStyle(tint)
                        Text(metric.rawValue + " " + metric.label(sample)).monospacedDigit()
                    }
                    .padding(.horizontal, 4).padding(.vertical, 3)
                    .modifier(TeamCard(color: tint))
                }.help(metric.detail(sample)).accessibilityLabel(metric.rawValue + " " + metric.detail(sample))
            }
        }.fixedSize()
    }
}

struct TeamPerformanceBoard: View {
    @ObservedObject var monitor: TeamPerformanceMonitor
    let columns: Int
    var sectionHeight: CGFloat?
    var shown: Binding<Bool>?
    var style = TeamPanelStyle.compact
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func height(columns: Int, style: TeamPanelStyle) -> CGFloat {
        let rows = CGFloat(4 / columns)
        return 18 + rows * (style == .icon ? (columns == 4 ? 62 : 37) : 33) + (rows - 1) * 4
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("本机性能", systemImage: "gauge.with.dots.needle.50percent").fontWeight(.semibold)
                if let shown { TeamPaneToggle(pane: .performance, shown: shown) }
                Spacer()
                if shown?.wrappedValue != false { Text("最近 60 秒").monospacedDigit() }
            }.font(.system(size: 9)).foregroundStyle(.secondary).frame(height: 14)
            if shown?.wrappedValue != false {
                let rows = 4 / columns
                let height = sectionHeight ?? Self.height(columns: columns, style: style)
                let tileHeight = max(24, (height - 18 - CGFloat(rows - 1) * 4) / CGFloat(rows))
                VStack(spacing: 4) {
                    ForEach(0..<rows, id: \.self) { row in
                        HStack(spacing: 4) {
                            ForEach(Array(TeamMachineMetric.allCases.dropFirst(row * columns).prefix(columns)), id: \.self) { metric in
                                tile(metric, height: tileHeight).frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
            }
        }
    }

    private func tile(_ metric: TeamMachineMetric, height: CGFloat) -> some View {
        let sample = monitor.samples.last, tint = metric.color(sample)
        let label = metric.label(sample)
        let fraction: Double? = if metric == .disk {
            sample.flatMap { value in value.diskFree.flatMap { free in value.diskTotal.flatMap { $0 > 0 ? free / $0 : nil } } }
        } else {
            sample.flatMap(metric.value).map { $0 / 100 }
        }
        let diskRate = sample?.diskRate
        let reading = diskRate.map { rates in
            if max(rates.read, rates.write) >= 1_000 { return String(format: "↓%.1f ↑%.1f GB/s", rates.read / 1_000, rates.write / 1_000) }
            if max(rates.read, rates.write) >= 10 { return String(format: "↓%.0f ↑%.0f MB/s", rates.read, rates.write) }
            return String(format: "↓%.1f ↑%.1f MB/s", rates.read, rates.write)
        } ?? "读写 —"
        let pressure = sample?.pressure ?? 0
        let stacked = style == .icon && columns == 4
        let ringSize = stacked ? min(54, max(26, height - 28)) : style == .icon ? 26 : 23
        let ring = TeamStatusRing(fraction: fraction, color: tint, size: ringSize) {
            Image(systemName: metric.icon).font(.system(size: style == .icon ? 12 : 9, weight: .semibold))
                .foregroundStyle(tint).opacity(metric == .gpu ? 0.35 + (sample?.gpu ?? 0) / 155 : 1)
        }
        let details = VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                if style == .standard { Image(systemName: metric.icon).foregroundStyle(tint) }
                Text(metric.rawValue).fontWeight(.semibold)
                Spacer(minLength: 2)
                ViewThatFits(in: .horizontal) {
                    Text(label + (metric == .disk && sample?.diskFree != nil ? " 可用" : "")).fixedSize()
                    Text(metric == .disk && sample?.diskFree != nil ? "余 " + label.replacingOccurrences(of: "GB", with: "G") : label)
                        .fixedSize()
                }
                    .contentTransition(.numericText()).fontWeight(.medium)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: label)
            }.font(.system(size: 9))
            HStack(spacing: 3) {
                TeamPerformanceLine(metric: metric, samples: monitor.samples, seconds: 60)
                    .frame(height: max(7, height - (stacked ? ringSize + 23 : 23))).accessibilityHidden(true)
                if metric == .disk {
                    Text(reading).foregroundStyle((diskRate.map { $0.read + $0.write } ?? 0) > 0.05 ? tint : Color.secondary)
                        .font(.system(size: 7)).lineLimit(1).minimumScaleFactor(0.64).layoutPriority(1)
                } else if metric == .memory, pressure > 0 {
                    Text(pressure == 1 ? "正常" : pressure == 2 ? "升高" : "高压")
                        .foregroundStyle(tint).font(.system(size: 7))
                }
            }
        }
        return Group {
            if stacked {
                VStack(spacing: 1) { ring; details }
            } else if style != .standard {
                HStack(spacing: 3) { ring; details }
            } else {
                details
            }
        }
        .lineLimit(1).minimumScaleFactor(0.72).monospacedDigit()
        .padding(.horizontal, 5).frame(height: height)
        .modifier(TeamCard(color: tint))
        .help(metric.detail(sample))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(metric.rawValue + " " + metric.detail(sample))
    }
}

private struct TeamPerformanceLine: View {
    var metric: TeamMachineMetric
    var samples: [TeamMachineSample]
    var seconds: TimeInterval

    var body: some View {
        Canvas { context, size in
            guard let newest = samples.last?.at else { return }
            let maximum = metric == .disk ? max(1, samples.compactMap(metric.value).max() ?? 1) : 100
            var path = Path(), prior: Date?, latest: CGPoint?
            for sample in samples {
                let age = newest.timeIntervalSince(sample.at)
                guard age >= 0, age <= seconds, let value = metric.value(sample) else { prior = nil; continue }
                let point = CGPoint(x: 1 + (size.width - 2) * (1 - age / seconds),
                                    y: size.height - 1 - (size.height - 2) * value / maximum)
                if let prior, sample.at.timeIntervalSince(prior) <= 3 { path.addLine(to: point) }
                else { path.move(to: point) }
                prior = sample.at; latest = point
            }
            let tint = metric.color(samples.last)
            context.stroke(path, with: .color(tint.opacity(0.83)), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            if let latest {
                context.fill(Path(ellipseIn: CGRect(x: latest.x - 2.5, y: latest.y - 2.5, width: 5, height: 5)), with: .color(tint.opacity(0.20)))
                context.fill(Path(ellipseIn: CGRect(x: latest.x - 1.25, y: latest.y - 1.25, width: 2.5, height: 2.5)), with: .color(tint))
            }
        }
    }
}

struct DoraCallBoard: View {
    @ObservedObject var monitor: TeamPerformanceMonitor
    var shown: Binding<Bool>?
    var style = TeamPanelStyle.compact

    static func height(style: TeamPanelStyle) -> CGFloat { style == .icon ? 92 : 62 }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("服务调用", systemImage: "waveform.path.ecg").fontWeight(.semibold)
                if let shown { TeamPaneToggle(pane: .calls, shown: shown) }
                Spacer()
                if shown?.wrappedValue != false { Text("最近 60 秒") }
            }.font(.system(size: 9)).foregroundStyle(.secondary).frame(height: 14)
            if shown?.wrappedValue != false {
                HStack(spacing: 4) {
                    tile("中枢 MCP", icon: "point.3.connected.trianglepath.dotted", color: .cyan,
                         counts: monitor.calls.mcp, scope: "中枢托管的音视频 MCP 工具回执")
                    tile("OpenViking", icon: "books.vertical.fill", color: .indigo,
                         counts: monitor.calls.viking, scope: "本机记忆与 Agent 镜像的业务 HTTP 完成回执")
                }
            }
        }
    }

    private func tile(_ title: String, icon: String, color: Color, counts: DoraCallCounts, scope: String) -> some View {
        let available = counts.sources > 0
        let total = counts.total
        let value = available ? (counts.partial ? "≥" : "") + "\(total) 次" : "—"
        let detail = available ? "\(scope)，最近 60 秒 \(value)，失败 \(counts.failures) 次。圆环表示已观察调用的成功比例。"
            + (counts.partial ? "部分回执不可见。" : "") : "\(scope)，暂无可读回执来源。"
        let stacked = style == .icon
        let ring = TeamStatusRing(fraction: available && total > 0 ? Double(total - counts.failures) / Double(total) : 0,
                                  color: available ? color : .secondary, size: stacked ? 36 : 25) {
            Image(systemName: icon).font(.system(size: stacked ? 13 : 10, weight: .semibold))
                .foregroundStyle(available ? color : .secondary)
        }
        let details = VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 2) {
                Text(title).fontWeight(.semibold)
                Spacer(minLength: 0)
                Text(value).monospacedDigit()
            }.font(.system(size: 10))
            HStack(spacing: 3) {
                Canvas { context, size in
                    guard available else { return }
                    var trace = Path()
                    let maxCount = Double(max(1, counts.seconds.max() ?? 0))
                    for (index, count) in counts.seconds.enumerated() {
                        let x = CGFloat(index) * (size.width - 1) / 59
                        let y = size.height - 1 - CGFloat(Double(count) / maxCount) * (size.height - 2)
                        let point = CGPoint(x: x, y: y)
                        if index == 0 { trace.move(to: point) } else { trace.addLine(to: point) }
                    }
                    context.stroke(trace, with: .color(color), lineWidth: 1.2)
                }.frame(height: stacked ? 9 : 7)
                if counts.failures > 0 {
                    Text("失败 \(counts.failures)").foregroundStyle(.orange).font(.system(size: 8))
                }
            }
        }
        return Group {
            if stacked { VStack(spacing: 2) { ring; details } }
            else { HStack(spacing: 4) { ring; details } }
        }
        .lineLimit(1).minimumScaleFactor(0.72)
        .padding(.horizontal, 5).frame(maxWidth: .infinity).frame(height: Self.height(style: style) - 18)
        .modifier(TeamCard(color: color)).help(detail)
        .accessibilityElement(children: .ignore).accessibilityLabel(title + "。" + detail)
    }
}
