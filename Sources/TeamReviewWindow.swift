import AppKit
import SwiftUI

@MainActor final class TeamReviewWindow:NSObject,NSWindowDelegate {
    static let shared=TeamReviewWindow()
    let desk=ReviewDesk()
    private(set) var panel:NSPanel?
    private var expanded=NSSize(width:490,height:710)
    func show() {
        if let panel {panel.orderFront(nil);desk.observe();return}
        let p=NSPanel(contentRect:NSRect(origin:.zero,size:expanded),styleMask:[.titled,.closable,.resizable,.utilityWindow,.nonactivatingPanel],backing:.buffered,defer:false)
        p.title="Dora Hub Public 审核监视";p.isFloatingPanel=false;p.hidesOnDeactivate=false;p.becomesKeyOnlyIfNeeded=true
        p.level=desk.pinned ? .floating : .normal;p.isReleasedWhenClosed=false;p.delegate=self
        p.minSize=NSSize(width:365,height:265);p.collectionBehavior=[.fullScreenAuxiliary,.moveToActiveSpace]
        p.contentView=NSHostingView(rootView:TeamReviewMonitor(desk:desk,controller:self).teamSkinScope())
        if !p.setFrameUsingName("TeamReviewFrame"){p.center()}
        panel=p;p.orderFront(nil);desk.observe()
    }
    func pin() {desk.pinned.toggle();UserDefaults.standard.set(desk.pinned,forKey:"TeamReviewPinned");panel?.level=desk.pinned ? .floating : .normal}
    func dock(_ right:Bool) {
        guard let p=panel,let bounds=(p.screen ?? NSScreen.main)?.visibleFrame else{return}
        var f=p.frame;f.size.width=min(f.width,bounds.width);f.size.height=min(f.height,bounds.height)
        f.origin.x=right ? bounds.maxX-f.width : bounds.minX;f.origin.y=min(max(f.minY,bounds.minY),bounds.maxY-f.height)
        p.setFrame(f,display:true)
    }
    func fold() {
        guard let p=panel else{return};var f=p.frame;let top=f.maxY
        if !desk.compact {expanded=f.size;f.size.height=90;p.minSize=NSSize(width:365,height:85)}
        else {f.size=expanded;p.minSize=NSSize(width:365,height:265)}
        desk.compact.toggle();f.origin.y=top-f.height;p.setFrame(f,display:true)
    }
    func windowWillClose(_ notification:Notification) {
        if !desk.compact { panel?.saveFrame(usingName:"TeamReviewFrame") }
        panel=nil;desk.compact=false
        if CommandLine.arguments.contains("--team-monitor-only") && !SignalWindows.shared.hasOrdinaryWindow {
            desk.stop()
            NSApp.terminate(nil)
        }
    }
}

