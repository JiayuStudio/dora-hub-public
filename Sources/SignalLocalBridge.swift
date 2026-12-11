import Foundation
import Network

enum SignalLocalBridge {
    static func handle(_ connection: NWConnection, original: ReviewJSON, suffix: String,
                       headers: [String: String] = [:], conversation: String?, bridge: Bridge, audit: SignalAutomaticReview? = nil, memory: SignalMemoryTurn? = nil, context: String? = nil) {
        DispatchQueue.global(qos: .utility).async {
            let model = original["model"] as? String ?? ""
            let operation = BridgeOperation(suffix: suffix, body: original)
            let root = bridge.libraryRoot
            var event = RouteEvent(requestedModel: model, model: model, provider: "本机 GGUF",
                                   destination: "local", operation: operation.label,
                                   phase: "connecting", reason: "本机 Unix 套接字")
            event.taskID = conversation
            event.turnID = requestTurn(original, headers: headers)
            bridge.journal.record(event)

            var job: String?
            var requestID: String?
            var usage: ReviewJSON?
            var status = "failed"
            var streaming = false
            var translator: ChatResponseStream?
            let audit = operation.compaction || audit?.canAudit != true ? nil : audit
            var gate = SignalReviewReply()
            var displayed: ReviewJSON?
            func review(_ response: ReviewJSON) -> ReviewJSON {
                guard let audit, SignalAutomaticReview.finalText(response) != nil else { return response }
                let heartbeat = streaming ? reviewHeartbeat(connection) : nil
                defer { heartbeat?.cancel() }
                let result = audit.reviewed(response) { reviewConnectionOpen(connection) }
                displayed = result
                return result
            }
            defer {
                if let job { _ = try? ReviewRPC.call("signalCodexLocal", ["action": "cancel", "id": job], root: root) }
                if let requestID {
                    let paths = AppPaths(root: root.appendingPathComponent("local-usage"))
                    UsageRecorder(paths: paths, model: model).record(
                        usage: translator?.usage ?? usage, conversation: conversation, status: status, requestID: requestID
                    )
                }
            }

            do {
                guard headers["x-codex-guardian"] == nil else {
                    throw AppFailure(message: "官方安全审核需使用官方线路。")
                }
                let home = bridge.authFile?.deletingLastPathComponent() ?? root
                let prepared = try makeRequest(original, operation: operation, conversation: conversation, root: root, home: home)
                let body = memory?.injecting(context, into: prepared) ?? prepared
                let (chat, mapping) = try chatRequest(body, acceptsVideo: false, acceptsOriginalImageDetail: false)
                let start = try rpc(["action": "start", "model": model, "chat": chat], root: root)
                guard let id = start["id"] as? String else { throw AppFailure(message: "本机服务未返回推理标识。") }
                job = id
                requestID = id

                if chat["stream"] as? Bool == true {
                    translator = ChatResponseStream(model: model, mapping: mapping, validateToolArguments: true)
                    try send(connection, Data(("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" +
                        "Transfer-Encoding: chunked\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n").utf8))
                    streaming = true
                }
                event.phase = "streaming"
                bridge.journal.record(event)

                var receipt: ReviewJSON
                repeat {
                    try ensureOpen(connection)
                    receipt = try rpc(["action": "poll", "id": id], root: root)
                    if receipt["done"] as? Bool == true { job = nil }
                    if let translator {
                        let lines = receipt["events"] as? [String] ?? []
                        let bytes = try translator.receive(Data(lines.joined().utf8))
                        if !bytes.isEmpty {
                            let ready = audit == nil ? bytes : gate.receive(bytes, review: review)
                            try chunk(connection, ready)
                        } else if receipt["done"] as? Bool != true {
                            try chunk(connection, Data(": local inference\n\n".utf8))
                        }
                    }
                    if let reason = receipt["error"] as? String { throw AppFailure(message: reason) }
                } while receipt["done"] as? Bool != true

                let incomplete: Bool
                if let translator {
                    guard translator.finished else { throw AppFailure(message: "本机回答流缺少结束回执。") }
                    event.tokens = translator.usage.flatMap(TokenUsage.init)
                    incomplete = translator.finishReason == "length"
                    if audit != nil { try chunk(connection, gate.finish()) }
                    try send(connection, Data("0\r\n\r\n".utf8))
                    connection.cancel()
                    if !incomplete {
                        memory?.deliveredResponse(
                            displayed ?? translator.envelope(status: "completed", output: translator.output))
                    }
                } else {
                    guard let raw = receipt["result"] as? ReviewJSON else {
                        throw AppFailure(message: "本机服务未返回回答。")
                    }
                    usage = raw["usage"] as? ReviewJSON
                    var response = try responsesObject(raw, model: model, mapping: mapping, validateToolArguments: true)
                    event.tokens = (response["usage"] as? ReviewJSON).flatMap(TokenUsage.init)
                    incomplete = response["status"] as? String == "incomplete"
                    if operation.compaction {
                        response = try compacted(response, operation: operation, conversation: conversation, root: root)
                    }
                    response = review(response)
                    let sse = operation == .compactV2 && original["stream"] as? Bool == true
                    let bytes = sse ? try responseEvents(response) : try JSONSerialization.data(withJSONObject: response)
                    bridge.reply(connection, code: 200, content: bytes, sse: sse)
                    if !incomplete { memory?.deliveredResponse(response) }
                }
                event.phase = incomplete ? "interrupted" : "completed"
                status = event.phase
                event.reason = incomplete ? "本机生成达到本轮输出上限" : "本机模型回执"
                event.http = 200
                bridge.journal.record(event)
            } catch {
                let message = (error as? AppFailure)?.message ??
                    (error as? ReviewClientError)?.localizedDescription ??
                    (error is ChatToolArgumentError ? "本机模型未返回完整的工具参数，本批工具未提交。" : "本机推理未完成。")
                event.phase = "failed"
                event.reason = "本机模型请求未完成"
                event.http = streaming ? 200 : 422
                bridge.journal.record(event)
                if streaming, let translator, !translator.finished {
                    var response = translator.envelope(status: "failed", output: translator.output)
                    response["error"] = ["code": "local_model_error", "message": message]
                    if let terminal = try? translator.emit("response.failed", ["response": response]) {
                        try? chunk(connection, terminal)
                        try? send(connection, Data("0\r\n\r\n".utf8))
                    }
                    connection.cancel()
                } else if !streaming {
                    let bytes = (try? JSONSerialization.data(withJSONObject: [
                        "error": ["type": "local_model_error", "message": message],
                    ])) ?? Data()
                    bridge.reply(connection, code: 422, content: bytes)
                }
            }
        }
    }

