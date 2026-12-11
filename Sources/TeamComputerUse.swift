import Foundation

enum TeamHostAction: String, Equatable, Sendable { case observe, operate, access }

enum TeamHostTools {
    // Read only call identifiers; a quoted example or a comment is not a method invocation.
    enum Token: Equatable { case word(String), literal(String), mark(Character) }
    static func lex(_ code: String, hashComments: Bool = false) -> [Token] {
        let chars = Array(code.prefix(32_768)); var out:[Token]=[], i=0
        while i < chars.count {
            let c=chars[i]; i+=1
            if c.isWhitespace { continue }
            if hashComments && c == "#" {
                while i < chars.count && !chars[i].isNewline { i += 1 }
                continue
            }
            if c == "/" && i < chars.count && chars[i] == "/" {
                i+=1; while i < chars.count && !chars[i].isNewline { i+=1 }; continue
            }
            if c == "/" && i < chars.count && chars[i] == "*" {
                i+=1; while i+1 < chars.count && !(chars[i]=="*" && chars[i+1]=="/") { i+=1 }; i=min(i+2,chars.count); continue
            }
            if c == "\"" || c == "'" || c == "`" {
                var value=""
                let triple = hashComments && c != "`" && i + 1 < chars.count && chars[i] == c && chars[i + 1] == c
                if triple { i += 2 }
                while i < chars.count {
                    let x=chars[i]; i+=1
                    if x==c {
                        if !triple { break }
                        if i + 1 < chars.count && chars[i] == c && chars[i + 1] == c { i += 2; break }
                    }
                    if x=="\\" && i < chars.count {
                        let next=chars[i]; i+=1
                        value.append(next=="n" ? "\n" : next=="t" ? "\t" : next)
                    } else { value.append(x) }
                }
                out.append(.literal(value)); continue
            }
            if c.isLetter || c.isNumber || c=="_" || c=="$" {
                let start=i-1
                while i<chars.count && (chars[i].isLetter || chars[i].isNumber || chars[i]=="_" || chars[i]=="$") { i+=1 }
                out.append(.word(String(chars[start..<i]).lowercased()))
            } else { out.append(.mark(c)) }
        }
        return out
    }
    private static let observe: Set<String> = ["getapp","getbrowser","gettab","getstate","listapps","getaxstate","getaxstateandscreenshot",
        "getscreenshot","screenshot","snapshot","domsnapshot","getwindowstate","getappstate","getappwindows","gettext","innertext","textcontent","isvisible","getattribute","getbytextcontent"]
    private static let operate: Set<String> = ["click","dblclick","doubleclick","rightclick","press","presskey","keypress","type","typetext",
        "fill","inserttext","drag","draganddrop","scroll","scrollby","wheel","setvalue","performsecondaryaction","performaction","hover","move",
        "createbrowsertab","goto","navigate","back","forward","reload","selectoption","check","uncheck","keydown","keyup","mousedown","mouseup","down","up"]
    private static func jsAction(_ tokens:[Token], skyOnly:Bool=false) -> TeamHostAction? {
        var weak:TeamHostAction?
        for i in tokens.indices where i>=2 && i+1<tokens.count && tokens[i-1] == .mark(".") && tokens[i+1] == .mark("(") {
            guard case .word(let method)=tokens[i] else { continue }
            if skyOnly && tokens[i-2] != .word("sky") { continue }
            let m=method.replacingOccurrences(of:"_",with:"")
            if operate.contains(m) { return .operate }
            if observe.contains(m) { weak = .observe }
            else if weak == nil && ["evaluate","cdp","runaction"].contains(m) { weak = .access }
        }
        return weak
    }
    private static func ego(_ command:String) -> TeamHostAction? {
        let head=command.trimmingCharacters(in:.whitespacesAndNewlines)
        guard let space=head.firstIndex(where:{$0.isWhitespace}), URL(fileURLWithPath:String(head[..<space])).lastPathComponent == "ego-browser" else { return nil }
        let rest=head[space...].trimmingCharacters(in:.whitespacesAndNewlines)
        guard rest.hasPrefix("nodejs"), let tail=rest.dropFirst(6).first, tail.isWhitespace else { return nil }
        // Only inline nodejs programs: reading a shell script or an arbitrary file isn't evidence of UI access.
        if let firstLine=rest.firstIndex(of:"\n"), rest[..<firstLine].contains("<<") {
            let marker=rest[..<firstLine].components(separatedBy:"<<").last?.trimmingCharacters(in:CharacterSet(charactersIn:"-' \"\t")) ?? ""
            guard !marker.isEmpty else { return nil }
            let body=rest[rest.index(after:firstLine)...].components(separatedBy:"\n"+marker).first ?? ""
            return jsAction(lex(body))
        }
        return nil
    }
    static func classify(name:String,input:String) -> TeamHostAction? {
        let n=name.lowercased().replacingOccurrences(of:"__",with:".")
        guard n == "mcp.cua_repl.js" || n == "mcp.node_repl.js" || n=="functions.exec_command" || n=="exec_command" || n=="functions.exec" || n=="exec" else { return nil }
        let text=String(input.prefix(32_768))
        if n=="functions.exec" || n=="exec" {
            guard text.contains("ego-browser") || text.contains("cua_repl") || text.contains("sky.") else { return nil }
            let tokens=lex(text); var best:TeamHostAction?
            for i in tokens.indices where i+4<tokens.count && tokens[i] == .word("tools") && tokens[i+1] == .mark(".") && tokens[i+3] == .mark("(") && tokens[i+4] == .mark("{") {
                guard case .word(let callee)=tokens[i+2], ["exec_command","mcp__cua_repl__js","mcp__node_repl__js"].contains(callee) else { continue }
                let key=callee == "exec_command" ? "cmd":"code"; var j=i+5, depth=1
                while j<tokens.count && depth>0 {
                    if depth==1 && j+2<tokens.count && (tokens[j] == .word(key) || tokens[j] == .literal(key)) && tokens[j+1] == .mark(":"), case .literal(let raw)=tokens[j+2] {
                        let action=callee=="exec_command" ? ego(raw) : jsAction(lex(raw),skyOnly:callee=="mcp__node_repl__js")
                        if action == .operate { return action }; if let action { best=action }; break
                    }
                    if tokens[j] == .mark("{") { depth+=1 }; if tokens[j] == .mark("}") { depth-=1 }; j+=1
                }
            }
            return best
        }
        guard let data=try? JSONSerialization.jsonObject(with:Data(text.utf8)) as? [String:Any] else { return nil }
        if n.hasSuffix("exec_command") { return (data["cmd"] as? String).flatMap(ego) }
        guard let code=data["code"] as? String else { return nil }
        if n=="mcp.node_repl.js" && !code.contains("sky.") { return nil }
        return jsAction(lex(code),skyOnly:n=="mcp.node_repl.js")
    }
}