private let reviewInk=Color(nsColor:.labelColor)
struct TeamReviewMonitor:View {
    @ObservedObject var desk:ReviewDesk
    let controller:TeamReviewWindow
    @Environment(\.signalSkin) private var skin
    @State private var actionSheet=""
    @State private var sheetTask:String?
    @State private var editSnapshot=""
    private func openSheet(_ name:String) {
        sheetTask = desk.selected
        actionSheet = name
    }
    @State private var paid=false
    @State private var step=true
    @State private var codex=true
    @State private var subscriptions=true
    @State private var role="L2B"
    @State private var replacement=""
    @State private var intensity="medium"
    @State private var exportText=""
    private var d:ReviewJSON {desk.detail}
    private var st:String {d["state"] as? String ?? ""}
    private var direct:Bool {d["directReview"] as? Bool == true}
    private var sim:Bool {d["sim"] as? Bool ?? false}
    private var models:[ReviewModelRow] {reviewDecode([ReviewModelRow].self,d["models"]) ?? []}
    private var pins: [String: [ReviewModelRow]] {
        reviewDecode([String: [ReviewModelRow]].self, d["pins"]) ?? [:]
    }
    private var allowedProviders: [String] { d["allowed"] as? [String] ?? [] }
    private var accountLabels: [String] {
        Set(pins.values.flatMap { $0 }.filter { $0.provider == "codex-subscription" }.map(\.providerLabel)).sorted()
    }
    private var customChannels: [String] {
        Set(pins.values.flatMap { $0 }.filter { reviewUsesExternalAPI($0.provider) }.map(\.provider))
            .sorted { label(for: $0).localizedStandardCompare(label(for: $1)) == .orderedAscending }
    }
    private func label(for provider: String) -> String {
        if provider == "codex-subscription", !accountLabels.isEmpty {
            return "Codex 订阅 / " + accountLabels.joined(separator: "、")
        }
        return models.first(where: { $0.provider == provider })?.providerLabel ?? reviewProviderLabel(provider)
    }
    private var frozenEfforts: [String] {
        if let choices = d["effortChoices"] as? [String: [String]] { return choices[role] ?? [] }
        return ReviewReasoningChoices(pins[role]?.first?.efforts ?? []).levels
    }
    private var taskSelected:Bool {desk.selected != nil && d["id"] as? String==desk.selected}
    var body:some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:8) {
                VStack(alignment:.leading,spacing:1){
                    Text("审核监视").font(.system(size:desk.compact ? 18:25,weight:.semibold,design:.rounded))
                    if desk.compact {Text(reviewStates[st] ?? "等待任务").font(.caption)}
                }
                Spacer()
                Menu {Button("停靠左侧"){controller.dock(false)};Button("停靠右侧"){controller.dock(true)};Button(desk.pinned ? "取消置顶":"窗口置顶"){controller.pin()}} label:{Image(systemName:desk.pinned ? "pin.fill":"sidebar.right")}.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("停靠与置顶")
                Button {controller.fold()} label:{Image(systemName:desk.compact ? "arrow.down.right.and.arrow.up.left":"arrow.up.left.and.arrow.down.right")}.help(desk.compact ? "展开窗口":"收起窗口")
                if !desk.compact {Button {SignalWindows.shared.showRoute()} label:{Image(systemName:"slider.horizontal.3")}.accessibilityLabel("打开审核路由设置")}
            }.buttonStyle(.borderless).padding(.horizontal,15).padding(.vertical,8)
            if !desk.compact {
                Divider()
                HStack {
                    Picker("任务",selection:Binding(get:{desk.pinnedTask ?? ""},set:{id in Task {await desk.select(id)}})){
                        Text("自动跟随").tag("")
                        ForEach(desk.rows){r in Text((r.sim ? "演练 · " : "")+r.title).tag(r.id)}
                    }.labelsHidden().accessibilityLabel("选择审核任务")
                }.padding(.horizontal,14).padding(.vertical,7)
                if taskSelected {
                    ScrollView {
                        TeamReviewDetail(detail: d).id(desk.selected)
                            .padding(15).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider();controls.padding(.horizontal,12).padding(.vertical,6)
                } else {
                    VStack(alignment:.leading,spacing:11) {
                        Text("暂无进行中的审核").font(.system(size:22,weight:.medium,design:.rounded))
                        Text("在 Codex 选择已发布的审核路由，发送审核目标与文件范围。").foregroundStyle(.secondary)
                    }.padding(20);Spacer()
                }
                if !desk.error.isEmpty {Text(desk.error).font(.caption).foregroundStyle(SignalMaterial.warning(for: skin)).padding(8)}
                if !desk.registryErrors.isEmpty {Text(desk.registryErrors).font(.caption).padding(8)}
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
        .background(SignalMaterial.color(for: skin))
        .foregroundStyle(skin == .graphiteCoral ? SignalMaterial.graphiteForeground : reviewInk)
        .buttonStyle(SoftButton())
        .onChange(of:desk.selected){ _,_ in actionSheet="";exportText="";editSnapshot="" }
        .sheet(isPresented:Binding(get:{!actionSheet.isEmpty && sheetTask == desk.selected && taskSelected},set:{if !$0 {actionSheet=""}})){
            actions.padding(10).background(SignalMaterial.color(for: skin)).buttonStyle(SoftButton())
        }
    }

    private var controls:some View {
        HStack {
            if ["ready","running"].contains(st){Button("暂停"){desk.control("pause")}}
            else if ["draft","paused","blocked","uncertain","approval","final_approval"].contains(st), !direct || st != "blocked" {
                Button(st=="draft" ? (direct ? "授权本次审核":"开始") : (st.contains("approval") ? "授权":"继续")) {
                    paid = sim || allowedProviders.contains("deepseek")
                    subscriptions = st == "draft" || allowedProviders.contains("codex-subscription")
                    openSheet("start")
                }
            }
            Menu("任务操作"){
                if st=="draft" && (d["signalRevision"] as? String)==nil {Button("草稿采用当前目录"){desk.control("repin")}}
                if !direct || d["level"] as? Int != 4 && !allowedProviders.contains("deepseek") {
                    Button("重新审核当前快照"){desk.control("rereview")}
                }
                if !direct {
                    Button("模型接管"){role=(d["stage"] as? String).flatMap{["L3","L4","L5"].contains($0) ? $0:nil} ?? "L2B";replacement="";openSheet("takeover")}
                }
                Button("调整推理强度"){role=(d["stage"] as? String).flatMap{reviewRoles.contains($0) ? $0:nil} ?? "L2";openSheet("effort")}
                Button("查看投递材料"){desk.perform("packet",["id":desk.selected ?? ""]){result in exportText=prettyReview(result);openSheet("packet")}}
                if !direct {
                    if st=="complete"{Button("查看交付文件"){desk.perform("result",["id":desk.selected ?? ""]){r in exportText=prettyReview(r);openSheet("result")}}}
                    if st=="complete" {Button("在 Finder 显示交付目录"){desk.perform("export",["id":desk.selected ?? ""]){r in
                        if let p=(r as? ReviewJSON)?["path"] as? String{NSWorkspace.shared.open(URL(fileURLWithPath:p))}
                    }}}
                    Button("修订文件并复审"){desk.perform("packet",["id":desk.selected ?? ""]){r in
                        if let packet=r as? ReviewJSON, let files=packet["files"], let snapshot=packet["snapshot"] as? String {editSnapshot=snapshot;exportText=prettyReview(files);openSheet("edit")}
                    }}
                    Menu("恢复快照并复审"){ForEach(d["snapshots"] as? [String] ?? [],id:\.self){s in Button(String(s.prefix(14))){desk.control("restoreSnapshot",["snapshot":s])}}}
                }
            }
            Spacer()
            if let thread=d["thread"] as? String,UUID(uuidString:thread) != nil,let url=URL(string:"codex://threads/"+thread){Link("打开 Codex",destination:url)}
        }.disabled(desk.busy)
    }
    @ViewBuilder private var actions:some View {
        VStack(alignment:.leading,spacing:12) {
            if actionSheet=="start" {
                Text("本次任务授权").font(.title2.bold());Text(reviewValue(d["goal"])).lineLimit(4)
                Text("允许接收本任务材料的渠道").font(.headline)
                let offline = d["runMode"] as? String == "Offline"
                if offline { Text("仅允许这台 Mac 上冻结的模型").font(.callout) }
                else if direct {
                    Text(allowedProviders.map(label(for:)).joined(separator: "、")).font(.callout)
                } else {
                    Toggle("Step Plan 订阅",isOn:$step);Toggle(reviewProviderLabel("codex"),isOn:$codex)
                    if !accountLabels.isEmpty { Toggle(label(for: "codex-subscription"), isOn: $subscriptions) }
                    Toggle(sim ? "模拟 DeepSeek":"DeepSeek 官方按量计费",isOn:$paid)
                    if !customChannels.isEmpty {
                        Text(customChannels.map(label(for:)).joined(separator: "、"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Text("快照 "+String(reviewValue(d["snapshot"]).prefix(14))).font(.caption.monospaced())
                if st=="uncertain"{Text("上一请求结果未知。继续可能产生第二次调用。").foregroundStyle(SignalMaterial.warning(for: skin))}
                Button(st=="final_approval" ? "确认当前快照通过":"确认并继续"){
                    let chosen = [step ? "step-plan" : nil, codex ? "codex" : nil, paid ? "deepseek" : nil]
                        .compactMap { $0 } + (subscriptions && !accountLabels.isEmpty ? ["codex-subscription"] : []) + customChannels
                    let channels = offline ? ["gguf"] : (direct ? allowedProviders : chosen)
                    desk.control(st.contains("approval") ? "approve" : (st=="draft" ? "start":"resume"),
                                 ["providers":channels, "metered":channels.contains("deepseek")])
                    actionSheet = ""
                }
            } else if actionSheet=="takeover" || actionSheet=="effort" {
                let take=actionSheet=="takeover"
                let eligible = models.filter { $0.provider != "local" && $0.canSelect(for: role, mode: d["runMode"] as? String ?? "Online") }
                let efforts = frozenEfforts
                let chosenEffort = efforts.contains(intensity) ? intensity : efforts.first ?? ""
                Text(take ? "模型接管":"临时推理档位").font(.title2.bold())
                Picker("岗位",selection:$role){ForEach(take ? ["L2","L2B","L3","L4","L5"]:reviewRoles,id:\.self){Text($0+" "+(reviewNames[$0] ?? "")).tag($0)}}
                if take {
                    Picker("已冻结模型",selection:$replacement){Text("请选择").tag("");ForEach(eligible,id:\.reference){m in Text(m.selectionLabel).tag(m.reference)}}
                        .onChange(of: role) { _, _ in replacement = "" }
                } else if efforts.isEmpty {
                    Text("该岗位没有可调推理档位。").font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("推理强度", selection: Binding(get: { chosenEffort }, set: { intensity = $0 })) {
                        ForEach(efforts, id: \.self) { Text($0).tag($0) }
                    }
                }
                Button("应用到本任务"){
                    if take,let m=eligible.first(where:{$0.reference==replacement}){desk.control("takeover",["role":role,"provider":m.provider,"model":m.id])}
                    else if !take {desk.control("effort",["role":role,"effort":chosenEffort])};actionSheet=""
                }.disabled(take ? !eligible.contains(where: { $0.reference == replacement }) : efforts.isEmpty)
            } else if actionSheet=="edit" {
                Text("修订文件并复审").font(.title2.bold())
                TextEditor(text:$exportText).font(.body.monospaced()).frame(minHeight:220)
                Button("保存新快照"){if let files=(try? JSONSerialization.jsonObject(with:Data(exportText.utf8))) as? [String:String] {
                    desk.control("editSnapshot",["files":files,"snapshot":editSnapshot]);actionSheet=""
                } else {desk.error="文件须为文件名与文字内容组成的 JSON 对象"}}
            } else {
                Text(actionSheet=="result" ? "交付文件":"任务材料").font(.title2.bold())
                ScrollView {Text(exportText).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)}.frame(minHeight:260)
            }
            Button("关闭"){actionSheet=""}.keyboardShortcut(.cancelAction)
        }.padding(20).frame(minWidth:365,idealWidth:460)
    }
}


struct TeamReviewDetail: View {
    let detail: ReviewJSON
    @Environment(\.signalSkin) private var skin
    @State private var tab = 0
    private var d: ReviewJSON { detail }
    private var state: String { d["state"] as? String ?? "" }
    private var records: [ReviewJSON] { d["calls"] as? [ReviewJSON] ?? [] }
    private var models: [ReviewModelRow] { reviewDecode([ReviewModelRow].self, d["models"]) ?? [] }

    private func modelLabel(_ receipt: ReviewJSON) -> String {
        let id = reviewValue(receipt["model"])
        guard receipt["provider"] as? String == "codex-subscription", let account = ReviewSubscriptionModel(id) else { return id }
        return models.first { $0.provider == "codex-subscription" && $0.id == id }?.selectionLabel
            ?? account.shortAccount + " / " + account.slug
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(reviewValue(d["title"])).font(.system(size: 21, weight: .medium, design: .rounded))
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Spacer()
                let level = "R" + reviewValue(d["level"])
                Text(d["sim"] as? Bool == true ? "本地演练 " + level : level).font(.caption.bold())
            }
            HStack {
                Text(reviewStates[state] ?? state).bold()
                if let stage = d["stage"] as? String, let label = reviewNames[stage] {
                    Text(label).foregroundStyle(.secondary)
                }
                Spacer()
                Text("返工 " + reviewValue(d["rework"]) + " 次").font(.caption.monospacedDigit())
            }
            Divider()
            Picker("审核明细", selection: $tab) {
                Text("证据").tag(0)
                Text("用量").tag(1)
                Text("事件").tag(2)
            }.pickerStyle(.segmented)
            if tab == 0 { audit }
            else if tab == 1 { ledger }
            else { journal }
        }
    }

    @ViewBuilder private var audit:some View {
        Text(reviewValue(d["goal"])).font(.body).textSelection(.enabled)
        let hash=d["snapshot"] as? String ?? ""
        Text("快照  "+String(hash.prefix(14))).font(.caption.monospaced()).foregroundStyle(.secondary)
        if let err=d["error"] as? String,!err.isEmpty{Label(err,systemImage:"exclamationmark.octagon").foregroundStyle(SignalMaterial.warning(for: skin))}
        if d["conflict"] as? Bool==true {Label("正反审核有分歧",systemImage:"arrow.triangle.branch").bold()}
        let tests=d["evidence"] as? [ReviewJSON] ?? []
        if !tests.isEmpty {Text("客观证据").font(.headline);ForEach(tests.indices,id:\.self){i in let t=tests[i]
            Label(reviewValue(t["id"])+"  "+reviewValue(t["file"])+"  ·  "+reviewValue(t["test"]),
                  systemImage:t["passed"] as? Bool==true ? "checkmark.circle":"xmark.circle").font(.callout).textSelection(.enabled)
        }}
        let reviews=d["reviews"] as? [String:ReviewJSON] ?? [:]
        ForEach(["L3","L4","L5"],id:\.self){key in
            if let r=reviews[key] {
                Divider();Text((reviewNames[key] ?? key)+"   "+(["pass":"通过","revise":"返工","block":"阻断"][reviewValue(r["verdict"])] ?? "未知")).font(.headline)
                if let why=r["rationale"] as? String {Text(why).font(.callout)}
                Text(modelLabel(r)+"   "+((r["evidence"] as? [String]) ?? []).joined(separator:" · ")).font(.caption)
                let issues=r["issues"] as? [ReviewJSON] ?? []
                ForEach(issues.indices,id:\.self){i in
                    let issue = issues[i]
                    Text(reviewValue(issue["severity"])+"   "+reviewValue(issue["finding"])).font(.callout)
                    if let location = issue["location"] as? String, let reproduction = issue["reproduction"] as? String {
                        Text(location + " · " + reproduction).font(.caption).textSelection(.enabled)
                    }
                }
            }
        }
        if let last=records.last {Text("最近调用  "+modelLabel(last)+"\n请求档位  "+reviewValue(last["requested"])+"     服务回执  "+reviewValue(last["actual"])).font(.caption).textSelection(.enabled)}
    }
    @ViewBuilder private var ledger:some View {
        if records.isEmpty {Text("尚无模型调用回执。")}
        let totals=d["totals"] as? [String:ReviewJSON] ?? [:]
        ForEach(totals.keys.sorted(),id:\.self){k in
            if let g=totals[k] {
                let u=g["usage"] as? [String:Int] ?? [:], missing=g["missing"] as? [String:Int] ?? [:]
                let total=u["total"].map{(missing["total",default:0]>0 ? "≥ " : "")+String($0)} ?? "未知"
                HStack {Text(["subscription":"订阅合计","metered":"按量合计","simulation":"演练合计","local":"本地合计","custom":"外部 API 合计"][k] ?? k).bold();Spacer();Text(total+" Token").monospacedDigit()}
            }
        }
        ForEach(Array(records.enumerated()),id:\.offset){i,c in
            let u=c["usage"] as? ReviewJSON ?? [:]
            VStack(alignment:.leading,spacing:4) {
                Text(reviewValue(c["role"])+"   "+modelLabel(c)).bold()
                Text((["subscription":"订阅","metered":"按量","simulation":"演练","local":"本地","custom":"外部 API"][reviewValue(c["billing"])] ?? "未知")+"   ·   费用 "+reviewValue(u["cost"])+"   ·   总 Token "+reviewValue(u["total"]))
                Text("输入 "+reviewValue(u["input"])+"（其中缓存 "+reviewValue(u["cached"])+"）")
                Text("输出 "+reviewValue(u["output"])+"（其中推理 "+reviewValue(u["reasoning"])+"）")
                Text("请求 "+reviewValue(c["requested"])+"   回执 "+reviewValue(c["actual"])+"   耗时 "+reviewValue(c["elapsed"])+" 秒")
            }.font(.callout.monospacedDigit()).textSelection(.enabled);Divider()
        }
    }
    @ViewBuilder private var journal:some View {
        let events=d["events"] as? [ReviewJSON] ?? []
        if events.isEmpty { Text("尚无审核事件。").foregroundStyle(.secondary) }
        ForEach(Array(events.reversed().enumerated()),id:\.offset){_,e in
            let info=e["data"] as? ReviewJSON ?? [:]
            HStack(alignment:.top){Text(String(format:"%04d",e["seq"] as? Int ?? 0)).font(.caption.monospacedDigit());VStack(alignment:.leading){
                Text(reviewValue(e["kind"])).bold()
                if let note=(info["message"] ?? info["reason"] ?? info["model"] ?? info["action"]) as? String{Text(note).font(.caption)}
            };Spacer()}
        }
    }
}
