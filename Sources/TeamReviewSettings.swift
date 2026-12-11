import SwiftUI

struct TeamReviewSettings: View {
    @ObservedObject var desk:ReviewDesk
    @Environment(\.dismiss) private var dismiss
    @State private var draft:ReviewConfiguration
    @State private var role="L2"
    @State private var fallback=""
    @State private var oldVersion=""
    private let base:String
    init(desk:ReviewDesk,config:ReviewConfiguration) {
        self.desk=desk;self.base=desk.configRevision;_draft=State(initialValue:config)
    }
    private var slot:Binding<ReviewRole> {
        Binding(get:{draft.roles[role]!},set:{draft.roles[role]=$0})
    }
    private var channels:[String] {role=="L0" ? ["local","step-plan","deepseek","codex"] : ["step-plan","deepseek","codex"]}
    private func family(_ provider:String)->String {
        switch provider {case "local":return "policy";case "step-plan":return "step5";case "deepseek":return "deepseek";default:return role=="L5" ? "astra" : "sol"}
    }
    private func modelDescription(_ m:ReviewModelRow)->String {m.provider+"  /  "+m.id}
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Text("原 Team 岗位与策略").font(.system(size:23,weight:.semibold,design:.rounded))
                Spacer();Button("完成"){dismiss()}.keyboardShortcut(.cancelAction)
            }
            HStack {
                Picker("默认策略",selection:$draft.mode){ForEach(["Eco","Smart","Strict"],id:\.self){Text($0).tag($0)}}.frame(width:160)
                Picker("审核下限",selection:Binding(get:{draft.floors[draft.mode] ?? 0},set:{draft.floors[draft.mode]=$0})){
                    ForEach(0...4,id:\.self){Text("R\($0)").tag($0)}
                }.frame(width:120)
                Stepper("最多返工 \(draft.maxRework) 次",value:$draft.maxRework,in:0...5)
            }
            Picker("岗位",selection:$role){ForEach(reviewRoles,id:\.self){Text($0).tag($0)}}.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    Text(reviewNames[role] ?? role).font(.title3.bold())
                    HStack {
                        Picker("渠道",selection:Binding(get:{slot.wrappedValue.provider},set:{v in var r=slot.wrappedValue;r.provider=v;r.family=family(v);r.model="";slot.wrappedValue=r})){
                            ForEach(channels,id:\.self){Text($0).tag($0)}
                        }
                        Picker("模型",selection:slot.model){
                            Text("按官方目录选择稳定版").tag("")
                            ForEach(desk.models.filter{$0.provider==slot.wrappedValue.provider},id:\.reference){m in Text(m.id).tag(m.id)}
                            if !slot.wrappedValue.model.isEmpty && !desk.models.contains(where:{$0.id==slot.wrappedValue.model && $0.provider==slot.wrappedValue.provider}){
                                Text(slot.wrappedValue.model+"（目录不可用）").tag(slot.wrappedValue.model)
                            }
                        }
                    }
                    if slot.wrappedValue.provider=="codex" && slot.wrappedValue.model.isEmpty {
                        Picker("发现规则",selection:slot.family){Text("Sol").tag("sol");Text("Astra").tag("astra")}.frame(maxWidth:240)
                    }
                    HStack {
                        Picker("推理",selection:slot.reasoning){Text("自适应").tag("adaptive");Text("固定").tag("fixed")}
                        if slot.wrappedValue.reasoning=="fixed"{Picker("固定值",selection:slot.fixed){ForEach(reviewLevels,id:\.self){Text($0).tag($0)}}}
                        Picker("上限",selection:slot.ceiling){ForEach(reviewLevels,id:\.self){Text($0).tag($0)}}
                    }
                    HStack {field("任务 Token 预算",slot.budget);field("单次输出",slot.maxOutput);field("并发",slot.concurrency);field("超时（秒）",slot.timeout)}
                    Picker("预算约束",selection:Binding(get:{slot.wrappedValue.budgetMode ?? "reserve"},set:{slot.wrappedValue.budgetMode=$0})){
                        Text("派发前预留，按回执结算").tag("reserve");Text("要求接口硬上限").tag("hard")
                    }
                    Text("原生 Codex 的上下文也占用预算。要求硬上限时，仅派发给支持该上限的接口。").font(.caption).foregroundStyle(.secondary)
                    Text("岗位权限").font(.headline)
                    HStack {
                        ForEach(["contract","snapshot","evidence","propose"],id:\.self){key in
                            Toggle(["contract":"需求","snapshot":"读快照","evidence":"读证据","propose":"提交文件"][key]!,isOn:Binding(
                                get:{slot.wrappedValue.permissions.contains(key)},set:{v in var r=slot.wrappedValue;r.permissions.removeAll{$0==key};if v {r.permissions.append(key)};slot.wrappedValue=r}))
                            .disabled(key=="contract" || (key=="propose" && !["L2","L2B"].contains(role)) || (["L0","L1"].contains(role) && key != "contract"))
                        }
                    }
                    Divider()
                    Text("备用模型顺序").font(.headline)
                    ForEach(Array(slot.wrappedValue.fallbacks.enumerated()),id:\.offset){i,f in
                        HStack {Text("\(i+1)   \(f.provider) / \(f.model)");Spacer()
                            Button("上移"){slot.wrappedValue.fallbacks.swapAt(i,i-1)}.disabled(i==0)
                            Button("移除"){slot.wrappedValue.fallbacks.remove(at:i)}
                        }
                    }
                    HStack {
                        Picker("备用",selection:$fallback){Text("选择目录中的模型").tag("");ForEach(desk.models.filter{$0.provider != "local"},id:\.reference){m in Text(modelDescription(m)).tag(m.reference)}}
                        Button("添加"){if let m=desk.models.first(where:{$0.reference==fallback}) {
                            let f=ReviewSelector(provider:m.provider,family:m.family=="other" ? "" : m.family,model:m.id)
                            if !slot.wrappedValue.fallbacks.contains(f){slot.wrappedValue.fallbacks.append(f)};fallback=""
                        }}.disabled(fallback.isEmpty)
                    }
                    Divider()
                    HStack {
                        Picker("历史版本",selection:$oldVersion){Text("选择配置或目录").tag("")
                            ForEach(desk.versions.indices,id:\.self){i in let x=desk.versions[i];let k=reviewValue(x["kind"]),v=reviewValue(x["id"])
                                Text((k=="config" ? "配置 " : "目录 ")+String(v.prefix(12))).tag(k+"/"+v)
                            }}
                        Button("恢复"){let a=oldVersion.split(separator:"/").map(String.init);if a.count==2{desk.perform("rollback",["kind":a[0],"revision":a[1]]){_ in dismiss()}}}.disabled(oldVersion.isEmpty || desk.busy)
                    }
                    Text("已开始的任务继续使用创建时冻结的配置。").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !desk.error.isEmpty {Text(desk.error).font(.callout).foregroundStyle(.red)}
            HStack {Button("登录独立审核账号"){desk.perform("nativeLogin"){o in
                if let d=o as? ReviewJSON,let v=d["url"] as? String,let url=URL(string:v),url.scheme=="https"{NSWorkspace.shared.open(url)}
            }}.disabled(desk.busy);Button("刷新官方目录"){desk.perform("refresh")}.disabled(desk.busy);Spacer()
                Button("保存岗位与策略"){
                    guard let data=try? JSONEncoder().encode(draft),let obj=try? JSONSerialization.jsonObject(with:data) else {return}
                    desk.perform("saveConfig",["config":obj,"previous":base]){_ in dismiss()}
                }.keyboardShortcut(.defaultAction).disabled(desk.busy)
            }
        }.padding(20).frame(minWidth:540,idealWidth:590,minHeight:470,idealHeight:540)
    }
    private func field(_ title:String,_ value:Binding<Int>)->some View {
        VStack(alignment:.leading){Text(title).font(.caption);TextField(title,value:value,format:.number.grouping(.never)).textFieldStyle(.roundedBorder)}
    }
}