    private static func makeRequest(_ original: ReviewJSON, operation: BridgeOperation,
                                    conversation: String?, root: URL, home: URL) throws -> ReviewJSON {
        guard original["previous_response_id"] == nil || original["previous_response_id"] is NSNull else {
            throw AppFailure(message: "本机服务需要完整的本轮对话输入，无法读取远端响应编号。")
        }
        guard original["input"] is String || original["input"] is [ReviewJSON] else {
            throw AppFailure(message: "本机模型需要完整的文字对话输入。")
        }
        let expanded = try BridgeCheckpoint(root: root).expand(original, conversation: conversation, home: home)
        let replayed = try prepareOfficialHandoff(expanded, conversation: conversation, home: home)
        var body = publicAPIRequest(replayed)
        body["stream"] = !operation.compaction && original["stream"] as? Bool == true
        if operation.compaction {
            guard let conversation, UUID(uuidString: conversation) != nil else {
                throw AppFailure(message: "本机摘要需要可核对的 Codex 对话标识。")
            }
            let input = body["input"] as? [ReviewJSON] ??
                [["role": "user", "content": body["input"] as? String ?? ""]]
            body["input"] = input.filter { $0["type"] as? String != "compaction_trigger" } + [
                ["role": "user", "content": "Summarize the preceding conversation for the next turn. Preserve the goal, constraints, verified tool results, exact identifiers and pending work. Omit credentials. Return only the concise summary."],
            ]
            body["tools"] = []
            body["tool_choice"] = "none"
            body.removeValue(forKey: "text")
        }
        body = try compatibleAPITools(body, chat: true, hostedWeb: false)
        if operation.compaction { body["tools"] = [] }
        if let items = body["input"] as? [ReviewJSON] {
            body["input"] = try publicAgentHistory(items, chat: true)
        }
        return body
    }

    private static func compacted(_ response: ReviewJSON, operation: BridgeOperation,
                                  conversation: String?, root: URL) throws -> ReviewJSON {
        let summary = (response["output"] as? [ReviewJSON] ?? [])
            .filter { $0["type"] as? String == "message" }
            .flatMap { $0["content"] as? [ReviewJSON] ?? [] }
            .compactMap { $0["text"] as? String }.joined(separator: "\n")
        guard let conversation, response["status"] as? String == "completed",
              !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppFailure(message: "本机模型未生成完整的上下文摘要，原对话已保留。")
        }
        let encrypted = try BridgeCheckpoint(root: root).seal(summary, conversation: conversation)
        var result = response
        result["object"] = operation == .compactV1 ? "response.compaction" : "response"
        result["output"] = [["type": "compaction", "id": "cmp_team_" + UUID().uuidString, "encrypted_content": encrypted]]
        return result
    }

    private static func rpc(_ args: ReviewJSON, root: URL) throws -> ReviewJSON {
        guard let value = try ReviewRPC.call("signalCodexLocal", args, root: root) as? ReviewJSON else {
            throw AppFailure(message: "本机推理回执无效。")
        }
        return value
    }

    private static func ensureOpen(_ connection: NWConnection) throws {
        switch connection.state {
        case .failed, .cancelled: throw AppFailure(message: "本机对话连接已关闭。")
        default: break
        }
    }

    private static func send(_ connection: NWConnection, _ bytes: Data) throws {
        let sent = DispatchSemaphore(value: 0)
        connection.send(content: bytes, completion: .contentProcessed { error in
            if error != nil { connection.cancel() }
            sent.signal()
        })
        if sent.wait(timeout: .now() + .seconds(8)) == .timedOut {
            connection.cancel()
            throw AppFailure(message: "本机对话连接超时。")
        }
        try ensureOpen(connection)
    }

    private static func chunk(_ connection: NWConnection, _ bytes: Data) throws {
        guard !bytes.isEmpty else { return }
        var chunk = Data((String(bytes.count, radix: 16) + "\r\n").utf8)
        chunk.append(bytes)
        chunk.append(Data("\r\n".utf8))
        try send(connection, chunk)
    }
}
