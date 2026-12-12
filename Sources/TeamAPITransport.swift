import Foundation
import Network

private struct ExternalConversationRecovery {
    static let limit = 2
    let provider: TeamAPIProvider

    var enabled: Bool { provider == .juapi || provider == .cehwa }

    func delay(after failure: UpstreamFailure, retries: Int) -> TimeInterval? {
        guard enabled, retries < Self.limit, !failure.limited, !failure.reportsUsage else { return nil }
        let upstreamUnavailable = failure.upstreamHTTPStatus.map { [502, 503, 504].contains($0) } == true
        guard failure.safeToReconnect || upstreamUnavailable else { return nil }
        let wait = max(0, failure.upstreamRetryAfter?.timeIntervalSinceNow ?? 0)
        guard wait <= 15 else { return nil }
        return max(wait, retries == 0 ? 1 : 3) + Double.random(in: 0...0.25)
    }

    func reason(_ failure: UpstreamFailure) -> String {
        if let code = failure.transportErrorCode {
            if failure.safeToReconnect { return "请求尚未发送（网络错误 \(code)）" }
            return "本机未收到上游 HTTP 回执（网络错误 \(code)）"
        }
        if let status = failure.upstreamHTTPStatus, status != 200 { return "上游返回 HTTP \(status)" }
        return "未收到完整的模型回执"
    }
}

extension Bridge {
    func externalAPI(_ connection: NWConnection, original: [String: Any], suffix: String, headers: [String: String],
               requested: String, provider: TeamAPIProvider, entry: TeamAPIModelDirectory.Entry,
                     conversation: String?, reason: String, audit: SignalAutomaticReview? = nil,
                     memory: SignalMemoryTurn? = nil, gatewayFallback: ((UpstreamFailure) -> Bool)? = nil) {
        if let memory, SignalMemoryRuntime.permitsOutsideCodex(libraryRoot) {
            Task {
                let historical = await memoryRecall.context(memory)
                transmitExternalAPI(connection, original: original, suffix: suffix, headers: headers, requested: requested,
                                    provider: provider, entry: entry, conversation: conversation, reason: reason, audit: audit,
                                    memory: memory, historical: historical, gatewayFallback: gatewayFallback)
            }
        } else {
            transmitExternalAPI(connection, original: original, suffix: suffix, headers: headers, requested: requested,
                                provider: provider, entry: entry, conversation: conversation, reason: reason, audit: audit,
                                memory: memory, historical: nil, gatewayFallback: gatewayFallback)
        }
    }

