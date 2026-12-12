import SwiftUI

struct DoraSample {
    let rows: [RouteEvent]
    let connected: Bool
    var done: Int { count(["completed"]) }
    var dropped: Int { count(["interrupted"]) }
    var failed: Int { count(["failed"]) }
    var live: Int { connected ? count(["connecting","streaming"]) : 0 }
    var terminal: Int { done + dropped + failed }
    func count(_ states:[String]) -> Int { rows.filter { states.contains($0.phase) }.count }
    var rate: String {
        terminal == 0 ? "—" : String(format: "%.1f%%",100 * Double(done) / Double(terminal))
    }
    var latency: String {
        let times = rows.compactMap { row -> Double? in
            guard let a = row.openedAt, let b = row.startedAt, b >= a else { return nil }
            return b.timeIntervalSince(a)
        }.sorted()
        guard !times.isEmpty else { return "—" }
        let value = (times[times.count/2] + times[(times.count-1)/2]) / 2
        return value < 1 ? String(format:"%.0f ms",value*1000) : String(format:"%.2f s",value)
    }
    func series(_ phases:[String]) -> [Double] {
        guard !rows.isEmpty else { return [] }
        let bucket = max(1, Int(ceil(Double(rows.count)/20)))
        let older = Array(rows.reversed())
        return stride(from:0,to:older.count,by:bucket).map { start in
            let part = older[start..<min(start+bucket,older.count)]
            return Double(part.filter { phases.contains($0.phase) }.count) / Double(part.count)
        }
    }
}

