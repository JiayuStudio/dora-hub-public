import Foundation
import CFNetwork
import Network

// Headers and the first valid response event are held until the request is known to
// have started. Once response bytes have reached the engine, never replay the request.
final class ResponseForwarder: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let connection: NWConnection
    var session: URLSession!
    var upstreamTask: URLSessionDataTask?
    var queuedBytes = 0, upstreamPaused = false
    var started = false, declined = false, handled = false
    let firstResponseDeadline: DispatchTime?
    var receivedHTTP = false
    private var upstreamAcceptedResponse = false
    var failedBeforeSending = false
    var lastUpstreamActivity = Date.distantPast
    var code = 502, sse = false, pending = Data()
    var headerTypeKnown = false
    var retryAfter: String?
    private let diagnosesJuAPIErrors: Bool
    private let juapiCredential: String?
    private var juapiResponse: HTTPURLResponse?
    let usage: ResponseUsage
    let operation: BridgeOperation
    let chat: ChatResponseStream?
    let namespacedTool: NamespacedResponseTool?
    let anthropic: AnthropicChatStream?
    let wantsStream: Bool
    let terminalInterruption: Bool
    let preserveChatInterruption: Bool
    let recordsUnsentFailure: Bool
    let audit: SignalAutomaticReview?
    var reviewReply = SignalReviewReply()
    let inspectChat: (([String: Any], String?) -> Bool)?
    let requireTool: Bool
    let resultTransform: (([String: Any]) throws -> [String: Any])?
    let onInvalidToolArguments: ((ChatToolArgumentError, TokenUsage?) -> Void)?
    var eventBuffer = Data(), compactItems: [[String: Any]] = []
    let onFailure: (UpstreamFailure) -> Void
    let onStarted: () -> Void
    let onFinished: (Int, Bool, TokenUsage?) -> Void
    init(connection: NWConnection, request: URLRequest, usage: ResponseUsage, operation: BridgeOperation,
         chatModel: String? = nil, mapping: [String: MappedTool] = [:], namespacedTool: MappedTool? = nil,
         wantsStream: Bool = true, anthropic: Bool = false, rotation: Bool = false, terminalInterruption: Bool = false,
         allowUnspecifiedChatFinish: Bool = false,
         recordsUnsentFailure: Bool = true, directAPI: Bool = false, diagnosesJuAPIErrors: Bool = false,
         audit: SignalAutomaticReview? = nil,
         inspectChat: (([String: Any], String?) -> Bool)? = nil, requireTool: Bool = false,
         onInvalidToolArguments: ((ChatToolArgumentError, TokenUsage?) -> Void)? = nil,
         resultTransform: (([String: Any]) throws -> [String: Any])? = nil,
         onFailure: @escaping (UpstreamFailure) -> Void, onStarted: @escaping () -> Void,
         onFinished: @escaping (Int, Bool, TokenUsage?) -> Void) {
        firstResponseDeadline = rotation ? .now() + rotationInterval("CODEX_API_TEST_FIRST_RESPONSE", 120) : nil
        self.connection = connection; self.usage = usage; self.onFailure = onFailure; self.operation = operation
        self.chat = chatModel.map { ChatResponseStream(model: $0, mapping: mapping, validateToolArguments: onInvalidToolArguments != nil, allowUnspecifiedFinish: allowUnspecifiedChatFinish) }; self.wantsStream = wantsStream
        self.namespacedTool = namespacedTool.map(NamespacedResponseTool.init)
        self.anthropic = anthropic ? AnthropicChatStream() : nil
        self.onStarted = onStarted; self.onFinished = onFinished
        self.inspectChat = inspectChat; self.requireTool = requireTool; self.resultTransform = resultTransform
        self.onInvalidToolArguments = onInvalidToolArguments
        self.preserveChatInterruption = (allowUnspecifiedChatFinish || terminalInterruption) && chatModel != nil
        self.terminalInterruption = terminalInterruption
        self.recordsUnsentFailure = recordsUnsentFailure
        self.diagnosesJuAPIErrors = diagnosesJuAPIErrors
        self.juapiCredential = diagnosesJuAPIErrors ? request.value(forHTTPHeaderField: "Authorization")
            .map { String($0.dropFirst("Bearer ".count)) } : nil
        self.audit = operation.compaction || audit?.canAudit != true ? nil : audit
        super.init()
        let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1
        let config = directAPI ? externalAPISessionConfiguration() : URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = .greatestFiniteMagnitude
        session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.session.invalidateAndCancel() }
            if case .failed = state { self?.session.invalidateAndCancel() }
        }
        upstreamTask = session.dataTask(with: request); upstreamTask?.resume()
        if let firstResponseDeadline {
            DispatchQueue.global().asyncAfter(deadline: firstResponseDeadline) { [weak self] in
                guard let self else { return }
                self.session.delegateQueue.addOperation {
                    guard !self.started, !self.declined else { return }
                    if self.code == 429 || self.code == 402 {
                        self.reject("已限额", failure: self.classifyHTTPFailure())
                    } else {
                        self.reject("模型连续两分钟没有响应", failure: UpstreamFailure(code: 504, reason: "模型连续两分钟没有响应", unavailable: true, needsNetworkCheck: Date().timeIntervalSince(self.lastUpstreamActivity) > 15 || self.code >= 500))
                    }
                }
            }
        }
    }
    private func classifyHTTPFailure() -> UpstreamFailure {
        .response(code: code, data: pending, retryAfter: retryAfter,
                  juapiResponse: juapiResponse, juapiCredential: juapiCredential)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func reject(_ reason: String, failure: UpstreamFailure? = nil) {
        guard !declined, !handled else { return }; declined = true
        if recordsUnsentFailure || failure?.safeToReconnect != true { usage.finish(http: code, error: true) }
        session.invalidateAndCancel()
        if case .cancelled = connection.state { onFinished(code, true, nil); return }
        if case .failed = connection.state { onFinished(code, true, nil); return }
        if started {
            let terminal: String, response: [String: Any]
            if preserveChatInterruption, let chat {
                // Codex reconnects on a generic failed stream. This vendor already accepted the turn.
                terminal = "response.incomplete"
                let visible = chat.output.filter { ["message", "reasoning"].contains($0["type"] as? String ?? "") }
                    .map { $0.merging(["status": "incomplete"]) { _, new in new } }
                var partial = chat.envelope(status: "incomplete", output: visible)
                partial["incomplete_details"] = ["reason": reason]
                response = partial
            } else {
                terminal = "response.failed"
                response = ["id": chat?.id ?? "resp_interrupted", "status": "failed",
                            "error": ["type": "upstream_protocol_error", "message": reason]]
            }
            let data = try! JSONSerialization.data(withJSONObject: ["type": terminal, "response": response])
            var event = Data(("event: " + terminal + "\ndata: ").utf8); event.append(data); event.append(Data("\n\n".utf8)); send(event)
            onFinished(code, true, usage.usage.flatMap(TokenUsage.init))
            connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { [connection] _ in connection.cancel() }); return
        }
        var result = failure ?? UpstreamFailure(code: code, reason: reason)
        if let firstResponseDeadline, !result.limited, result.unavailable {
            result.reason = "模型连续两分钟没有响应"
            let callback = onFailure, result = result
            DispatchQueue.global().asyncAfter(deadline: firstResponseDeadline) { [connection] in
                if case .cancelled = connection.state { return }
                if case .failed = connection.state { return }
                callback(result)
            }
        } else { onFailure(result) }
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse; receivedHTTP = http != nil; code = http?.statusCode ?? 502
        if diagnosesJuAPIErrors { juapiResponse = http }
        if receivedHTTP { lastUpstreamActivity = Date() }
        retryAfter = http?.value(forHTTPHeaderField: "Retry-After")
        headerTypeKnown = http?.value(forHTTPHeaderField: "Content-Type") != nil
        sse = response.mimeType == "text/event-stream"; usage.sse = sse
        usage.requestID = http?.value(forHTTPHeaderField: "X-Oneapi-Request-Id") ?? http?.value(forHTTPHeaderField: "x-request-id")
        completionHandler(.allow)
    }
    func begin() {
        guard !started else { return }; started = true; onStarted()
        let headers = "HTTP/1.1 200 OK\r\nContent-Type: \(sse ? "text/event-stream" : "application/json")\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(headers.utf8), completion: .contentProcessed { [weak self] error in if error != nil { self?.session.invalidateAndCancel() } })
        let initial = pending; pending.removeAll()
        publish(initial)
    }
    private func publish(_ bytes: Data) {
        guard let audit else { send(bytes); return }
        if sse {
            // The gate can call back synchronously. Use a local copy so heartbeat
            // and reviewed metadata never overlap Swift's inout access.
            var gate = reviewReply
            let ready = gate.receive(bytes) { review($0, audit: audit) }
            reviewReply = gate
            send(ready)
        } else if let response = (try? JSONSerialization.jsonObject(with: bytes)) as? ReviewJSON {
            let result = review(response, audit: audit)
            send((try? JSONSerialization.data(withJSONObject: result)) ?? bytes)
        } else {
            send(bytes)
        }
    }

    private func review(_ response: ReviewJSON, audit: SignalAutomaticReview) -> ReviewJSON {
        guard SignalAutomaticReview.finalText(response) != nil else { return response }
        let heartbeat = sse ? reviewHeartbeat(connection) : nil
        defer { heartbeat?.cancel() }
        let reply = audit.reviewed(response) { reviewConnectionOpen(self.connection) }
        usage.replaceFinalResponse(reply)
        return reply
    }

    func send(_ data: Data) {
        guard !data.isEmpty else { return }
        var chunk = Data((String(data.count, radix: 16) + "\r\n").utf8); chunk.append(data); chunk.append(Data("\r\n".utf8))
        queuedBytes += chunk.count
        if queuedBytes > 1024 * 1024 && !upstreamPaused { upstreamPaused = true; upstreamTask?.suspend() }
        let size = chunk.count
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            self.session.delegateQueue.addOperation {
                self.queuedBytes -= size
                if error != nil { self.session.invalidateAndCancel() }
                else if self.upstreamPaused && self.queuedBytes < 512 * 1024 { self.upstreamPaused = false; self.upstreamTask?.resume() }
            }
        })
    }
    private func rejectInvalidArguments(_ error: ChatToolArgumentError) {
        if sse, let reported = chat?.usage { usage.usage = reported }
        guard !started, let onInvalidToolArguments else { reject(error.message); return }
        handled = true
        usage.finish(http: code, error: true)
        session.invalidateAndCancel()
        if case .cancelled = connection.state { return }
        if case .failed = connection.state { return }
        onInvalidToolArguments(error, usage.usage.flatMap(TokenUsage.init))
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !declined, !handled else { return }
        lastUpstreamActivity = Date()
        if resultTransform != nil, code == 200 {
            guard pending.count + data.count <= 8 * 1024 * 1024 else {
                reject("接续摘要超出回执上限"); return
            }
            pending.append(data)
            return
        }
        if code != 200 {
            pending.append(data.prefix(max(0, 65536 - pending.count)))
            if pending.count >= 65536 { reject("HTTP \(code)", failure: classifyHTTPFailure()) }
            return
        }
        if let chat, sse {
            do {
                let upstream = try anthropic?.receive(data) ?? data
                let bytes = try chat.receive(upstream) { processChat($0, chat: chat) }
                processChat(bytes, chat: chat)
            }
            catch let error as ChatToolArgumentError { rejectInvalidArguments(error) }
            catch { reject((error as? AppFailure)?.message ?? "Chat Completions 流格式无效。") }
            return
        }
        if let namespacedTool, sse {
            do { process(try namespacedTool.stream(data)) }
            catch { reject("API 的工具回传格式无法转换。") }
            return
        }
        process(data)
    }
    // 候选回复在决定续跑前保持单一响应 ID。工具流和长答案尽早交给 Codex。
    private func processChat(_ data: Data, chat: ChatResponseStream) {
        guard !data.isEmpty, !handled else { return }
        guard let inspectChat, !started else { process(data); return }
        usage.receive(data)
        pending.append(data)
        if chat.finished {
            let response = chat.envelope(status: chat.completionStatus, output: chat.output)
            if !inspectChat(response, chat.finishReason) { handled = true; pending.removeAll(); return }
            begin()
        } else if usage.hasToolCalls {
            begin()
        } else if !requireTool, let i = chat.textIndex, let parts = chat.output[i]["content"] as? [[String: Any]],
                  let text = parts.first?["text"] as? String, text.utf8.count > 6000 || text.count > StepTaskRecovery.messageLimit {
            begin()
        } else if pending.count > 1024 * 1024 {
            if requireTool { reject("续跑等待工具时超过缓冲上限。请在原对话继续。") }
            else { begin() }
        }
    }
    func process(_ data: Data) {
        guard !data.isEmpty else { return }
        if !started && !sse && !headerTypeKnown {
            let preview = pending + data
            let text = String(decoding: preview.prefix(2048), as: UTF8.self)
            if text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("data:") || text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("event:") {
                sse = true; usage.sse = true
            }
        }
        usage.receive(data)
        if started { publish(data); return }
        pending.append(data)
        guard sse else { return }
        eventBuffer.append(data)
        while let end = eventBuffer.firstIndex(of: 10) {
            let line = Data(eventBuffer[..<end]); eventBuffer.removeSubrange(...end)
            guard line.starts(with: Data("data:".utf8)) else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: line.dropFirst(5)) as? [String: Any] else { continue }
            let type = obj["type"] as? String ?? ""
            if ["response.created", "response.in_progress", "response.queued"].contains(type) {
                upstreamAcceptedResponse = true
            }
            if ["error", "response.failed"].contains(type) {
                var failure = UpstreamFailure.response(code: code, data: Data(line.dropFirst(5)), retryAfter: retryAfter)
                if upstreamAcceptedResponse { failure.officialCorrection = nil }
                reject("API 在输出前返回错误", failure: failure); return
            }
            if type == "response.incomplete" {
                let failure = UpstreamFailure.response(code: code, data: Data(line.dropFirst(5)), retryAfter: retryAfter)
                if failure.limited { reject(failure.reason, failure: failure); return }
            }
            if operation.compaction {
                if type == "response.output_item.done", let item = obj["item"] as? [String: Any] { compactItems.append(item) }
                if type == "response.incomplete" { reject("压缩未完成，使用下一条已配置线路"); return }
                if type == "response.completed" {
                    if let failure = compactOutputError(compactItems) { reject(failure); return }
                    begin(); return
                }
            } else if type.hasPrefix("response."), !["response.created", "response.in_progress", "response.queued"].contains(type) { begin(); return }
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let transactions = metrics.transactionMetrics
        failedBeforeSending = !transactions.isEmpty && transactions.allSatisfy {
            $0.requestStartDate == nil && $0.countOfRequestHeaderBytesSent == 0 && $0.countOfRequestBodyBytesSent == 0
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !declined else { return }
        if handled { session.finishTasksAndInvalidate(); return }
        if let error, !receivedHTTP {
            let urlError = error as? URLError
            let recoverable: Set<URLError.Code> = [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet, .networkConnectionLost, .timedOut]
            let networkError = error as NSError
            let proxyRejected = networkError.domain == kCFErrorDomainCFNetwork as String &&
                networkError.code == CFNetworkErrors.cfErrorHTTPSProxyConnectionFailure.rawValue
            let beforeSend = failedBeforeSending && (proxyRejected || urlError.map { recoverable.contains($0.code) } == true)
            let detail = proxyRejected ? "HTTPS 代理隧道未建立" : "连接失败或超时"
            reject(detail, failure: UpstreamFailure(code: 502, reason: detail, unavailable: true,
                needsNetworkCheck: urlError?.code != .cancelled, safeToReconnect: beforeSend,
                transportErrorCode: networkError.code)); return
        }
        if code != 200 { reject("HTTP \(code)", failure: classifyHTTPFailure()); return }
        if let resultTransform {
            guard error == nil else { reject("接续摘要传输中断"); return }
            do {
                var result: [String: Any]?
                if sse {
                    for line in pending.split(separator: 10) where line.starts(with: Data("data:".utf8)) {
                        guard let event = try? JSONSerialization.jsonObject(with: line.dropFirst(5)) as? [String: Any],
                              let type = event["type"] as? String else { continue }
                        if ["error", "response.failed"].contains(type) {
                            reject("官方摘要请求失败", failure: .response(code: code, data: Data(line.dropFirst(5))))
                            return
                        }
                        if type == "response.completed" { result = event["response"] as? [String: Any] }
                    }
                } else {
                    result = try JSONSerialization.jsonObject(with: pending) as? [String: Any]
                }
                guard let result else { throw AppFailure(message: "接续摘要没有完整回执") }
                usage.consume(result)
                let checkpoint = try resultTransform(result)
                pending = wantsStream ? try responseEvents(checkpoint) : try JSONSerialization.data(withJSONObject: checkpoint)
                sse = wantsStream
                usage.sse = true
                begin()
                usage.finish(http: code, error: false)
                onFinished(code, false, usage.usage.flatMap(TokenUsage.init))
                connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { [connection] _ in connection.cancel() })
                session.finishTasksAndInvalidate()
            } catch { reject((error as? AppFailure)?.message ?? "接续摘要无法封存") }
            return
        }
        if preserveChatInterruption, let chat, sse, !chat.finished, error != nil {
            reject("Chat Completions 上游连接在完整回执前中断。"); return
        }
        if let anthropic, sse, !anthropic.finished, error == nil { reject("Anthropic 流在 message_stop 前中断。"); return }
        if let chat, sse, error == nil, !chat.finished {
            do { try chat.endOfInput { processChat($0, chat: chat) } }
            catch let error as ChatToolArgumentError { rejectInvalidArguments(error); return }
            catch { reject((error as? AppFailure)?.message ?? "Chat Completions 流未完成。"); return }
        }
        if handled { session.finishTasksAndInvalidate(); return }
        if let chat, !sse, error == nil {
            do {
                var object = try JSONSerialization.jsonObject(with: pending) as? [String: Any] ?? [:]
                if anthropic != nil { object = try anthropicChatObject(object) }
                if object["error"] != nil && !(object["error"] is NSNull) { reject("API 返回错误", failure: .response(code: code, data: pending, retryAfter: retryAfter)); return }
                let converted = try responsesObject(object, model: chat.model, mapping: chat.mapping, validateToolArguments: chat.validateToolArguments)
                if let inspectChat {
                    usage.consume(converted)
                    let reason = (object["choices"] as? [[String: Any]])?.first?["finish_reason"] as? String
                    if !inspectChat(converted, reason) { handled = true; session.finishTasksAndInvalidate(); return }
                }
                pending = wantsStream ? try responseEvents(converted) : try JSONSerialization.data(withJSONObject: converted)
                sse = wantsStream; usage.sse = sse; usage.buffer.removeAll(); usage.receive(pending)
                begin()
            } catch let error as ChatToolArgumentError { rejectInvalidArguments(error); return }
            catch { reject((error as? AppFailure)?.message ?? "Chat Completions 响应无法转换。"); return }
        }
        if let namespacedTool, !sse, !started, error == nil {
            do {
                pending = try namespacedTool.response(pending)
                usage.buffer = pending
            } catch { reject("API 的工具回传格式无法转换。"); return }
        }
        if !started {
            if error != nil { reject("连接失败或超时", failure: UpstreamFailure(code: 502, reason: "连接失败或超时", unavailable: true, needsNetworkCheck: true, upstreamHTTPStatus: receivedHTTP ? code : nil, transportErrorCode: (error as? URLError)?.errorCode)); return }
            if sse { reject("API 没有返回有效模型响应", failure: UpstreamFailure(code: 502, reason: "API 没有返回有效模型响应", unavailable: true, upstreamHTTPStatus: code)); return }
            guard let obj = try? JSONSerialization.jsonObject(with: pending) as? [String: Any] else { reject("API 响应格式无效"); return }
            if obj["error"] != nil && !(obj["error"] is NSNull) { reject("API 返回错误", failure: .response(code: code, data: pending, retryAfter: retryAfter)); return }
            guard let output = obj["output"] as? [[String: Any]] else { reject("API 响应格式无效"); return }
            if operation.compaction, let failure = compactOutputError(output) { reject(failure); return }
            if wantsStream && operation != .compactV1 {
                do { pending = try responseEvents(obj); sse = true; usage.buffer.removeAll(); usage.sse = true; usage.receive(pending) }
                catch { reject("API 响应无法转换为 Codex 流。"); return }
            }
            begin()
        }
        let failed = error != nil || usage.status == "failed" || (sse && !["completed", "incomplete"].contains(usage.status))
        if failed, terminalInterruption, sse, usage.status != "failed" {
            reject("输出中断。请求可能已计次，Team 没有重新提交。"); return
        }
        if audit != nil && sse && !failed { send(reviewReply.finish()) }
        usage.finish(http: code, error: failed)
        onFinished(code, failed, usage.usage.flatMap(TokenUsage.init))
        if !failed {
            connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { [connection, usage] sendError in
                if sendError == nil { usage.deliverFinalResponse() }
                connection.cancel()
            })
        } else if error == nil { connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { [connection] _ in connection.cancel() }) }
        else { connection.cancel() }
        session.finishTasksAndInvalidate()
    }
}


func reviewConnectionOpen(_ connection: NWConnection) -> Bool {
    switch connection.state {
    case .failed, .cancelled: return false
    default: return true
    }
}

func reviewHeartbeat(_ connection: NWConnection) -> DispatchSourceTimer {
    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    let bytes = ": review in progress\n\n"
    let chunk = Data((String(bytes.utf8.count, radix: 16) + "\r\n" + bytes + "\r\n").utf8)
    timer.schedule(deadline: .now() + 2, repeating: .seconds(6))
    timer.setEventHandler {
        if reviewConnectionOpen(connection) { connection.send(content: chunk, completion: .contentProcessed { _ in }) }
    }
    timer.resume()
    return timer
}