struct TeamHandSnapshot: Equatable {
    var action: TeamHostAction?
    var started=Date.distantPast
    var released: Date?
    var initialReach=0.0
    var deploymentDelay = 0.0
    var validThrough: Date?
    var wasFast=false
    var interrupted=false
    var count=0
    var routeID: String?
    static let idle=Self()
    static let lease:TimeInterval=120
    var end: Date { released?.addingTimeInterval(wasFast ? 1.08 : 0.62) ?? validThrough ?? started.addingTimeInterval(Self.lease) }
    var engaged: Bool { action != nil && released == nil }
    // Three short transmissions on contact and one on successful release; no free-running idle emitter.
    func contactJet(at now:Date) -> (progress:Double, fromScreen:Bool)? {
        guard let action, !interrupted, now < end, extensionAt(now,reduced:false)>0.87 else { return nil }
        let seated=started.addingTimeInterval(initialReach>0.87 ? 0:deploymentDelay + 0.24)
        let returning = released.map { now >= max($0,seated) } ?? false
        let origin = returning ? max(released!,seated) : seated
        let age = now.timeIntervalSince(origin), gap=0.14, count=returning ? 1:3
        guard age>=0, age<Double(count)*gap else {return nil}
        let phase=age.truncatingRemainder(dividingBy:gap)/0.105
        guard phase<1 else {return nil}
        return (phase, returning ? action != .observe : action == .observe)
    }
    var label: String {
        if action == nil { return "本机" }
        if interrupted { return "已收回" }
        switch action {
        case .observe: return released == nil ? "正在观察" : "观察结束"
        case .operate: return released == nil ? "正在操作" : "操作结束"
        default: return released == nil ? "界面接入" : "接入结束"
        }
    }
    func extensionAt(_ t:Date, reduced:Bool) -> Double {
        guard action != nil, t < end else { return 0 }
        func ease(_ x:Double)->Double { let u=min(1,max(0,x)); return u*u*(3-2*u) }
        if reduced { return released == nil || wasFast ? 1 : 0 }
        let travel = deploymentDelay > 0 ? 0.26 : 0.36
        let startReach=initialReach+(1-initialReach)*ease((t.timeIntervalSince(started) - deploymentDelay)/travel)
        guard let released else { return startReach }
        let age=t.timeIntervalSince(released)
        let hold=wasFast ? max(0.66, deploymentDelay + 0.28) : max(0.20, deploymentDelay + 0.25 - released.timeIntervalSince(started))
        return startReach*(1-ease((age-hold)/0.42))
    }
}