struct DoraOverview: View {
    @ObservedObject var monitor: RouteMonitor
    let online: Bool
    let navigate: (String) -> Void
    let open: (SignalTeamCommand) -> Void
    let inspect: (String?,Bool) -> Void
    @State private var limit = 50
    @Environment(\.colorScheme) private var scheme
    private let aqua = Color(red:0.20,green:0.87,blue:1)
    private let iris = Color(red:0.71,green:0.58,blue:1)
    private let gold = Color(red:1,green:0.76,blue:0.36)
    private let rose = Color(red:1,green:0.50,blue:0.60)
    private var sample: DoraSample {
        DoraSample(rows:Array(monitor.receipts.prefix(limit)), connected:monitor.bridgeConnected)
    }
    var body: some View {
        let set = sample
        VStack(alignment:.leading,spacing:18) {
            instrument(set)
            HStack(spacing: 8) {
                shortcut("API 渠道","point.3.connected.trianglepath.dotted", enabled: online) { open(.channels) }
                shortcut("模型排序","list.number") { open(.models) }
                shortcut("Codex Side","macwindow.on.rectangle") { navigate("Codex Side") }
                shortcut("账号管理","person.crop.circle", enabled: online) { open(.accounts) }
            }
            HStack {
                Text("渠道表现").font(.system(size:16,weight:.semibold))
                Spacer()
                Button { navigate("用量情况") } label: {
                    HStack(spacing:4) { Text("查看用量"); Image(systemName:"chevron.right").font(.caption2) }
                }.buttonStyle(.plain).foregroundStyle(scheme == .dark ? aqua : .blue)
            }
            channels(set)
            HStack {
                Text("最近异常").font(.system(size:16,weight:.semibold))
                Spacer()
                Button { inspect(nil,true) } label: {
                    HStack(spacing:4) { Text("全部异常"); Image(systemName:"chevron.right").font(.caption2) }
                }.buttonStyle(.plain).foregroundStyle(scheme == .dark ? aqua : .blue)
            }
            let issues = set.rows.filter { ["failed","interrupted"].contains($0.phase) }
            if issues.isEmpty {
                Label(set.rows.isEmpty ? "暂无请求" : "当前样本无失败或中断", systemImage:"tray")
                    .foregroundStyle(.secondary).font(.callout)
            } else {
                ForEach(issues.prefix(3)) { row in
                    Button { inspect(row.id,false) } label: {
                        HStack(spacing:10) {
                            let failed = row.phase == "failed"
                            Image(systemName: failed ? "xmark.circle" : "exclamationmark.triangle")
                                .foregroundStyle(failed ? Color.pink : .orange)
                            Text(failed ? "失败" : "中断").fontWeight(.medium)
                            Text(channel(row)).lineLimit(1)
                            Text(row.model).lineLimit(1).foregroundStyle(.secondary)
                            Spacer(minLength:4)
                            if let code = row.http { Text("HTTP \(code)").monospacedDigit() }
                            Text(row.at, style:.time).foregroundStyle(.secondary)
                            Image(systemName:"chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }.font(.callout).lineLimit(1).padding(.horizontal,6).frame(minHeight:24).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }
    private var heartbeat:String {
        if monitor.bridgeConnected { return "已连接" }
        return monitor.bridgeSnapshot == nil ? "等待连接" : "心跳过期"
    }
    private func instrument(_ set:DoraSample) -> some View {
        VStack(alignment:.leading,spacing:15) {
            HStack(spacing:9) {
                Image(systemName:"waveform.path.ecg").foregroundStyle(aqua).font(.title2)
                Text("主 Bridge").font(.system(size:16,weight:.semibold))
                HStack(spacing:5) {
                    Circle().fill(set.connected ? aqua : gold).frame(width:6,height:6)
                    Text(heartbeat).foregroundStyle(.white.opacity(0.82))
                }.font(.caption)
                if let build = monitor.bridgeSnapshot?.teamBuild {
                    Text("b\(build)").font(.system(size:11,design:.monospaced)).foregroundStyle(.white.opacity(0.63))
                }
                Spacer(minLength:4)
                Menu {
                    ForEach([20,50,100],id:\.self) { n in
                        Button { limit = n } label: {
                            if n == limit { Label("最近 \(n) 条",systemImage:"checkmark") }
                            else { Text("最近 \(n) 条") }
                        }
                    }
                } label: { Text("最近 \(limit) 条") }.fixedSize().help("按发起时间选取主 Bridge 快照内的请求")
            }
            HStack(spacing: 9) {
                gauge("进行中","waveform",iris,set.live,set,["connecting","streaming"],available:set.connected)
                gauge("已完成","checkmark",aqua,set.done,set,["completed"])
                gauge("中断","pause.fill",gold,set.dropped,set,["interrupted"])
                gauge("失败","exclamationmark",rose,set.failed,set,["failed"])
            }
            HStack(spacing:14) {
                reading("完成率",set.rate).help("完成 ÷（完成 + 中断 + 失败），排除进行中和取消")
                Divider().frame(height:13).overlay(.white.opacity(0.18))
                reading("首响中位",set.latency).help("从发起到开始回传，仅计算有完整时间戳的请求")
                Spacer(minLength:0)
                Button { inspect(nil,false) } label: {
                    HStack(spacing:4) {
                        Text("\(set.rows.count) 条记录")
                        Image(systemName:"arrow.up.right").font(.caption)
                    }.foregroundStyle(aqua)
                }.buttonStyle(.plain)
            }.font(.callout).lineLimit(1).minimumScaleFactor(0.8)
        }.foregroundStyle(.white).environment(\.colorScheme,.dark)
            .padding(18)
            .background(LinearGradient(colors:[Color(red:0.075,green:0.16,blue:0.34),Color(red:0.037,green:0.075,blue:0.184)],
                                       startPoint:.topLeading,endPoint:.bottomTrailing),
                        in:RoundedRectangle(cornerRadius:20,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:20,style:.continuous).strokeBorder(.white.opacity(0.12)))
    }
    private func reading(_ label:String,_ value:String) -> some View {
        HStack(spacing:6) {
            Text(label).foregroundStyle(.white.opacity(0.69))
            Text(value).font(.system(size:14,weight:.semibold,design:.rounded)).monospacedDigit()
        }
    }
    private func gauge(_ label:String,_ icon:String,_ color:Color,_ count:Int,_ set:DoraSample,_ phases:[String],available:Bool = true) -> some View {
        let active = available && !set.rows.isEmpty
        let value = active ? "\(count)" : "—"
        let level = active ? Double(count)/Double(set.rows.count) : 0
        let series = active ? set.series(phases) : []
        return VStack(spacing:4) {
            ZStack {
                Circle().trim(from:0,to:0.78).stroke(color.opacity(0.17),style:StrokeStyle(lineWidth:6,lineCap:.round)).rotationEffect(.degrees(129.6))
                Circle().trim(from:0,to:level*0.78).stroke(color, style:StrokeStyle(lineWidth:6,lineCap:.round)).rotationEffect(.degrees(129.6))
                Circle().trim(from:0,to:0.78).stroke(color.opacity(0.54),style:StrokeStyle(lineWidth:2,dash:[1,3.6])).padding(7).rotationEffect(.degrees(129.6))
                Image(systemName:icon).font(.system(size:21,weight:.medium)).foregroundStyle(color)
                HStack(spacing:4) {
                    ForEach(0..<4,id:\.self) { i in
                        Circle().fill(color.opacity(Double(i) < level*4 ? 1 : 0.24)).frame(width:4,height:4)
                    }
                }.offset(y:30)
            }.frame(width:76,height:76)
            HStack(alignment:.firstTextBaseline,spacing:6) {
                Text(label).font(.callout.weight(.medium)).foregroundStyle(.white.opacity(0.82))
                Text(value).font(.system(size:21,weight:.bold,design:.rounded)).monospacedDigit()
            }.lineLimit(1).minimumScaleFactor(0.75)
            Canvas { context,size in
                guard !series.isEmpty else { return }
                var line = Path()
                for (i,v) in series.enumerated() {
                    let point = CGPoint(x:2+CGFloat(i)*(size.width-4)/CGFloat(max(1,series.count-1)), y:(size.height-4)*(1-v)+2)
                    if i == 0 { line.move(to:point) } else { line.addLine(to:point) }
                    if i == series.count-1 {
                        context.fill(Path(ellipseIn:CGRect(x:point.x-2,y:point.y-2,width:4,height:4)),with:.color(color))
                    }
                }
                context.stroke(line,with:.color(color),style:StrokeStyle(lineWidth:1.4,lineCap:.round,lineJoin:.round))
            }.frame(height:14).padding(.horizontal,10)
        }.frame(maxWidth:.infinity).padding(.vertical,9)
            .background(LinearGradient(colors:[color.opacity(0.11),.white.opacity(0.025)],startPoint:.topLeading,endPoint:.bottomTrailing),
                        in:RoundedRectangle(cornerRadius:15,style:.continuous))
            .overlay(RoundedRectangle(cornerRadius:15,style:.continuous).strokeBorder(color.opacity(0.23)))
            .accessibilityElement(children:.ignore).accessibilityLabel("\(label) \(value)")
            .help("\(label) \(value) · 圆环为样本占比，下方按请求从旧到新分组显示占比")
    }
    private func channel(_ row:RouteEvent) -> String {
        row.destination == "official" ? "官方账号" : (row.provider.isEmpty ? "第三方 API" : row.provider)
    }
    private func channels(_ set:DoraSample) -> some View {
        let groups = Dictionary(grouping:set.rows,by:channel)
        let names = groups.keys.sorted { a,b in
            let x = groups[a]?.count ?? 0, y = groups[b]?.count ?? 0
            return x == y ? a < b : x > y
        }
        return VStack(spacing:0) {
            if names.isEmpty {
                Label("主 Bridge 收到请求后将在这里汇总",systemImage:"tray").foregroundStyle(.secondary)
                    .frame(maxWidth:.infinity,alignment:.leading).padding(14)
            } else {
                line(["渠道","请求","完成率","首响中位","中断","失败"],header:true)
                ForEach(names,id:\.self) { name in
                    let subset = DoraSample(rows:groups[name] ?? [],connected:set.connected)
                    Divider().opacity(0.6)
                    line([name,String(subset.rows.count),subset.rate,subset.latency,String(subset.dropped),String(subset.failed)],header:false)
                }
            }
        }
        .background(Color.primary.opacity(scheme == .dark ? 0.055 : 0.034),in:RoundedRectangle(cornerRadius:13))
        .overlay(RoundedRectangle(cornerRadius:13).strokeBorder(Color.primary.opacity(0.08)))
    }
    private func line(_ values:[String],header:Bool) -> some View {
        HStack(spacing:6) {
            Text(values[0]).frame(maxWidth:.infinity,alignment:.leading).help(values[0])
            ForEach(1..<6,id:\.self) { i in
                Text(values[i]).monospacedDigit()
                    .frame(width:[0,45,62,78,39,39][i],alignment:.trailing)
            }
        }.lineLimit(1).minimumScaleFactor(0.8).padding(.horizontal,14).frame(height:header ? 30 : 36)
            .font(header ? .caption : .callout.weight(.medium)).foregroundStyle(header ? Color.secondary : .primary)
    }
    private func shortcut(_ label:String,_ icon:String,enabled:Bool = true,_ action:@escaping ()->Void) -> some View {
        Button(action:action) {
            HStack(spacing:6) {
                Image(systemName:icon).foregroundStyle(.secondary)
                Text(label).lineLimit(1).minimumScaleFactor(0.76)
            }.font(.system(size:13,weight:.medium)).frame(maxWidth:.infinity).frame(height:34)
                .background(Color.primary.opacity(0.05),in:RoundedRectangle(cornerRadius:10))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.48)
            .help(enabled ? label : "在 Online 或 Hybrid 模式打开")
    }
}
