import Foundation

enum TeamFlowStage: String, Sendable {
    case request, connected, toolCall, toolReturn, text, input, cache, completed, failed, streaming
}

enum TeamFlowLeg: CaseIterable, Sendable {
    case returnPipe, processing, output, receipt, cache

    var duration: Double {
        switch self {
        case .returnPipe: return 0.40
        case .processing: return 0.28
        case .output: return 0.44
        case .receipt, .cache: return 0.32
        }
    }
}

struct TeamDataPulse: Identifiable, Equatable, Sendable {
    var id = UUID().uuidString
    var stage: TeamFlowStage
    var threadID: String?
    var routeID: String?
    var toolKind: TeamActivityKind = .tool
    var amount: Int64 = 1
    var at: Date
    var sequence = 0
    var api: TeamAPIPath? = nil
    var writtenFiles: [String] = []
    var detail: String? = nil
    var hostAction: TeamHostAction? = nil

    static let jetLaunchDelay = 0.045
    static let collectorHitDelay = 0.245
    static let hostDockDelay = 0.380

    var granules: Int { min(16, max(4, Int(log2(Double(max(1, amount)))) + 2)) }
    var towardModel: Bool { stage == .request || stage == .toolReturn }
    // 轮盘只在有新的工具位置时转动；文本等回传也有射流，但不抢工具卡片的位置。
    var turnsWheel: Bool { api?.tool != true && (stage == .request || stage == .toolCall) }
    var startsAt: Date { at }
    var volleys: Int {
        switch stage {
        case .failed, .completed: return 1
        case .streaming: return 3
        case .connected, .input: return 2
        case .cache: return amount >= 512 ? 3 : 2
        case .text: return amount >= 512 ? 4 : (amount >= 32 ? 3 : 2)
        case .request, .toolCall, .toolReturn: return 3
        }
    }
    static let beat: Double = 0.155
    var legs: [TeamFlowLeg] {
        switch stage {
        case .request, .toolReturn, .toolCall: return [.returnPipe, .processing]
        case .text, .streaming: return [.returnPipe, .processing, .output]
        case .cache: return [.returnPipe, .processing, .cache]
        case .connected, .input, .completed, .failed: return [.returnPipe, .processing, .receipt]
        }
    }
    var duration: Double { legs.reduce(0) { $0 + $1.duration } }
    var finishesAt: Date { startsAt.addingTimeInterval(2.5) }
    // phase zero is the real handoff at the card; callers add the outward flight time where needed.
    func visitRelays(age:Double, _ visit:(TeamFlowLeg,Int,Double)->Void) {
        guard age >= 0 else { return }
        for volley in 0..<volleys {
            let wave = age - Double(volley) * Self.beat
            guard wave >= 0, wave < duration + 0.145 else { continue }
            var offset = 0.0
            for leg in legs {
                let local = wave - offset; offset += leg.duration
                if local >= 0, local < leg.duration + 0.145 { visit(leg,volley,local) }
            }
        }
    }

    var label: String {
        switch stage {
        case .request: return "请求"
        case .connected: return "通道接通"
        case .toolCall: return toolKind.label
        case .toolReturn: return toolKind.label + " 返回"
        case .text: return "+" + String(amount) + " B 文本"
        case .input: return "输入回执"
        case .cache: return "缓存回执"
        case .streaming: return "响应中"
        case .completed: return "响应完成"
        case .failed: return detail ?? "中断"
        }
    }
}

struct TeamWheelBeat {
    static func latest(_ pulses: [TeamDataPulse], after sequence: Int, now: Date) -> TeamDataPulse? {
        let recent = pulses.filter { pulse in
            let age = now.timeIntervalSince(pulse.at)
            return pulse.sequence > sequence && pulse.turnsWheel && age >= 0 && age < 0.9
        }
        guard let newest = recent.max(by: { ($0.at, $0.sequence) < ($1.at, $1.sequence) }) else { return nil }
        return recent.filter { $0.stage == .toolCall && newest.at.timeIntervalSince($0.at) <= 0.08 }
            .max(by: { ($0.at, $0.sequence) < ($1.at, $1.sequence) }) ?? newest
    }
}

struct TeamFlowBuffer {
    private var sequence = 0
    private(set) var packets: [TeamDataPulse] = []

