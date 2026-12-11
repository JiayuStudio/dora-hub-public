import Foundation

import SwiftUI

struct ReviewModelRow: Codable, Identifiable, Hashable {
    let provider: String, id: String, vendor: String, family: String, efforts: [String], billing: String, tools: String
    let name: String?, channelName: String?
    var reference: String { provider + "/" + id }
}
struct ReviewTaskRow: Decodable, Identifiable {
    let id: String, title: String, state: String, stage: String, sim: Bool, level: Int
}

let reviewStates = ["draft":"待开始","ready":"已排队","running":"调用中","paused":"已暂停","blocked":"已阻断","uncertain":"回执未定","fused":"已熔断","complete":"已通过","approval":"待授权","final_approval":"待最终授权"]
func reviewValue(_ value: Any?) -> String {
    if let s=value as? String { return s }
    if let n=value as? NSNumber { return n.stringValue }
    return "未知"
}
func reviewDecode<T:Decodable>(_ type:T.Type, _ value:Any?) -> T? {
    guard let value, JSONSerialization.isValidJSONObject(value), let data=try? JSONSerialization.data(withJSONObject:value) else { return nil }
    return try? JSONDecoder().decode(type,from:data)
}
func prettyReview(_ value:Any) -> String {
    guard JSONSerialization.isValidJSONObject(value), let data=try? JSONSerialization.data(withJSONObject:value,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) else { return "" }
    return String(decoding:data,as:UTF8.self)
}

@MainActor final class ReviewDesk: ObservableObject {
    @Published var rows=[ReviewTaskRow]()
    @Published var models=[ReviewModelRow]()
    @Published var versions=[ReviewJSON]()
    @Published var config:ReviewConfiguration?
    @Published var configRevision=""
    @Published var selected:String? {
        didSet { if selected != oldValue { detail = [:]; selectionRequest = UUID() } }
    }
    @Published private(set) var pinnedTask: String?
    private var chosenWhileLive = false
    private var selectionRequest = UUID()
    @Published var detail=ReviewJSON()
    @Published var error=""
    @Published var registryErrors=""
    @Published var busy=false
    @Published var compact=false
    @Published var pinned=UserDefaults.standard.bool(forKey:"TeamReviewPinned")
    private var monitor:Task<Void,Never>?
    private var cursor = -1

    nonisolated static func request(_ op:String,_ args:ReviewJSON=[:]) throws -> Any {
        let root = AppPaths().root
        return try ReviewRPC.call(op, args, root: root,
                                  reviewHome: ProcessInfo.processInfo.environment["TEAM_REVIEW_HOME"])
    }

    func observe() {
        guard monitor==nil else {return}
        monitor=Task { [weak self] in
            await self?.reload()
            while !Task.isCancelled {
                guard let self else {return}
                let last=self.cursor
                let changed=try? await Task.detached { try Self.request("watch",["after":last]) as? ReviewJSON }.value
                if Task.isCancelled {return}
                if let next=changed?["cursor"] as? Int, next != self.cursor {await self.reload()}
                if changed==nil {try? await Task.sleep(nanoseconds:2_000_000_000)}
            }
        }
    }
    func stop() {monitor?.cancel();monitor=nil}
    func reload() async {
        do {
            let obj=try await Task.detached {try Self.request("dashboard") as? ReviewJSON}.value ?? [:]
            rows=reviewDecode([ReviewTaskRow].self,obj["tasks"]) ?? []
            let registry=obj["registry"] as? ReviewJSON
            models=reviewDecode([ReviewModelRow].self,registry?["models"]) ?? []
            registryErrors=(registry?["errors"] as? [String:String] ?? [:]).sorted{$0.key<$1.key}.map{"\($0.key)  \($0.value)"}.joined(separator:"\n")
            config=reviewDecode(ReviewConfiguration.self,obj["config"]);configRevision=obj["configRevision"] as? String ?? ""
            versions=obj["versions"] as? [ReviewJSON] ?? [];cursor=obj["cursor"] as? Int ?? -1
            await followSelection()
        } catch {self.error=error.localizedDescription}
    }
    private func followSelection() async {
        if let pinnedTask, !rows.contains(where: {
            $0.id == pinnedTask && (!chosenWhileLive || ReviewActivitySelection.live($0.state))
        }) {
            self.pinnedTask = nil
            chosenWhileLive = false
        }
        let active = rows.filter { ReviewActivitySelection.live($0.state) }
        selected = pinnedTask ?? active.first { $0.id == selected }?.id ?? active.first?.id
        if let id = selected { await loadDetail(id) }
    }

    func select(_ id:String) async {
        pinnedTask = id.isEmpty ? nil : id
        chosenWhileLive = rows.first { $0.id == id }.map { ReviewActivitySelection.live($0.state) } ?? false
        await followSelection()
    }

    private func loadDetail(_ id: String) async {
        let ticket = UUID()
        selectionRequest = ticket
        do {
            let value=try await Task.detached {try Self.request("status",["id":id]) as? ReviewJSON}.value ?? [:]
            guard selectionRequest == ticket else { return }
            guard value["id"] as? String == id else { throw ReviewClientError.failure("审核详情与所选任务不匹配") }
            detail=value
        } catch {
            guard selectionRequest == ticket else { return }
            detail=[:];self.error=error.localizedDescription
        }
    }
    func perform(_ op:String,_ args:ReviewJSON=[:],completion:((Any)->Void)?=nil) {
        guard !busy else {return};busy=true;error=""
        Task {
            defer { busy = false }
            do {
                let result=try await Task.detached {try Self.request(op,args)}.value
                if op=="create",let id=(result as? ReviewJSON)?["id"] as? String {pinnedTask=id;chosenWhileLive=false;selected=id}
                await reload()
                if let target = args["id"] as? String, target != selected { return }
                completion?(result)
            } catch {self.error=error.localizedDescription}
        }
    }
    func control(_ action:String,_ args:ReviewJSON=[:]) {
        guard let selected, detail["id"] as? String == selected else {return}
        perform("control",args.merging(["action":action,"id":selected]){_,v in v})
    }
}

