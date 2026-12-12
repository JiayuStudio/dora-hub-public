import Foundation
import Network

private struct TeamGatewayModelUnavailable: Error {}

struct TeamServiceRequest {
    let provider: TeamAPIProvider
    let entry: TeamAPIModelDirectory.Entry?
    let operation: TeamAPIInterface
    var request: URLRequest
    let payload: [String: Any]
    var translatedMessages: String? = nil
    var model: String { entry?.id ?? operation.rawValue }
    var route: String { provider.route(model) }

    func failure(_ status: Int) -> String {
        if provider == .juapi, [.search, .fetch].contains(operation) {
            if status == 403 {
                return "JuAPI 拒绝了联网请求（HTTP 403）。请核对所用密钥的 DeepSeek 分组及模型权限。"
            }
            if status == 503 {
                return "JuAPI 当前没有可用的 DeepSeek 联网渠道（HTTP 503）。请检查联网分组或待渠道恢复后再试。"
            }
        }
        if status == 401 { return provider.label + " 未接受所用 API Key（HTTP 401）。" }
        if status == 402 { return provider.label + " 余额或套餐额度不足（HTTP 402）。" }
        if status == 429 { return provider.label + " 已达请求速率限制。" }
        if status == 503 { return provider.label + " 当前模型暂无可用线路（HTTP 503）。" }
        return provider.label + " 请求返回 HTTP \(status)。"
    }

    static func directory(_ root: URL, juapiOnly: Bool = false) -> [[String: Any]] {
        TeamGatewaySettings.models(root, juapiOnly: juapiOnly).map { model in
            let interfaces = model.interfaces
            let entry = model.entry
            var row: [String: Any] = ["id": model.id, "model": entry.id, "object": "model",
                "display_name": model.displayName, "channel": model.channel,
                "created": 0, "owned_by": model.provider.id, "codex_selectable": model.codexSelectable,
                "interfaces": interfaces.map { kind in
                    ["id": kind.rawValue, "method": kind == .videoStatus ? "GET" : "POST",
                     "path": kind.path + (kind == .videoStatus ? "/{task_id}" : ""),
                     "mode": (kind == .responses && model.translatesResponses ||
                        kind == .messages && TeamGatewaySettings.translatesMessages(model.provider, entry)) ? "translated" : "direct"]
                }, "reported_types": entry.endpoints]
            if conversationalModel(entry.id), interfaces.contains(.chat) || interfaces.contains(.responses) {
                var inputs = entry.inputs ?? ["text"]
                if !inputs.contains("image") && model.provider.supportsImages(entry) { inputs.append("image") }
                if inputs.isEmpty { inputs = ["text"] }
                row["input_modalities"] = inputs
                if let context = entry.context, context > 0 { row["context_window"] = context }
                if let output = entry.output, output > 0 { row["max_output_tokens"] = output }
                let levels = model.reasoningLevels
                var parameters: [String: String] = [:]
                if interfaces.contains(.chat) { parameters["chat"] = "reasoning_effort" }
                if interfaces.contains(.responses) { parameters["responses"] = "reasoning.effort" }
                var reasoning: [String: Any] = ["status": levels.isEmpty ? "unknown" : "declared"]
                if !levels.isEmpty {
                    reasoning["supported_levels"] = levels
                    reasoning["parameters"] = parameters
                    row["supported_reasoning_levels"] = levels.map { ["effort": $0, "description": $0] }
                    if let level = model.reasoningDefault {
                        reasoning["default_level"] = level
                        row["default_reasoning_level"] = level
                    }
                }
                row["reasoning"] = reasoning
            }
            return row
        }
    }