    mutating func update(_ additions: [TeamDataPulse], now: Date) -> [TeamDataPulse] {
        packets.removeAll { $0.finishesAt < now }
        for var packet in additions {
            sequence += 1
            packet.sequence = sequence
            packets.append(packet)
        }
        if packets.count > 96 { packets.removeFirst(packets.count - 96) }
        return packets
    }
}

enum TeamActivityKind: String, CaseIterable, Sendable {
    case read, search, list, git, edit, write, command, tool, computer, web, output, route

    var label: String {
        switch self {
        case .read: return "READ"
        case .search: return "GREP"
        case .list: return "LS"
        case .git: return "GIT"
        case .edit: return "EDIT"
        case .write: return "WRITE"
        case .command: return "RUN"
        case .tool: return "TOOL"
        case .computer: return "APP"
        case .web: return "WEB"
        case .output: return "OUTPUT"
        case .route: return "ROUTE"
        }
    }

    var title: String {
        switch self {
        case .read: return "读取"
        case .search: return "搜索"
        case .list: return "目录"
        case .git: return "版本记录"
        case .edit: return "编辑"
        case .write: return "写入"
        case .command: return "命令"
        case .tool: return "工具"
        case .computer: return "电脑操作"
        case .web: return "网页"
        case .output: return "模型输出"
        case .route: return "路由连接"
        }
    }

}

struct TeamToolActivity: Identifiable, Equatable, Sendable {
    var id: String
    var threadID: String
    var kind: TeamActivityKind
    var name: String
    var targets: [String]
    var at: Date
    var returned = false
    var routeID: String? = nil
    var turnID: String? = nil
    var returnedAt: Date? = nil
    var executionEnded = false
    var hostAction: TeamHostAction? = nil
    var apiTargets: [String] = []
    var executionEndedAt: Date? = nil
    var writtenFiles: [String] = []
    var apiHTTP: Int? = nil
    var failure: String? = nil
    var isPending: Bool { !returned && !executionEnded }
    var apiPaths: [TeamAPIPath] {
        apiTargets.enumerated().map { TeamAPIPath(id: "tool:\(id):\($0.offset)", name: $0.element, tool: true) }
    }

    var status: String {
        if let failure { return failure }
        if returned { return "已返回" }
        return executionEnded ? "无工具回执" : "等待回执"
    }

