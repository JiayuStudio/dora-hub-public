import CryptoKit
import Foundation

struct SignalAutomaticReview {
    let key: String
    let conversation: String?
    let turn: String?
    let profile: ReviewModelProfile
    let worker: ReviewResolvedRole
    let generator: String
    let route: String
    let root: URL
    let journal: RouteJournal
    let canAudit: Bool
    var goal: String
    var requestedEffort: String?

    func workerRequest(_ original: ReviewJSON) -> ReviewJSON {
        var request = original
        guard let slot = profile.config.roles["L2"] else { return request }
        let efforts = ReviewReasoningChoices(worker.efforts).capped(at: slot.ceiling)
        var controls = request["reasoning"] as? ReviewJSON ?? [:]
        let preferred = controls["effort"] as? String ?? (slot.reasoning == "fixed" ? slot.fixed : "medium")
        if let resolved = ReviewReasoningChoices(efforts).capped(at: preferred).last ?? efforts.first {
            controls["effort"] = resolved
        } else {
            controls.removeValue(forKey: "effort")
        }
        request["reasoning"] = controls.isEmpty ? nil : controls
        return request
    }

    func reviewed(_ response: ReviewJSON, open: () -> Bool) -> ReviewJSON {
        guard canAudit, let conversation, let turn, let answer = Self.finalText(response), open() else { return response }
        var event = RouteEvent(requestedModel: profile.id, model: profile.name, provider: "SIGNAL 审核",
                               destination: "review", operation: "自动审核", phase: "connecting", reason: "等待审核结论")
        event.taskID = conversation
        event.turnID = turn
        event.taskLabel = "自动审核"
        journal.record(event)
        defer { journal.record(event) }
        do {
            guard answer.utf8.count <= 24_000 else { throw ReviewClientError.failure("成稿超过自动审核窗口") }
            let request: ReviewJSON = [
                "text": goal, "answer": answer, "key": key, "conversation": conversation,
                "profile": profile.revision, "id": profile.id, "repair": true,
                "generators": [["provider": generator, "model": generator == "gguf" ? route : worker.id]],
                "worker": ["provider": worker.provider, "id": worker.id],
                "effort": requestedEffort.map { $0 as Any } ?? NSNull()
            ]
            let result = try ReviewRPC.call("signalReviewAutomatic", request, root: root) as? ReviewJSON
            guard let id = result?["id"] as? String else { throw ReviewClientError.failure("审核服务未接受任务") }
            let deadline = Date().addingTimeInterval(180)
            while open(), Date() < deadline {
                let receipt = try ReviewRPC.call("signalReviewResult", ["id": id, "conversation": conversation, "wait": 5],
                                                 root: root, connectedOnly: true) as? ReviewJSON
                guard let state = receipt?["state"] as? String else { break }
                if ["running", "ready"].contains(state) { continue }
                guard state == "complete" else {
                    throw ReviewClientError.failure(receipt?["error"] as? String ?? "审核未通过")
                }
                event.phase = "completed"
                event.reason = "自动审核通过"
                if let revised = receipt?["answer"] as? String, !revised.isEmpty {
                    return Self.replacingFinal(in: response, with: revised)
                }
                return response
            }
            throw ReviewClientError.failure("审核等待结束，本轮保留原答复")
        } catch {
            event.phase = "failed"
            event.reason = (error as? ReviewClientError)?.localizedDescription ?? "自动审核未通过"
            return response
        }
    }

    static func finalIndexes(_ items: [ReviewJSON]) -> [Int] {
        let messages = items.indices.filter { items[$0]["type"] as? String == "message" && items[$0]["role"] as? String == "assistant" }
        let finals = messages.filter { items[$0]["phase"] as? String == "final_answer" }
        return finals.isEmpty ? messages.filter { items[$0]["phase"] == nil || items[$0]["phase"] is NSNull } : finals
    }

    static func replacingFinal(in response: ReviewJSON, with revised: String) -> ReviewJSON {
        var result = response
        guard var items = response["output"] as? [ReviewJSON] else { return result }
        var text = revised
        for index in finalIndexes(items) {
            guard var parts = items[index]["content"] as? [ReviewJSON] else { continue }
            for part in parts.indices where parts[part]["type"] as? String == "output_text" {
                parts[part]["text"] = text
                parts[part]["annotations"] = []
                parts[part]["logprobs"] = nil
                text = ""
            }
            items[index]["content"] = parts
        }
        result["output"] = items
        return result
    }