    static func prepare(root: URL, operation: TeamAPIInterface, model choice: String?,
                        payload: [String: Any], multipart: Data? = nil, contentType: String? = nil,
                        task: String? = nil, translateResponses: Bool = false, publication: TeamGatewaySettings? = nil) throws -> Self {
        let policy = try BridgePolicy.read(root)
        guard policy.enabled(.api) else { throw AppFailure(message: "API 渠道已暂停。") }
        if [.search, .fetch].contains(operation), !policy.enabled(.network) {
            throw AppFailure(message: "联网工具已暂停。")
        }
        if ![.chat, .responses, .messages, .gemini].contains(operation), !policy.enabled(.services) {
            throw AppFailure(message: "接口工具已暂停。")
        }

        let components = (choice ?? "").split(separator: "/", maxSplits: 2, omittingEmptySubsequences: false)
        let provider: TeamAPIProvider
        let id: String?
        if components.first == "api" {
            guard components.count == 3, let selected = TeamAPIProvider(rawValue: String(components[1])) else {
                throw AppFailure(message: "模型渠道无效。请使用模型目录中的完整 ID。")
            }
            provider = selected; id = String(components[2])
        } else {
            provider = .juapi
            id = choice ?? ([.search, .fetch].contains(operation) ? "deepseek-" + operation.rawValue : nil)
        }
        if let publication, let ids = publication.modelIDs {
            let exposed: Bool
            if operation == .videoStatus {
                exposed = TeamGatewaySettings.models(root, juapiOnly: true).contains {
                    ids.contains($0.id) && $0.interfaces.contains(.videoStatus)
                }
            } else {
                exposed = id.map { publication.exposes(provider.route($0)) } ?? false
            }
            guard exposed else { throw TeamGatewayModelUnavailable() }
        }
        let entry = id.flatMap { id in provider.directory(root).first { $0.id == id } }
        let messages = translateResponses && operation == .messages &&
            entry.map { TeamGatewaySettings.translatesMessages(provider, $0) } == true
        if operation == .videoStatus {
            guard provider == .juapi, TeamJuAPISettings.read(root).enabled,
                  let task, task.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.:-]{0,191}$"#, options: .regularExpression) != nil else {
                throw AppFailure(message: "请提供有效的 JuAPI 视频任务 ID。")
            }
        } else {
            guard let entry else { throw AppFailure(message: "当前 API 密钥目录没有这个模型。请刷新目录。") }
            let interfaces = provider.interfaces(entry)
            let convertible = translateResponses && operation == .responses && TeamGatewaySettings.translatesResponses(provider, entry)
            guard interfaces.contains(operation) || convertible || messages else {
                let supported = interfaces.map(\.rawValue).joined(separator: "、")
                throw AppFailure(message: supported.isEmpty ? "供应商尚未声明此模型的可用接口。" : "该模型可用接口为 " + supported + "。")
            }
        }
        if operation == .search {
            guard let query = payload["query"] as? String, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AppFailure(message: "请提供要搜索的公开关键词。")
            }
        }
        if operation == .fetch {
            guard let value = payload["url"] as? String, let url = URLComponents(string: value),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
                  host.contains("."), ![".localhost", ".local", ".internal"].contains(where: host.hasSuffix),
                  url.user == nil, url.password == nil else { throw AppFailure(message: "请提供公开网页的 HTTP 或 HTTPS 地址。") }
            if let ip = IPv4Address(host) {
                let octets = Array(ip.rawValue)
                let a = octets[0], b = octets[1]
                guard a > 0, a < 224, a != 10, a != 127,
                      !(a == 169 && b == 254), !(a == 172 && (16...31).contains(b)), !(a == 192 && b == 168),
                      !(a == 100 && (64...127).contains(b)) else {
                    throw AppFailure(message: "JuAPI 网页工具只能读取公开地址。")
                }
            }
        }
        let suffix: String
        if operation == .videoStatus { suffix = operation.path + "/" + task! }
        else { suffix = (messages ? TeamAPIInterface.chat.path : operation.path).replacingOccurrences(of: "{model}", with: entry?.id ?? "") }
        let separateNetwork = provider == .juapi && [.search, .fetch].contains(operation) &&
            TeamJuAPISettings.read(root).dedicatedNetworkKey == true
        let endpoint = try provider.credential(root, network: separateNetwork)
        let origin = endpoint.base
        let target: String
        if suffix.hasPrefix("/v1beta/") {
            let base = origin.hasSuffix("/v1") ? String(origin.dropLast(3)) : origin
            target = base + suffix
        } else {
            target = origin + String(suffix.dropFirst(3))
        }
        guard let url = URL(string: target) else { throw AppFailure(message: "渠道接口地址无效。") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: [.image, .imageEdit, .gemini, .video].contains(operation) ? 360 : 150)
        request.httpMethod = operation == .videoStatus ? "GET" : "POST"
        request.setValue("Bearer " + endpoint.key, forHTTPHeaderField: "Authorization")
        if operation == .messages && !messages {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.setValue(endpoint.key, forHTTPHeaderField: "x-api-key")
        }
        var json = try messages ? TeamGatewayMessages.chatBody(payload) : payload
        if operation != .videoStatus {
            if let multipart, let contentType, let entry {
                request.setValue(contentType, forHTTPHeaderField: "Content-Type")
                request.httpBody = try TeamMultipart.replacingModel(multipart, contentType: contentType, model: entry.id)
            } else {
                if [.search, .fetch, .gemini].contains(operation) { json.removeValue(forKey: "model") }
                else { json["model"] = entry?.id ?? "" }
                if translateResponses, (operation == .chat || messages), json["reasoning_effort"] is String,
                   let entry, (provider == .deepseek || provider == .cehwa || provider == .juapi || provider.isCustom),
                   entry.family.hasPrefix("deepseek-") {
                    applyDeepSeekChatReasoning(&json)
                }
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: json)
            }
        }
        return Self(provider: provider, entry: entry, operation: operation, request: request, payload: json,
                    translatedMessages: messages ? choice : nil)
    }

    func record(_ object: [String: Any]?, root: URL, status: Int) {
        UsageRecorder(paths: provider.paths(root), model: model).record(
            usage: object?["usage"] as? [String: Any], conversation: nil,
            status: (200..<300).contains(status) ? "completed" : "failed")
    }
}