    static func failureReason(payload: [String: Any], kind: TeamActivityKind, http: Int?) -> String? {
        if let http, !(200..<300).contains(http) { return "HTTP \(http)" }
        let output = payload["output"]
        let parts = output as? [[String: Any]] ?? []
        if payload["isError"] as? Bool == true || parts.contains(where: { $0["isError"] as? Bool == true }) ||
           (output as? [String: Any])?["isError"] as? Bool == true { return "工具失败" }
        guard kind == .command || kind == .git else { return nil }
        if let code = (payload["exit_code"] ?? (output as? [String: Any])?["exit_code"]) as? Int {
            return code == 0 ? nil : "退出码 \(code)"
        }
        let text = output as? String ?? parts.first?["text"] as? String ?? ""
        for line in text.prefix(768).split(whereSeparator: \.isNewline).prefix(5) {
            if line == "Output:" || line == "Final output:" { break }
            for prefix in ["Exit code: ", "Process exited with code "] where line.hasPrefix(prefix) {
                if let code = Int(line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)) {
                    return code == 0 ? nil : "退出码 \(code)"
                }
            }
        }
        return nil
    }

    // 按已记录工具类别估算短时工作强度。
    var workWeight: Double {
        if name.contains("spawn_agent") || name.contains("delegate") { return 5 }
        switch kind {
        case .edit, .write: return 3
        case .command: return 2
        default: return 1
        }
    }

    static func describe(name: String, input: String) -> (TeamActivityKind, [String]) {
        let detail = details(name:name,input:input)
        return (detail.0,detail.1)
    }

    static func confirmedWrites(name: String, output: Any?) -> [String] {
        guard name.split(separator: ".").last == "apply_patch" else { return [] }
        let contents = (output as? [[String: Any]]) ?? []
        guard !contents.contains(where: { $0["isError"] as? Bool == true }) else { return [] }
        let text = (output as? String) ?? contents.compactMap { $0["text"] as? String }.joined(separator: "\n")
        let lines = text.prefix(32_768).split(whereSeparator: \.isNewline)
        let success: Substring = "Success. Updated the following files:"
        let start: ArraySlice<Substring>
        if lines.first == success {
            start = lines.dropFirst()
        } else if lines.first == "Exit code: 0", let header = lines.firstIndex(of: success), header <= 4 {
            start = lines.dropFirst(header + 1)
        } else {
            return []
        }
        var files: [String] = []
        for line in start {
            guard ["A ", "M ", "D "].contains(where: { line.hasPrefix($0) }) else { break }
            guard !line.hasPrefix("D ") else { continue }
            let path = line.dropFirst(2).trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty else { continue }
            let file = URL(fileURLWithPath: path).lastPathComponent
            guard !file.isEmpty, !files.contains(file) else { continue }
            files.append(file)
            if files.count == 5 { break }
        }
        return files
    }

    static func details(name: String, input: String) -> (TeamActivityKind,[String],TeamHostAction?) {
        let text = String(input.prefix(32_768))
        if let action=TeamHostTools.classify(name:name,input:text) { return (.computer,[],action) }
        let lower = (name + " " + text).lowercased()
        var command = ""
        if let arguments = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] {
            command = (arguments["cmd"] ?? arguments["command"]) as? String ?? ""
        }
        if command.isEmpty, let match = text.range(of: #"(?:cmd|command)["']?\s*:\s*("(?:\\.|[^"\\])*"|'[^']*')"#, options: .regularExpression) {
            let field = String(text[match])
            if let colon = field.firstIndex(of: ":") {
                let literal = field[field.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                command = (try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: .fragmentsAllowed)) as? String
                    ?? String(literal.dropFirst().dropLast())
            }
        }
        let executablePath = command.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isWhitespace).first.map(String.init) ?? name
        let executable = executablePath.hasPrefix("/") ? URL(fileURLWithPath: executablePath).lastPathComponent : executablePath
        let kind: TeamActivityKind
        if lower.contains("apply_patch") || name.lowercased().contains("edit") { kind = .edit }
        else if name.lowercased().contains("write_file") || name.lowercased().contains("create_file") { kind = .write }
        else if lower.contains("web__run") || lower.contains("ego-browser") || name.lowercased().contains("search_query") { kind = .web }
        else if ["rg", "grep", "find"].contains(executable) || name.lowercased().contains("search") { kind = .search }
        else if ["ls", "tree"].contains(executable) || name.lowercased().contains("list_directory") { kind = .list }
        else if executable == "git" { kind = .git }
        else if ["cat", "sed", "head", "tail", "less"].contains(executable) || name.lowercased().contains("read") || name.hasSuffix("view_image") { kind = .read }
        else if !command.isEmpty || name.contains("exec_command") { kind = .command }
        else { kind = .tool }
        let pattern = #"[\p{L}\p{N}_./·-]+\.(?:swift|py|md|jsonl?|toml|txt|js|cjs|mjs|tsx?|jsx|html|css|rs|sh|png|wav|mp4|logicx)\b"#
        let expression = try! NSRegularExpression(pattern: pattern)
        let matches = expression.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var targets: [String] = []
        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let target = URL(fileURLWithPath: String(text[range])).lastPathComponent
            if !targets.contains(target) { targets.append(target) }
            if targets.count == 5 { break }
        }
        return (kind, targets, nil)
    }
}