struct TeamHandTracker {
    private var seen: [String:Bool]?
    private var previous=TeamHandSnapshot.idle
    private var focusID:String?
    mutating func update(_ tools:[TeamToolActivity],now:Date,deployAfterJet:Bool = false,owner:(TeamToolActivity)->String?) -> TeamHandSnapshot {
        let calls=tools.filter { $0.hostAction != nil && $0.at <= now }
        let pending=calls.filter { $0.isPending && now.timeIntervalSince($0.at)<TeamHandSnapshot.lease }
        let returned=calls.filter { tool in
            guard let seen, seen[tool.id] != true, let end=tool.returnedAt else { return false }
            return tool.returned && end<=now && now.timeIntervalSince(end)<2
        }.max { ($0.returnedAt ?? $0.at) < ($1.returnedAt ?? $1.at) }
        defer { seen=Dictionary(uniqueKeysWithValues:calls.map { ($0.id,$0.returned || $0.executionEnded) }) }
        if let call=pending.max(by:{ a,b in
            (a.hostAction == .operate ? 1:0,a.at,a.id) < (b.hostAction == .operate ? 1:0,b.at,b.id)
        }) {
            let start = previous.engaged ? previous.started : now
            let reach = previous.engaged ? previous.initialReach : previous.extensionAt(now,reduced:false)
            let expires=pending.map { $0.at.addingTimeInterval(TeamHandSnapshot.lease) }.max()
            let delay = previous.engaged ? previous.deploymentDelay :
                (deployAfterJet && call.hostAction == .operate ? TeamDataPulse.hostDockDelay : 0)
            previous=TeamHandSnapshot(action:call.hostAction,started:start,released:nil,initialReach:reach,deploymentDelay:delay,validThrough:expires,count:pending.count,routeID:owner(call)); focusID=call.id
        } else if previous.engaged || returned != nil {
            let finished=returned ?? calls.first { $0.id == focusID }
            let fast = !previous.engaged
            previous=TeamHandSnapshot(action:finished?.hostAction ?? previous.action,started:fast ? now:previous.started,released:now,initialReach:fast ? previous.extensionAt(now,reduced:false) : previous.initialReach,
                deploymentDelay: fast && deployAfterJet && finished?.hostAction == .operate
                    ? TeamDataPulse.hostDockDelay : previous.deploymentDelay,wasFast:fast,
                interrupted:finished?.returned != true,count:0,routeID:finished.map(owner) ?? previous.routeID)
            focusID=nil
        } else if previous.end <= now { previous = .idle }
        return previous
    }
}