enum TeamMultipart {
    private static func modelRange(_ data: Data, contentType: String) throws -> Range<Data.Index> {
        guard let parameter = contentType.split(separator: ";").dropFirst().first(where: {
            $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("boundary=")
        }) else { throw AppFailure(message: "multipart 缺少边界。") }
        let boundary = parameter.trimmingCharacters(in: .whitespaces).dropFirst("boundary=".count)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard boundary.range(of: #"^[A-Za-z0-9'()+_,./:=?-]{1,70}$"#, options: .regularExpression) != nil else {
            throw AppFailure(message: "multipart 边界无效。")
        }
        let marker = Data(("--" + boundary).utf8), next = Data(("\r\n--" + boundary).utf8)
        let newline = Data("\r\n".utf8), divider = Data("\r\n\r\n".utf8)
        guard data.starts(with: marker) else { throw AppFailure(message: "multipart 正文未找到起始边界。") }
        var start = marker.count
        var found: Range<Data.Index>?
        while data[start...].starts(with: newline) {
            let head = start + newline.count
            guard let partEnd = data.range(of: next, in: head..<data.endIndex),
                  let headerEnd = data.range(of: divider, in: head..<partEnd.lowerBound) else {
                throw AppFailure(message: "multipart 正文不完整。")
            }
            let header = String(decoding: data[head..<headerEnd.lowerBound], as: UTF8.self)
            if let disposition = header.components(separatedBy: "\r\n").first(where: {
                $0.lowercased().hasPrefix("content-disposition:")
            }), disposition.range(of: #"(?i);\s*name="?model"?(?:;|$)"#, options: .regularExpression) != nil {
                guard found == nil, disposition.range(of: #"(?i);\s*filename\s*="#, options: .regularExpression) == nil else {
                    throw AppFailure(message: "multipart 模型字段无效。")
                }
                found = headerEnd.upperBound..<partEnd.lowerBound
            }
            start = partEnd.upperBound
        }
        guard let found, !found.isEmpty, found.count <= 220 else { throw AppFailure(message: "multipart 缺少模型 ID。") }
        return found
    }