// Only activity summaries, including recognized API names, leave the tool reader.
// Arguments, commands and tool results remain transient.
actor TeamActivityReader {
    private struct Cursor {
        var file: String
        var offset: UInt64
        var partial = Data()
        var skipping = false
        var receiptHeader: [String:Any]?
    }
    private var cursors: [String: Cursor] = [:]
    private var items: [TeamToolActivity] = []
    private(set) var outputs: [TeamOutputActivity] = []
    private let dates = ISO8601DateFormatter()
    private var turns: [String: String] = [:]

    init() { dates.formatOptions = [.withInternetDateTime, .withFractionalSeconds] }

    func poll(paths: [String: URL]) -> [TeamToolActivity] {
        cursors = cursors.filter { paths[$0.key] != nil }
        for (thread, file) in paths {
            if Task.isCancelled { return items }
            guard let reader = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? reader.close() }
            guard let end = try? reader.seekToEnd() else { continue }
            var cursor = cursors[thread] ?? Cursor(file: "", offset: 0)
            if cursor.file != file.path || cursor.offset > end {
                let offset = end > 524_288 ? end - 524_288 : 0
                cursor = Cursor(file: file.path, offset: offset)
                if offset > 0 {
                    try? reader.seek(toOffset: offset - 1)
                    if (try? reader.read(upToCount: 1)) != Data([10]) {
                        // The bootstrap begins inside a record. Discard its prefix.
                        cursor.skipping = true
                    }
                }
            }
            try? reader.seek(toOffset: cursor.offset)
            // Large screenshot receipts often exceed the initial tail window. Never seek past
            // the header of a newly appended record: keep its call ID, discard the image body.
            for _ in 0..<4 where cursor.offset<end {
                guard let data=try? reader.read(upToCount:262_144),!data.isEmpty else { break }
                cursor.offset+=UInt64(data.count)
                var start=data.startIndex
                while start<data.endIndex {
                    let newline=data[start...].firstIndex(of:10)
                    let part=data[start..<(newline ?? data.endIndex)]
                    if !cursor.skipping {
                        let length=cursor.partial.count+part.count
                        if length>65_536 {
                            var head=Data(cursor.partial.prefix(4096))
                            head.append(contentsOf:part.prefix(4096-head.count))
                            cursor.receiptHeader=Self.outputHeader(head)
                            if cursor.receiptHeader != nil || length>1_048_576 { cursor.skipping=true;cursor.partial.removeAll(keepingCapacity:false) }
                        }
                        if !cursor.skipping { cursor.partial.append(contentsOf:part) }
                    }
                    if let newline {
                        if let h=cursor.receiptHeader { consume(h,thread:thread) }
                        else if !cursor.skipping,!cursor.partial.isEmpty,let r=try? JSONSerialization.jsonObject(with:cursor.partial) as? [String:Any] { consume(r,thread:thread) }
                        cursor.skipping=false;cursor.receiptHeader=nil;cursor.partial.removeAll(keepingCapacity:false)
                        start=data.index(after:newline)
                    } else { break }
                }
            }
            cursors[thread] = cursor
        }
        items.sort { $0.at != $1.at ? $0.at > $1.at : $0.id < $1.id }
        items = Array(items.prefix(160))
        outputs.sort { $0.at < $1.at }
        outputs = Array(outputs.suffix(16))
        return items
    }

    private static func outputHeader(_ bytes:Data) -> [String:Any]? {
        let text=String(decoding:bytes,as:UTF8.self)
        guard let end=text.range(of:#""output"\s*:"# ,options:.regularExpression),
              var record=try? JSONSerialization.jsonObject(with:Data((String(text[..<end.upperBound])+"null}}").utf8)) as? [String:Any],
              record["type"] as? String=="response_item",var p=record["payload"] as? [String:Any],
              ["function_call_output","custom_tool_call_output"].contains(p["type"] as? String ?? ""), p["call_id"] as? String != nil else { return nil }
        if let http = TeamExternalAPITools.juapiHTTP(in: String(text[end.upperBound...]).replacingOccurrences(of: #"\""#, with: "\"")) {
            p["_teamJuAPIHTTP"] = http
            record["payload"] = p
        }
        return record
    }

    private func consume(_ record: [String: Any], thread: String) {
        guard let payload = record["payload"] as? [String: Any] else { return }
        let timestamp = record["timestamp"] as? String ?? ""
        if let turn = payload["turn_id"] as? String,
           record["type"] as? String == "turn_context" || payload["type"] as? String == "task_started" {
            turns[thread] = turn
        }
        if record["type"] as? String == "event_msg",
           ["task_complete", "task_failed", "turn_aborted"].contains(payload["type"] as? String ?? "") {
            let turn = payload["turn_id"] as? String ?? turns[thread]
            let endedAt = dates.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp) ?? Date()
            for index in items.indices where items[index].threadID == thread && (turn == nil || items[index].turnID == turn) && items[index].isPending {
                items[index].executionEnded = true
                items[index].executionEndedAt = endedAt
            }
        }
        guard record["type"] as? String == "response_item", let type = payload["type"] as? String else { return }
        let at = dates.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp) ?? Date()
        if type == "message", payload["role"] as? String == "assistant" {
            let text = (payload["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            guard !text.isEmpty, !outputs.contains(where: { $0.threadID == thread && $0.at == at && $0.text == String(text.suffix(8192)) }) else { return }
            outputs.append(TeamOutputActivity(id: UUID().uuidString, threadID: thread, text: String(text.suffix(8192)), at: at, live: false, bytesReceived: text.utf8.count))
            return
        }
        guard
              let call = (payload["call_id"] ?? payload["id"]) as? String else { return }
        let id = thread + ":" + call
        if ["function_call_output", "custom_tool_call_output"].contains(type) {
            if let index = items.firstIndex(where: { $0.id == id }) {
                items[index].returned = true
                items[index].returnedAt = at
                if TeamExternalAPITools.isTeamJuAPIRequest(items[index].name) {
                    let texts = (payload["output"] as? [[String: Any]])?.prefix(4).compactMap { $0["text"] as? String } ?? []
                    let head = ([payload["output"] as? String].compactMap { $0 } + texts).map { $0.prefix(512) }.joined(separator: "\n")
                    if let http = (payload["_teamJuAPIHTTP"] as? Int) ?? TeamExternalAPITools.juapiHTTP(in: head) {
                        items[index].apiHTTP = http
                        items[index].apiTargets = ["JuAPI"]
                    }
                }
                items[index].failure = TeamToolActivity.failureReason(payload: payload, kind: items[index].kind, http: items[index].apiHTTP)
                if items[index].failure == nil {
                    items[index].writtenFiles = TeamToolActivity.confirmedWrites(name: items[index].name, output: payload["output"])
                }
            }
        } else if ["function_call", "custom_tool_call"].contains(type),
                  !items.contains(where: { $0.id == id }), let name = payload["name"] as? String {
            let input = (payload["arguments"] ?? payload["input"]) as? String ?? ""
            let qualified = (payload["namespace"] as? String).map { $0 + "." + name } ?? name
            let (kind, targets, action) = TeamToolActivity.details(name: qualified, input: input)
            items.append(TeamToolActivity(id: id, threadID: thread, kind: kind, name: qualified, targets: targets, at: at,
                routeID: payload["request_id"] as? String, turnID: turns[thread], hostAction: action,
                apiTargets: TeamExternalAPITools.targets(name: qualified, input: input)))
        }
    }
}

struct TeamWheelGeometry {
    // 参考帧的 29 个扇区决定可见曲率。工具类别仍按实际事件排列。
    static let slotAngle = 360.0 / 29
    let size: CGSize
    var routeWidth: CGFloat { min(320, max(180, size.width * 0.36)) }
    var wheelWidth: CGFloat { max(100, size.width - routeWidth) }
    var cardWidth: CGFloat { min(wheelWidth * 0.53, min(348, max(155, size.height * 0.34 + 47))) }
    var radius: CGFloat { max(285, max(cardWidth * 1.55, size.height * 1.34 - cardWidth / 2)) }
    var center: CGPoint {
        CGPoint(x: min(94, wheelWidth * 0.105) + cardWidth / 2 - radius, y: size.height * 0.5)
    }
    var halfSlot: Double { (Self.slotAngle / 2 - 0.21) * .pi / 180 }
    var cardSize: CGSize { CGSize(width: cardWidth, height: 2 * (radius + cardWidth / 2) * sin(halfSlot)) }
    var typeHeight: CGFloat { 2 * (radius - cardWidth / 2 + 6) * sin(halfSlot) - 3 }
    var rulerWidth: CGFloat { min(38, max(19, wheelWidth * 0.056)) }
    var emitterRadius: CGFloat { radius + cardWidth / 2 + rulerWidth + 4 }
    var receiverRadius: CGFloat { max(620, size.height * 2.85) }
    var receiverCenter: CGPoint { CGPoint(x: wheelWidth - max(13, wheelWidth * 0.052) - receiverRadius, y: center.y) }
    func arcPoint(y: CGFloat, receiver: Bool) -> CGPoint {
        let origin = receiver ? receiverCenter : center
        let r = receiver ? receiverRadius : emitterRadius
        let dy = y - origin.y
        return CGPoint(x: origin.x + sqrt(max(0, r * r - dy * dy)), y: y)
    }
    var routeX: CGFloat { size.width - routeWidth / 2 }
    func point(_ degrees: Double, radius: CGFloat? = nil) -> CGPoint {
        let radians = degrees * .pi / 180
        let r = radius ?? self.radius
        return CGPoint(x: center.x + r * cos(radians), y: center.y + r * sin(radians))
    }
    static func nextAngle(current: Double, kind: TeamActivityKind) -> Double {
        let cycle = Double(TeamActivityKind.allCases.count) * slotAngle
        let target = Double(TeamActivityKind.allCases.firstIndex(of: kind)!) * slotAngle
        var difference = (target - current).truncatingRemainder(dividingBy: cycle)
        if difference > cycle / 2 { difference -= cycle }
        if difference < -cycle / 2 { difference += cycle }
        return current + difference
    }
}