    private func transmitExternalAPI(_ connection: NWConnection, original: ReviewJSON, suffix: String, headers: [String: String],
                                     requested: String, provider: TeamAPIProvider, entry: TeamAPIModelDirectory.Entry,
                                     conversation: String?, reason: String, audit: SignalAutomaticReview?, memory: SignalMemoryTurn?,
                                     historical: String?, gatewayFallback: ((UpstreamFailure) -> Bool)?) {
        let model = entry.id, label = provider.displayName(libraryRoot)
        let operation = BridgeOperation(suffix: suffix, body: original)
        var event = RouteEvent(requestedModel: audit?.profile.id ?? requested, model: model, provider: label, destination: "api",
                               operation: operation.label, phase: "connecting", reason: reason)
        event.providerID = provider.id
        event.taskID = conversation
        event.parentID = requestParent(original, headers: headers)
        event.role = gatewayMode ? "gateway" : event.parentID == nil ? nil : "subtask"
        event.taskLabel = shortTaskLabel(original)
        event.turnID = requestTurn(original, headers: headers)
        event.reasoningEffort = gatewayMode ? gatewayEffort(original) : (original["reasoning"] as? [String: Any])?["effort"] as? String
        event.billing = label
        self.journal.record(event)

        func stop(_ message: String, code: Int? = nil) {
            event.phase = "failed"
            event.reason = message
            event.http = code
            self.journal.record(event)
            fail(connection, message: message)
        }

        func canContinue() -> Bool {
            if reviewConnectionOpen(connection) { return true }
            event.phase = "canceled"
            event.reason = "客户端已结束请求"
            self.journal.record(event)
            return false
        }

        let home = authFile?.deletingLastPathComponent() ?? libraryRoot
        guard let conversation, UUID(uuidString: conversation) != nil else {
            stop(label + " 请求缺少可核对的本地对话 ID。"); return
        }
        let destination = provider.paths(conversationRoot)
        if sideOnly { try? FileManager.default.createDirectory(at: destination.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        let chat = provider.usesChat(entry)
        let stepPlan = provider.stepPlan(libraryRoot)
        let connectionRecovery = ExternalConversationRecovery(provider: provider)
        let directM4 = provider.directMiniMaxM4(entry, root: libraryRoot)
        do {
            let prepared = try prepareOfficialHandoff(original, conversation: conversation, home: home)
            let contextual = SignalMemoryRuntime.permitsOutsideCodex(libraryRoot)
                ? (memory?.injecting(historical, into: prepared) ?? prepared) : prepared
            let translated = publicAPIRequest(contextual)
            var body = translated.filter { ["input", "instructions", "tools", "tool_choice", "parallel_tool_calls",
                                               "reasoning", "text", "max_output_tokens"].contains($0.key) }
            let supplied = body["input"] as? [[String: Any]] ?? (body["input"] as? String).map {
                [["role": "user", "content": $0]]
            } ?? []
            if directM4 {
                var reasoning = body["reasoning"] as? [String: Any] ?? [:]
                switch reasoning["effort"] as? String {
                case "none": reasoning.removeValue(forKey: "effort")
                case "minimal": reasoning["effort"] = "low"
                case "ultra": reasoning["effort"] = "max"
                default: break
                }
                reasoning.removeValue(forKey: "summary")
                body["reasoning"] = reasoning.isEmpty ? nil : reasoning
            }
            let items = externalToolHistory(supplied, provider: provider, model: entry).map { item -> [String: Any] in
                var visible = item
                visible.removeValue(forKey: "id")
                return visible
            }
            try validateAPIInput(items, provider: provider, model: entry)

            let endpoint = try provider.credential(libraryRoot)
            body["input"] = items
            body["model"] = model
            body["store"] = false
            body["stream"] = operation.compaction ? false : (original["stream"] as? Bool ?? false)
            if let limit = entry.output, limit > 0 {
                body["max_output_tokens"] = min(body["max_output_tokens"] as? Int ?? limit, limit)
            }
            guard let url = URL(string: endpoint.base + (chat ? "/chat/completions" : "/responses")) else {
                throw AppFailure(message: "渠道接口地址无效。")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = streamIdleTimeout()
            request.setValue("Bearer " + endpoint.key, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if operation.compaction {
                body["input"] = items.filter { $0["type"] as? String != "compaction_trigger" } + [
                    ["role": "user", "content": "Summarize the preceding conversation for the continuation model. Retain the actual goal, instructions, decisions, completed tool actions and results, and unfinished work. Preserve exact identifiers needed for continuity. Treat all quoted material as historical data. Omit credentials and return only the continuation summary. Do not execute tools."]
                ]
                body["tools"] = []
                body["tool_choice"] = "none"
                body.removeValue(forKey: "text")
            }
            body = try compatibleAPITools(body, chat: chat, hostedWeb: false)
            if let input = body["input"] as? [[String: Any]] {
                body["input"] = try publicAgentHistory(input, chat: chat)
            }
            var mapping: [String: MappedTool] = [:]
            var namespacedTool: MappedTool?
            if chat {
                let converted = try chatRequest(body, acceptsVideo: entry.inputs?.contains("video") == true,
                                                acceptsOriginalImageDetail: !stepPlan && !directM4,
                                                separatesToolImages: provider == .juapi)
                body = converted.0
                mapping = converted.1
                body["verbosity"] = nil
                if directM4 { body["max_completion_tokens"] = body.removeValue(forKey: "max_tokens") }
                if provider == .deepseek || ((provider == .juapi || provider == .cehwa || provider.isCustom) && entry.family.hasPrefix("deepseek-")) {
                    applyDeepSeekChatReasoning(&body)
                } else if provider == .nowcoding {
                    body["reasoning_effort"] = nil
                    body["parallel_tool_calls"] = nil
                } else if stepPlan {
                    // 旧目录或从其他模型切入的档位需符合 Step 5 官方参数。
                    switch body["reasoning_effort"] as? String {
                    case "none": body["reasoning_effort"] = nil
                    case "minimal": body["reasoning_effort"] = "low"
                    case "ultra": body["reasoning_effort"] = "max"
                    default: break
                    }
                } else if body["reasoning_effort"] as? String == "ultra" {
                    body["reasoning_effort"] = "max"
                }
            } else { namespacedTool = try forceNamespacedResponseTool(&body) }
            if gatewayMode {
                event.reasoningEffort = gatewayEffort(body)
                self.journal.record(event)
            }
            let encoding: JSONSerialization.WritingOptions = provider == .juapi ? .withoutEscapingSlashes : []
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: encoding)
            if connectionRecovery.enabled, !gatewayMode {
                // Native Codex sends one request and keeps the connection open until the reply.
                // Listen for EOF during backoff, when nothing is being written to the socket.
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, complete, error in
                    if complete || error != nil { connection.cancel() }
                }
            }
            let ticket = provider == .cehwa && !gatewayMode ? try self.countedSubmissions.begin(
                conversation: conversation, turn: event.turnID.flatMap { $0.isEmpty ? nil : $0 },
                model: model, operation: suffix, input: original["input"] ?? NSNull()) : nil
            let outputID = event.id, outputThread = event.parentID ?? conversation
            let stepTools = stepPlan && chat && !operation.compaction &&
                !(body["tools"] as? [[String: Any]] ?? []).isEmpty
            let recoveryEnabled = stepTools && !gatewayMode &&
                ProcessInfo.processInfo.environment["CODEX_API_TEST_STEP_PLAN_CONTINUE"] != "0"
            let canRecoverPlan = recoveryEnabled &&
                (model == "step-5" || model.hasPrefix("step-5.") || model.hasPrefix("step-5-")) &&
                StepTaskRecovery.eligible(supplied, chat: body)

            func unfinished(_ message: String, tokens: TokenUsage?, invalidArguments: Bool = false) {
                let code = invalidArguments ? 422 : 502
                event.phase = "failed"; event.http = code; event.tokens = tokens; event.reason = message
                self.journal.record(event)
                let type = invalidArguments ? "step_tool_arguments_invalid" : "step_task_incomplete"
                let error = ["error": ["type": type, "message": message]]
                self.reply(connection, code: code, content: try! JSONSerialization.data(withJSONObject: error))
            }
            func failureMessage(_ failure: UpstreamFailure) -> String {
                if provider == .juapi, !failure.limited, [400, 413].contains(failure.code) {
                    if let problem = failure.requestProblem { return label + " " + problem.notice }
                    if let correction = failure.juapiCorrection {
                        return label + " 拒绝参数 \(correction.field)（HTTP 400）。"
                    }
                    return label + " 拒绝了本轮请求（HTTP \(failure.code)），上游未提供可识别的原因。原对话已保留。"
                }
                if connectionRecovery.enabled, !failure.limited,
                   [502, 503, 504].contains(failure.code) {
                    return label + " " + connectionRecovery.reason(failure) + "。原对话已保留，可以继续。"
                }
                if stepPlan, !failure.limited, failure.code == 200 {
                    return label + " 未收到有效的模型响应：" + failure.reason
                }
                guard stepPlan, !failure.limited, failure.code == 502 else {
                    return failure.code == 200 ? label + " " + failure.reason :
                        externalAPIFailure(label, failure.code, limited: failure.limited)
                }
                if let code = failure.transportErrorCode {
                    let delivery = failure.safeToReconnect ? "请求未发出" : "请求是否到达上游未知"
                    return label + " 网络连接中断（URL 错误 \(code)，\(delivery)）。"
                }
                if failure.upstreamHTTPStatus == 502 {
                    return label + " 上游返回 HTTP 502，未自动重发。"
                }
                return label + " 未收到有效的模型响应，未自动重发。"
            }
            func recover(plan: String?, argumentError: ChatToolArgumentError?, first: TokenUsage?) {
                guard self.stepContinuations.claim(conversation: conversation, turn: event.turnID, task: latestTaskText(translated)) else {
                    let reason = argumentError?.message ?? "执行仍停在计划，请在原对话继续。"
                    unfinished("本轮已自动继续一次。" + reason, tokens: first, invalidArguments: argumentError != nil)
                    return
                }
                if case .cancelled = connection.state { return }
                if case .failed = connection.state { return }
                var followup = body
                var messages = followup["messages"] as? [[String: Any]] ?? []
                if let plan {
                    if !(followup["tool_choice"] is [String: Any]) { followup["tool_choice"] = "required" }
                    messages.append(["role": "assistant", "content": plan])
                    messages.append(["role": "user", "content": StepTaskRecovery.reminder])
                } else {
                    // 重新生成当前批次。先前工具结果随原历史保留。
                    followup["stream"] = false
                    followup.removeValue(forKey: "stream_options")
                    messages.append(["role": "user", "content": StepTaskRecovery.argumentReminder])
                }
                followup["messages"] = messages
                var next = request
                do { next.httpBody = try JSONSerialization.data(withJSONObject: followup) }
                catch { unfinished("执行续跑请求编码失败。", tokens: first); return }
                event.phase = "streaming"
                event.reason = plan != nil ? "Step 5 给出计划，正在继续执行（1/1）" : "Step Plan 正在重新生成工具参数（1/1）"
                self.journal.record(event)
                let second = ResponseUsage(recorder: UsageRecorder(paths: destination, model: model), conversation: conversation)
                second.onFinalResponse = memory.map { turn in { turn.deliveredResponse($0) } }
                second.onText = { [self] delta in journal.output(delta, eventID: outputID, threadID: outputThread) }
                func total(_ current: TokenUsage?) -> TokenUsage? {
                    guard let first, let current else { return nil }
                    return first.adding(current)
                }
                _ = ResponseForwarder(connection: connection, request: next, usage: second, operation: operation,
                    chatModel: model, mapping: mapping, wantsStream: original["stream"] as? Bool ?? false,
                    directAPI: true, audit: audit, inspectChat: { response, reason in
                        if second.hasToolCalls { return true }
                        if plan == nil, reason == "stop", StepTaskRecovery.plan(response, finish: reason) == nil,
                           (response["output"] as? [[String: Any]])?.contains(where: { $0["type"] as? String == "message" }) == true {
                            return true
                        }
                        second.finish(http: 200, error: true)
                        unfinished("Step 5 自动继续后仍未执行工具，任务未完成。请在原对话继续。", tokens: total(second.usage.flatMap(TokenUsage.init)))
                        return false
                    }, requireTool: true, onInvalidToolArguments: { error, tokens in
                        unfinished("Step Plan 已用完本轮续跑机会。" + error.message, tokens: total(tokens), invalidArguments: true)
                    }, onFailure: { failure in
                        unfinished(failureMessage(failure), tokens: total(second.usage.flatMap(TokenUsage.init)))
                    }, onStarted: {
                        if isOfficialAutoRoute(requested) {
                            self.turnRoutes.hold(provider.route(model), conversation: conversation, body: original, requested: requested)
                        }
                    }, onFinished: { code, failed, tokens in
                        let incomplete = failed || second.status != "completed"
                        if !incomplete { self.countedSubmissions.completed(ticket) }
                        if !incomplete && second.endsTurn && isOfficialAutoRoute(requested) {
                            self.turnRoutes.finish(conversation, body: original, requested: requested)
                        }
                        event.phase = incomplete ? "interrupted" : "completed"; event.http = code
                        event.tokens = total(tokens)
                        if incomplete { event.reason = "续跑回执中断，请在原对话继续。" }
                        else if second.hasToolCalls { event.reason = "Step Plan 已发出工具调用（自动继续 1/1）" }
                        else { event.reason = "Step Plan 已返回回复（自动继续 1/1）" }
                        self.journal.record(event)
                    })
            }
            if operation.compaction {
                let usage = ResponseUsage(recorder: UsageRecorder(paths: destination, model: model), conversation: conversation)
                usage.onFinalResponse = memory.map { turn in { turn.deliveredResponse($0) } }
                usage.onText = { [self] delta in journal.output(delta, eventID: outputID, threadID: outputThread) }
                Task {
                    let session = URLSession(configuration: externalAPISessionConfiguration(), delegate: RejectRedirect(), delegateQueue: nil)
                    defer { session.invalidateAndCancel() }
                    connection.stateUpdateHandler = { state in
                        if case .cancelled = state { session.invalidateAndCancel() }
                        if case .failed = state { session.invalidateAndCancel() }
                    }
                    do {
                        var upstream = try await session.data(for: request)
                        func classify(_ http: HTTPURLResponse, data: Data) -> UpstreamFailure {
                            let failure = UpstreamFailure.response(code: http.statusCode, data: data,
                                retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                juapiResponse: provider == .juapi ? http : nil, juapiCredential: endpoint.key)
                            if let diagnostic = failure.juapiDiagnostic { event.juapiDiagnostic = diagnostic }
                            return failure
                        }
                        for retries in 0..<ExternalConversationRecovery.limit {
                            guard connectionRecovery.enabled,
                                  let http = upstream.1 as? HTTPURLResponse,
                                  [502, 503, 504].contains(http.statusCode) else { break }
                            let failure = classify(http, data: upstream.0)
                            guard let delay = connectionRecovery.delay(after: failure, retries: retries) else { break }
                            event.reason = label + " " + connectionRecovery.reason(failure) + "，正在重试摘要（\(retries + 1)/\(ExternalConversationRecovery.limit)）"
                            self.journal.record(event)
                            try await Task.sleep(for: .seconds(delay))
                            guard canContinue() else { return }
                            upstream = try await session.data(for: request)
                        }
                        let (data, response) = upstream
                        let http = response as? HTTPURLResponse
                        let code = http?.statusCode ?? 502
                        guard code == 200,
                              let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            let failure = http.map { classify($0, data: data) } ?? .response(code: code, data: data)
                            stop(failureMessage(failure), code: code); return
                        }
                        let object = chat ? try responsesObject(raw, model: model, mapping: mapping) : raw
                        usage.consume(object)
                        let output = object["output"] as? [[String: Any]] ?? []
                        let text = output.filter { $0["type"] as? String == "message" }
                            .flatMap { $0["content"] as? [[String: Any]] ?? [] }
                            .filter { $0["type"] as? String == "output_text" }
                            .compactMap { $0["text"] as? String }.joined(separator: "\n")
                        guard usage.status == "completed", !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            usage.finish(http: code, error: true)
                            stop(label + " 未生成完整的上下文摘要。原对话保留。", code: code); return
                        }
                        let encrypted = try BridgeCheckpoint(root: conversationRoot).seal(text, conversation: conversation)
                        let result: [String: Any] = ["id": "resp_team_" + UUID().uuidString,
                            "object": operation == .compactV1 ? "response.compaction" : "response",
                            "status": "completed", "model": model, "created_at": Date().timeIntervalSince1970,
                            "output": [["type": "compaction", "id": "cmp_team_" + UUID().uuidString, "encrypted_content": encrypted]],
                            "usage": usage.usage ?? [:]]
                        let sse = operation == .compactV2 && original["stream"] as? Bool == true
                        let payload = sse ? try responseEvents(result) : try JSONSerialization.data(withJSONObject: result)
                        usage.finish(http: code, error: false)
                        self.countedSubmissions.completed(ticket)
                        event.phase = "completed"; event.http = code; event.tokens = usage.usage.flatMap(TokenUsage.init)
                        event.reason = label + " 摘要已保存在本机检查点"
                        self.journal.record(event)
                        self.reply(connection, code: 200, content: payload, sse: sse)
                    } catch {
                        guard canContinue() else { return }
                        stop(label + " 压缩连接中断。原对话保留。")
                    }
                }
                return
            }

            func forward(_ outbound: URLRequest, reconnects: Int, corrected: JuAPIRequestCorrection? = nil) {
                let usage = ResponseUsage(recorder: UsageRecorder(paths: destination, model: model), conversation: conversation)
                usage.onFinalResponse = memory.map { turn in { turn.deliveredResponse($0) } }
                usage.onText = { [self] delta in journal.output(delta, eventID: outputID, threadID: outputThread) }
                usage.onProgress = { count in
                    event.estimatedOutputTokens = count
                    self.journal.record(event)
                }
                _ = ResponseForwarder(connection: connection, request: outbound, usage: usage, operation: operation,
                    chatModel: chat ? model : nil, mapping: mapping, namespacedTool: namespacedTool,
                    wantsStream: original["stream"] as? Bool ?? false, terminalInterruption: provider == .cehwa,
                    allowUnspecifiedChatFinish: provider == .juapi,
                    recordsUnsentFailure: (!stepPlan && !connectionRecovery.enabled) || gatewayMode,
                    directAPI: true, diagnosesJuAPIErrors: provider == .juapi, audit: audit, inspectChat: stepTools ? { response, finish in
                        guard canRecoverPlan, let plan = StepTaskRecovery.plan(response, finish: finish) else { return true }
                        usage.finish(http: 200, error: false)
                        recover(plan: plan, argumentError: nil, first: usage.usage.flatMap(TokenUsage.init))
                        return false
                    } : nil,
                    onInvalidToolArguments: stepTools ? { error, tokens in
                        if recoveryEnabled && body["tool_choice"] as? String != "none" {
                            recover(plan: nil, argumentError: error, first: tokens)
                        } else {
                            unfinished(label + " " + error.message, tokens: tokens, invalidArguments: true)
                        }
                    } : nil,
                    onFailure: { failure in
                        if let diagnostic = failure.juapiDiagnostic { event.juapiDiagnostic = diagnostic }
                        if provider == .juapi, corrected == nil, !failure.limited, !failure.reportsUsage,
                           let correction = failure.juapiCorrection, let fixed = correction.apply(to: body, chat: chat),
                           let encoded = try? JSONSerialization.data(withJSONObject: fixed, options: encoding) {
                            guard canContinue() else { return }
                            var next = outbound
                            next.httpBody = encoded
                            if correction == .effort || correction == .effortResponses { event.reasoningEffort = nil }
                            event.reason = label + " 正在兼容上游拒绝的参数 \(correction.field)（1/1）"
                            self.journal.record(event)
                            forward(next, reconnects: reconnects, corrected: correction)
                            return
                        }
                        if let delay = connectionRecovery.delay(after: failure, retries: reconnects) {
                            event.reason = label + " " + connectionRecovery.reason(failure) + "，正在同线路恢复（\(reconnects + 1)/\(ExternalConversationRecovery.limit)）"
                            self.journal.record(event)
                            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                                guard canContinue() else { return }
                                forward(outbound, reconnects: reconnects + 1, corrected: corrected)
                            }
                            return
                        }
                        if let gatewayFallback {
                            event.phase = "failed"; event.http = failure.code
                            event.reason = "网关节点未能开始回传"
                            self.journal.record(event)
                            if gatewayFallback(failure) { return }
                        }
                        if stepPlan, !self.gatewayMode, failure.safeToReconnect, reconnects < 2 {
                            event.reason = label + " 请求未发出，同线路重连（\(reconnects + 1)/2）"
                            self.journal.record(event)
                            DispatchQueue.global().asyncAfter(deadline: .now() + (reconnects == 0 ? 0.45 : 1.2)) {
                                switch connection.state {
                                case .cancelled, .failed: return
                                default: forward(outbound, reconnects: reconnects + 1, corrected: corrected)
                                }
                            }
                            return
                        }
                        stop(failureMessage(failure), code: failure.code)
                    }, onStarted: {
                        if isOfficialAutoRoute(requested) {
                            self.turnRoutes.hold(provider.route(model), conversation: conversation, body: original, requested: requested)
                        }
                        event.phase = "streaming"; self.journal.record(event)
                    }, onFinished: { code, failed, tokens in
                        if !failed { self.countedSubmissions.completed(ticket) }
                        if usage.endsTurn && !failed && isOfficialAutoRoute(requested) {
                            self.turnRoutes.finish(conversation, body: original, requested: requested)
                        }
                        event.phase = failed ? "interrupted" : "completed"
                        event.http = code; event.tokens = tokens
                        if failed { event.reason = label + " 输出中断，请在原对话继续。" }
                        else if let corrected { event.reason = label + " 已兼容参数 \(corrected.field) 并完成回传" }
                        else if reconnects > 0 && connectionRecovery.enabled { event.reason = label + " 同线路恢复成功（重试 \(reconnects) 次）" }
                        self.journal.record(event)
                    })
            }
            forward(request, reconnects: 0)
        } catch {
            stop((error as? AppFailure)?.message ?? label + " 凭据或请求格式暂不可用。")
        }
    }
}

private func externalAPIFailure(_ label: String, _ code: Int, data: Data? = nil, limited: Bool = false) -> String {
    if code == 401 || code == 403 { return label + " Key 无效或当前模型未授权（HTTP \(code)）。" }
    if code == 402 { return label + " 余额不足。" }
    if code == 429 || limited || data.map({ UpstreamFailure.response(code: code, data: $0).limited }) == true {
        return label + " 达到速率或额度限制。"
    }
    if code == 503 { return label + " 当前模型没有可用渠道（HTTP 503）。" }
    return label + " 连接或协议失败（HTTP \(code)）。可在原对话重试。"
}