    static func finalText(_ response: ReviewJSON) -> String? {
        guard response["status"] as? String == "completed", let items = response["output"] as? [ReviewJSON],
              !items.contains(where: {
                  let kind = $0["type"] as? String ?? ""
                  return ["function_call", "custom_tool_call", "tool_search_call", "mcp_approval_request"].contains(kind)
              }) else { return nil }
        let parts = finalIndexes(items).flatMap { items[$0]["content"] as? [ReviewJSON] ?? [] }
        guard !parts.contains(where: { $0["type"] as? String == "refusal" }) else { return nil }
        let text = parts.filter { $0["type"] as? String == "output_text" }
            .compactMap { $0["text"] as? String }.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }


}

// 同一个 Codex 回合的工具续接共用首个工作线路。过期回合只保留有限数量。
final class SignalReviewTurns: @unchecked Sendable {
    private var entries: [String: (Date, SignalAutomaticReview)] = [:]
    private let lock = NSLock()

    func choose(profile: ReviewModelProfile, body: ReviewJSON, suffix: String, headers: [String: String],
                conversation: String?, root: URL, journal: RouteJournal, offline: Bool,
                policy: BridgePolicy, home: URL, currentAccount: String?) throws -> SignalAutomaticReview {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        entries = entries.filter { now.timeIntervalSince($0.value.0) < 7_200 }
        let verified = conversation.flatMap { UUID(uuidString: $0)?.uuidString.lowercased() }
        let turn = requestTurn(body, headers: headers).flatMap { $0.isEmpty || $0.utf8.count > 128 ? nil : $0 }
        let key = ([verified, turn].compactMap { $0 } + (profile.id == ReviewModelProfile.modelID ? [] : [profile.id])).joined(separator: "\n")
        let scoped = verified != nil && turn != nil && !BridgeOperation(suffix: suffix, body: body).compaction
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        if scoped, let saved = entries[hash]?.1 {
            guard saved.profile.mode == profile.mode,
                  saved.generator == "gguf" || (policy.enabled(.network) && profile.policy?.network.cloud == true) else {
                throw AppFailure(message: "运行模式已变化，请重新发送本轮。")
            }
            return saved
        }
        let cloud = !offline && policy.enabled(.network) && profile.policy?.network.cloud == true
        let steps = cloud ? TeamAPIProvider.providers(root).filter { $0.stepPlan(root) } : []
        let candidates = (profile.resolved["L2"] ?? []) + (profile.resolved["L2B"] ?? [])
        for worker in candidates {
            let selection: (route: String, source: String)?
            switch (worker.provider, worker.billing) {
            case ("gguf", "local"):
                let id = SignalLocalCatalog.prefix + worker.family
                let entries = SignalLocalCatalog.entries(root: root, template: nil)
                selection = entries.contains { $0["slug"] as? String == id } ? (id, "gguf") : nil
            case ("step-plan", "subscription") where cloud && policy.enabled(.api):
                selection = steps.count == 1 && steps[0].entries(root).contains { $0.id == worker.id }
                    ? (steps[0].route(worker.id), "step-plan") : nil
            case ("codex-subscription", "subscription") where cloud && policy.enabled(.official):
                let pin = ReviewSubscriptionModel(worker.id)
                selection = pin.map { model in
                    ("official/" + model.account + "/" + model.slug, "codex-subscription")
                }
                if let pin, !mainOfficialModels(home, root: root, account: pin.account).contains(where: { $0["slug"] as? String == pin.slug }) { continue }
            case ("codex", "subscription") where cloud && policy.enabled(.official):
                selection = mainOfficialModels(home, root: root, account: currentAccount)
                    .contains { $0["slug"] as? String == worker.id } ? (worker.id, "codex") : nil
            case (_, "custom") where cloud && policy.enabled(.api):
                if let provider = TeamAPIProvider(rawValue: worker.provider),
                   SignalCustomReviewWorker.matches(worker, root: root) {
                    selection = (provider.route(worker.id), worker.provider)
                } else {
                    selection = nil
                }
            default:
                selection = nil
            }
            guard let selection else { continue }
            let value = SignalAutomaticReview(key: hash, conversation: verified, turn: turn, profile: profile,
                                              worker: worker, generator: selection.source, route: selection.route,
                                              root: root, journal: journal,
                                              canAudit: scoped && profile.level < 4 && requestParent(body, headers: headers) == nil,
                                              goal: Self.goal(body))
            if scoped {
                if entries.count >= 256, let oldest = entries.min(by: { $0.value.0 < $1.value.0 }) {
                    entries.removeValue(forKey: oldest.key)
                }
                entries[hash] = (now, value)
            }
            return value
        }
        throw AppFailure(message: "组合模型没有可直接使用的工作线路。请在 Token·Bridge 选择可用的工作模型。")
    }