    static func declaredModel(_ data: Data, contentType: String) throws -> String {
        String(decoding: data[try modelRange(data, contentType: contentType)], as: UTF8.self)
    }

    static func replacingModel(_ data: Data, contentType: String, model: String) throws -> Data {
        var result = data
        result.replaceSubrange(try modelRange(data, contentType: contentType), with: model.utf8)
        return result
    }
}

extension Bridge {
    func watchGatewaySetting() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .seconds(2))
        timer.setEventHandler { [self] in
            if !TeamGatewaySettings.read(libraryRoot).enabled, !journal.hasActiveRequests { exit(0) }
            journal.update { _ in }
        }
        monitor = timer
        timer.resume()
    }

    func gatewayRequest(_ connection: NWConnection, method: String, path: String, headers: [String: String], content: Data) {
        let settings = TeamGatewaySettings.read(libraryRoot)
        guard settings.enabled else {
            reply(connection, code: 503, content: Data("{\"error\":{\"message\":\"本地 API 网关已关闭\"}}".utf8)); return
        }
        if method == "GET" && path == "/v1/health" {
            let state: [String: Any] = ["service": "dora-public-api-gateway", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? PublicEdition.version,
                                       "model_selection": true, "model_management": true, "reasoning_metadata": true, "route_aliases": true,
                                       "pid": ProcessInfo.processInfo.processIdentifier]
            reply(connection, code: 200, content: try! JSONSerialization.data(withJSONObject: state)); return
        }
        if method == "GET", path == "/v1/models" || path.hasPrefix("/v1/models/") {
            let direct = TeamServiceRequest.directory(libraryRoot).filter { row in
                (row["id"] as? String).map(settings.exposes) ?? false
            }
            let rows = direct + settings.activeAliases(TeamGatewaySettings.models(libraryRoot)).map { alias, nodes, interfaces -> [String: Any] in
                let levels = nodes[0].reasoningLevels.filter { level in nodes.allSatisfy { $0.reasoningLevels.contains(level) } }
                let reasoning: [String: Any] = levels.isEmpty ? ["status": "unknown"] :
                    ["status": "declared", "supported_levels": levels]
                let modalities = nodes.map { node in
                    node.entry.inputs ?? (node.provider.supportsImages(node.entry) ? ["text", "image"] : ["text"])
                }
                return ["id": alias.id, "model": alias.id, "display_name": alias.name,
                        "object": "model", "owned_by": "token-bridge", "created": 0, "route_nodes": nodes.count,
                        "reasoning": reasoning, "input_modalities": modalities[0].filter { input in
                            modalities.allSatisfy { $0.contains(input) }
                        }, "interfaces": interfaces.map { ["id": $0.rawValue, "method": "POST", "path": $0.path, "mode": "routed"] }]
            }
            if path == "/v1/models" {
                let object: [String: Any] = ["object": "list", "data": rows]
                reply(connection, code: 200, content: try! JSONSerialization.data(withJSONObject: object))
            } else {
                let slug = String(path.dropFirst("/v1/models/".count)).removingPercentEncoding
                if let slug, let row = rows.first(where: { $0["id"] as? String == slug }) {
                    reply(connection, code: 200, content: try! JSONSerialization.data(withJSONObject: row))
                } else { unavailableGatewayModel(connection) }
            }
            return
        }
        let interface: TeamAPIInterface
        var modelInPath: String?, taskID: String?
        let countTokens = method == "POST" && path == "/v1/messages/count_tokens"
        if countTokens { interface = .messages }
        else if method == "POST", let fixed = TeamAPIInterface.allCases.first(where: { $0.path == path && $0 != .videoStatus }) {
            interface = fixed
        } else if method == "POST", let prefix = ["/v1beta/models/", "/v1/models/"].first(where: path.hasPrefix),
                  path.hasSuffix(":generateContent") {
            interface = .gemini
            modelInPath = String(path.dropFirst(prefix.count).dropLast(":generateContent".count))
        } else if method == "GET", let prefix = ["/v1/video/generations/", "/v1/tasks/"].first(where: path.hasPrefix) {
            interface = .videoStatus; taskID = String(path.dropFirst(prefix.count))
        } else {
            reply(connection, code: 404, content: Data("{\"error\":{\"message\":\"网关未开放此接口\"}}".utf8)); return
        }
        do {
            let type = headers["content-type"] ?? "application/json"
            let multipart = type.lowercased().hasPrefix("multipart/form-data")
            var body: [String: Any] = [:]
            let model: String?
            if multipart {
                guard [.imageEdit, .transcription, .translation].contains(interface) else {
                    throw AppFailure(message: "此接口需要 JSON 请求体。")
                }
                model = try TeamMultipart.declaredModel(content, contentType: type)
            } else if method == "POST" {
                guard let json = try JSONSerialization.jsonObject(with: content) as? [String: Any] else {
                    throw AppFailure(message: "请求须为 JSON 对象。")
                }
                body = json
                model = modelInPath ?? body["model"] as? String
            } else { model = nil }
            let alias: String? = model.flatMap { $0.hasPrefix("route/") ? $0 : nil }
            let choices: [String?]
            if let alias {
                guard let route = settings.activeAliases(TeamGatewaySettings.models(libraryRoot)).first(where: { $0.0.id == alias }) else {
                    throw TeamGatewayModelUnavailable()
                }
                guard route.2.contains(interface), !multipart else { throw AppFailure(message: "该路由不支持此接口。") }
                guard body["previous_response_id"] == nil, body["conversation"] == nil else {
                    throw AppFailure(message: "可切换路由需要客户端在每轮带上所需历史。")
                }
                choices = route.1.map(\.id)
            } else { choices = [model] }
            let services = try choices.map { choice -> TeamServiceRequest in
                var service = try TeamServiceRequest.prepare(root: libraryRoot, operation: interface, model: choice,
                    payload: body, multipart: multipart ? content : nil, contentType: multipart ? type : nil,
                    task: taskID, translateResponses: true, publication: settings)
                if interface == .messages && service.translatedMessages == nil {
                    for header in ["anthropic-version", "anthropic-beta"] {
                        if let value = headers[header], value.utf8.count <= 500,
                           value.range(of: #"^[A-Za-z0-9,_ .-]+$"#, options: .regularExpression) != nil {
                            service.request.setValue(value, forHTTPHeaderField: header)
                        }
                    }
                }
                if countTokens, let url = service.request.url {
                    if service.translatedMessages != nil { return service }
                    service.request.url = url.appendingPathComponent("count_tokens")
                }
                if interface == .responses, let entry = service.entry,
                   TeamGatewaySettings.translatesResponses(service.provider, entry), body["previous_response_id"] != nil {
                    throw AppFailure(message: "该渠道使用 Chat Completions。请在 input 中带上完整历史。")
                }
                return service
            }
            let usable = countTokens ? services.filter { $0.translatedMessages == nil } : services
            guard !usable.isEmpty else {
                reply(connection, code: 501, content: Data("{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"当前 Chat 渠道没有原生 Token 计数接口\"}}".utf8))
                return
            }
            sendGateway(connection, body: body, nodes: usable[...], alias: alias, conversation: UUID().uuidString)
        } catch is TeamGatewayModelUnavailable {
            unavailableGatewayModel(connection)
        } catch {
            fail(connection, message: (error as? AppFailure)?.message ?? "无法读取网关请求。")
        }
    }

    private func unavailableGatewayModel(_ connection: NWConnection) {
        let error = ["error": ["type": "invalid_request_error", "code": "model_not_found", "message": "本地 API 网关未发布此模型。"]]
        reply(connection, code: 404, content: try! JSONSerialization.data(withJSONObject: error))
    }

    private func sendGateway(_ connection: NWConnection, body: [String: Any], nodes: ArraySlice<TeamServiceRequest>,
                             alias: String?, conversation: String, fallback: Bool = false) {
        guard let service = nodes.first else { return }
        let next = nodes.dropFirst()
        let retry: (UpstreamFailure) -> Bool = { failure in
            guard !next.isEmpty, failure.safeToReconnect || [402, 429, 503, 529].contains(failure.code) else { return false }
            if case .cancelled = connection.state { return false }
            if case .failed = connection.state { return false }
            self.sendGateway(connection, body: body, nodes: next, alias: alias, conversation: conversation, fallback: true)
            return true
        }
        let reason = fallback ? "API 本地网关 · 备用节点" : "API 本地网关"
        if service.operation == .responses, let entry = service.entry,
           TeamGatewaySettings.translatesResponses(service.provider, entry) {
            externalAPI(connection, original: body, suffix: "/responses", headers: [:], requested: alias ?? service.route,
                        provider: service.provider, entry: entry, conversation: conversation, reason: reason,
                        gatewayFallback: next.isEmpty ? nil : retry)
        } else {
            Task { await forwardGateway(connection, service: service, alias: alias, reason: reason, retry: retry) }
        }
    }

    func forwardGateway(_ connection: NWConnection, service: TeamServiceRequest, alias: String?, reason: String,
                        retry: @escaping (UpstreamFailure) -> Bool) async {
        let routing = RouteEvent(requestedModel: alias ?? service.route, model: service.model, provider: service.provider.displayName(libraryRoot),
            destination: "api", operation: service.operation.rawValue, phase: "connecting", reason: reason)
        var event = routing; event.providerID = service.provider.id; event.billing = service.provider.displayName(libraryRoot)
        event.role = "gateway"
        event.reasoningEffort = gatewayEffort(service.payload)
        journal.record(event)
        let configuration = externalAPISessionConfiguration()
        configuration.timeoutIntervalForRequest = service.request.timeoutInterval
        let session = URLSession(configuration: configuration, delegate: ServiceRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        connection.stateUpdateHandler = { state in
            if case .cancelled = state { session.invalidateAndCancel() }
            if case .failed = state { session.invalidateAndCancel() }
        }
        var opened = false
        var metrics: [String: Any]?
        var httpCode = 502
        func switchNode(_ failure: UpstreamFailure) -> Bool {
            var ended = event
            ended.phase = "failed"; ended.http = failure.code
            ended.reason = "网关节点失败，尝试备用节点"
            guard retry(failure) else { return false }
            journal.record(ended)
            return true
        }
        do {
            if service.payload["stream"] as? Bool == true {
                let (bytes, response) = try await session.bytes(for: service.request)
                let http = response as? HTTPURLResponse
                httpCode = http?.statusCode ?? 502
                if !(200..<300).contains(httpCode), switchNode(.response(code: httpCode, data: Data())) { return }
                let mime = http?.value(forHTTPHeaderField: "Content-Type") ?? "application/json"
                if (200..<300).contains(httpCode), mime.lowercased().contains("text/event-stream") {
                    try await sendGatewayData(Data("HTTP/1.1 \(httpCode) OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n".utf8), to: connection)
                    opened = true; event.phase = "streaming"; journal.record(event)
                    if let target = service.translatedMessages {
                        var translator = TeamGatewayMessageStream(model: alias ?? target)
                        for try await line in bytes.lines {
                            guard line.hasPrefix("data:") else { continue }
                            let body = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                            if body == "[DONE]" { break }
                            guard let chunk = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] else { continue }
                            let output = try translator.events(chunk)
                            if !output.isEmpty { try await sendGatewayData(output, to: connection) }
                        }
                        try await sendGatewayData(translator.finish(), to: connection)
                        metrics = ["usage": translator.metrics as Any? ?? NSNull()]
                    } else {
                        var frame = Data(), line = Data()
                        for try await byte in bytes {
                            frame.append(byte); line.append(byte)
                            if byte == 10 {
                                if line.starts(with: Data("data:".utf8)),
                                   let object = (try? JSONSerialization.jsonObject(with: line.dropFirst(5))) as? [String: Any] {
                                    metrics = object["response"] as? [String: Any] ?? (object["usage"] != nil ? object : metrics)
                                }
                                line.removeAll(keepingCapacity: true)
                            }
                            if byte == 10 || frame.count == 8192 {
                                try await sendGatewayData(frame, to: connection)
                                frame.removeAll(keepingCapacity: true)
                            }
                        }
                        if !frame.isEmpty { try await sendGatewayData(frame, to: connection) }
                    }
                    connection.cancel()
                } else {
                    var data = Data()
                    for try await byte in bytes { data.append(byte) }
                    metrics = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    try emitGatewayResult(connection, code: httpCode, mime: mime, data: data, service: service, alias: alias)
                }
            } else {
                let (data, response) = try await session.data(for: service.request)
                let http = response as? HTTPURLResponse
                httpCode = http?.statusCode ?? 502
                if !(200..<300).contains(httpCode), switchNode(.response(code: httpCode, data: data)) { return }
                metrics = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                try emitGatewayResult(connection, code: httpCode, mime: http?.value(forHTTPHeaderField: "Content-Type") ?? "",
                                      data: data, service: service, alias: alias)
            }
            event.phase = (200..<300).contains(httpCode) ? "completed" : "failed"
            event.http = httpCode; event.tokens = (metrics?["usage"] as? [String: Any]).flatMap(TokenUsage.init)
            service.record(metrics, root: libraryRoot, status: httpCode)
        } catch {
            let safe: Set<URLError.Code> = [.cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet]
            if !opened, let error = error as? URLError, safe.contains(error.code),
               switchNode(UpstreamFailure(code: 502, reason: "未建立连接", safeToReconnect: true)) { return }
            event.phase = opened ? "interrupted" : "failed"; event.http = httpCode
            event.reason = "上游连接中断，网关未重复提交。"
            if opened {
                if service.translatedMessages != nil {
                    let failed = Data("event: error\ndata: {\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"网关回传中断\"}}\n\n".utf8)
                    try? await sendGatewayData(failed, to: connection)
                }
                connection.cancel()
            }
            else if service.provider == .cehwa { fail(connection, message: "词花连接中断；请求可能已计次，Team 未重新提交。") }
            else { reply(connection, code: 502, content: Data("{\"error\":{\"message\":\"上游连接中断\"}}".utf8)) }
        }
        journal.record(event)
    }

    private func emitGatewayResult(_ connection: NWConnection, code: Int, mime: String, data: Data,
                                   service: TeamServiceRequest, alias: String?) throws {
        let header = mime.contains("\r") || mime.contains("\n") || mime.isEmpty ? "application/json" : mime
        if (300..<400).contains(code) {
            reply(connection, code: service.provider == .cehwa ? 400 : 502,
                  content: Data("{\"error\":{\"message\":\"上游要求更换地址，网关未转发凭据\"}}".utf8)); return
        }
        if !(200..<300).contains(code) {
            let object: [String: Any] = ["error": ["type": "upstream_error", "message": service.failure(code), "upstream_status": code]]
            let status = service.provider == .cehwa && ([408, 409, 429].contains(code) || code >= 500) ? 400 : code
            reply(connection, code: status, content: try! JSONSerialization.data(withJSONObject: object)); return
        }
        if let target = service.translatedMessages,
           let raw = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let object = try TeamGatewayMessages.response(raw, model: alias ?? target)
            reply(connection, code: code, content: try JSONSerialization.data(withJSONObject: object))
        } else { reply(connection, code: code, content: data, contentType: header) }
    }

    private func sendGatewayData(_ data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (result: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { result.resume(throwing: error) } else { result.resume() }
            })
        }
    }
}