    private static func goal(_ body: ReviewJSON) -> String {
        let current = latestTaskText(body).trimmingCharacters(in: .whitespacesAndNewlines)
        let check = "核查成稿是否符合本轮目标、逻辑是否自洽及是否夸大可证实的完成情况。未经提供的事实标明无法核实。"
        guard !current.isEmpty else { return check }
        return check + "\n本轮目标：\n" + String(decoding: current.utf8.prefix(4096), as: UTF8.self)
    }
}

// 保持工具、推理和评论即时输出。仅从第一条候选成稿起保留尾部，
// 通过后用同一响应 ID、项目 ID 和事件序号发回被审核的内容。
struct SignalReviewReply {
    private var frame = Data(), tail = Data()
    private var held = false, bypass = false
    private static let limit = 2 * 1024 * 1024
    private static let blank = Data("\n\n".utf8)
    private static let crlf = Data("\r\n\r\n".utf8)

    mutating func receive(_ input: Data, review: (ReviewJSON) -> ReviewJSON) -> Data {
        guard !bypass else { return input }
        frame.append(input)
        var result = Data()
        while let end = Self.boundary(frame) {
            let block = Data(frame[..<end.upperBound])
            frame.removeSubrange(..<end.upperBound)
            let object = Self.event(block)
            let type = object?["type"] as? String
            if !held, type == "response.output_item.added", let item = object?["item"] as? ReviewJSON,
               !SignalAutomaticReview.finalIndexes([item]).isEmpty { held = true }
            if held {
                tail.append(block)
            } else {
                result.append(block)
            }
            if type == "response.completed" || type == "response.incomplete" || type == "response.failed" {
                if held, type == "response.completed", let original = object?["response"] as? ReviewJSON {
                    let revised = review(original)
                    if SignalAutomaticReview.finalText(original) != SignalAutomaticReview.finalText(revised) {
                        tail = Self.replace(tail, envelope: revised) ?? tail
                    }
                }
                result.append(finish())
                bypass = true
                return result
            }
            if tail.count + frame.count > Self.limit { break }
        }
        if tail.count + frame.count > Self.limit {
            result.append(finish())
            bypass = true
        }
        return result
    }

    mutating func finish() -> Data {
        let result = tail + frame
        tail.removeAll()
        frame.removeAll()
        return result
    }

    private static func boundary(_ data: Data) -> Range<Data.Index>? {
        [data.range(of: blank), data.range(of: crlf)].compactMap { $0 }.min { $0.lowerBound < $1.lowerBound }
    }

    private static func event(_ block: Data) -> ReviewJSON? {
        let prefix = Data("data:".utf8)
        let lines = block.split(separator: 10)
        guard let line = lines.first(where: { $0.starts(with: prefix) }) else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(prefix.count)))) as? ReviewJSON
    }

    private static func replace(_ raw: Data, envelope: ReviewJSON) -> Data? {
        guard let items = envelope["output"] as? [ReviewJSON] else { return nil }
        let targets = Set(SignalAutomaticReview.finalIndexes(items))
        var added = Set<Int>(), sent = Set<String>(), bytes = raw, result = Data()
        while let end = boundary(bytes) {
            let block = Data(bytes[..<end.upperBound])
            bytes.removeSubrange(..<end.upperBound)
            guard var obj = event(block), let type = obj["type"] as? String else { result.append(block); continue }
            if type == "response.completed" {
                obj["response"] = envelope
            } else if let index = obj["output_index"] as? Int, targets.contains(index) {
                if type == "response.output_item.added" { added.insert(index); result.append(block); continue }
                if type == "response.output_item.done" { obj["item"] = items[index] }
                else if let parts = items[index]["content"] as? [ReviewJSON], let part = obj["content_index"] as? Int,
                        parts.indices.contains(part), parts[part]["type"] as? String == "output_text" {
                    let text = parts[part]["text"] as? String ?? ""
                    switch type {
                    case "response.output_text.delta":
                        obj["delta"] = sent.insert("\(index)/\(part)").inserted ? text : ""
                        obj["logprobs"] = nil
                    case "response.output_text.done": obj["text"] = text; obj["logprobs"] = nil
                    case "response.content_part.done": obj["part"] = parts[part]
                    case "response.output_text.annotation.added": continue
                    default: result.append(block); continue
                    }
                } else { result.append(block); continue }
            } else { result.append(block); continue }
            guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
            result.append(Data("event: \(type)\ndata: ".utf8))
            result.append(data); result.append(blank)
        }
        guard added == targets else { return nil }
        return result + bytes
    }
}
