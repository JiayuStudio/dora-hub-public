import Foundation

enum TeamGatewayMessages {
    static func chatBody(_ body: [String: Any]) throws -> [String: Any] {
        guard let messages = body["messages"] as? [[String: Any]] else {
            throw AppFailure(message: "Anthropic 请求缺少 messages。")
        }
        var result: [String: Any] = [:]
        for field in ["temperature", "top_p", "stream", "max_tokens"] { result[field] = body[field] }
        if let stop = body["stop_sequences"] { result["stop"] = stop }
        var history: [[String: Any]] = []
        if let system = body["system"] as? String {
            history.append(["role":"system","content":system])
        } else if let system = body["system"] as? [[String: Any]] {
            history.append(["role":"system","content":system.compactMap { $0["text"] as? String }.joined(separator: "\n")])
        }
        for message in messages {
            guard let role = message["role"] as? String, ["assistant","user"].contains(role) else {
                throw AppFailure(message: "Anthropic 消息角色无效。")
            }
            if let text = message["content"] as? String { history.append(["role":role,"content":text]); continue }
            guard let parts = message["content"] as? [[String: Any]] else { throw AppFailure(message:"Anthropic 消息内容无效。") }
            var content: [[String: Any]] = [], calls: [[String: Any]] = []
            for part in parts {
                switch part["type"] as? String {
                case "text":
                    if let text = part["text"] as? String { content.append(["type":"text","text":text]) }
                case "image":
                    guard let source = part["source"] as? [String: Any] else { throw AppFailure(message:"缺少图片来源。") }
                    let url: String?
                    if source["type"] as? String == "base64", let mime = source["media_type"] as? String,
                       let image = source["data"] as? String { url = "data:\(mime);base64,\(image)" }
                    else { url = source["url"] as? String }
                    guard let url else { throw AppFailure(message:"图片来源暂不支持。") }
                    content.append(["type":"image_url","image_url":["url":url]])
                case "tool_use":
                    guard let id = part["id"] as? String, let name = part["name"] as? String,
                          let input = part["input"] as? [String: Any] else { throw AppFailure(message:"工具请求不完整。") }
                    let args = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self)
                    calls.append(["id":id,"type":"function","function":["name":name,"arguments":args]])
                case "tool_result":
                    guard let id = part["tool_use_id"] as? String else { throw AppFailure(message:"工具回执缺少 ID。") }
                    if let text = part["content"] as? String {
                        history.append(["role":"tool","tool_call_id":id,"content":text])
                    } else if let blocks = part["content"] as? [[String: Any]],
                              blocks.allSatisfy({ $0["type"] as? String == "text" }) {
                        history.append(["role":"tool","tool_call_id":id,"content":blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")])
                    } else { throw AppFailure(message:"此转译接口只支持文本工具回执。") }
                case "thinking", "redacted_thinking":
                    continue
                default: throw AppFailure(message:"此 Chat 渠道无法转译消息中的内容类型。")
                }
            }
            if !content.isEmpty || !calls.isEmpty {
                let textOnly = content.allSatisfy { $0["type"] as? String == "text" }
                let value: Any = textOnly ? content.compactMap { $0["text"] as? String }.joined(separator: "\n") : content
                var row: [String: Any] = ["role":role,"content":value]
                if !calls.isEmpty { row["tool_calls"] = calls }
                history.append(row)
            }
        }
        result["messages"] = history
        if let tools = body["tools"] as? [[String: Any]] {
            result["tools"] = try tools.map { tool -> [String: Any] in
                guard let name = tool["name"] as? String, let schema = tool["input_schema"] as? [String: Any] else {
                    throw AppFailure(message:"此 Chat 渠道支持客户端函数工具。")
                }
                return ["type":"function","function":["name":name,"description":tool["description"] as? String ?? "","parameters":schema]]
            }
        }
        if let choice = body["tool_choice"] as? [String: Any] {
            switch choice["type"] as? String {
            case "auto": result["tool_choice"] = "auto"
            case "any": result["tool_choice"] = "required"
            case "none": result["tool_choice"] = "none"
            case "tool":
                if let name = choice["name"] as? String { result["tool_choice"] = ["type":"function","function":["name":name]] }
            default: break
            }
            if choice["disable_parallel_tool_use"] as? Bool == true { result["parallel_tool_calls"] = false }
        }
        if let effort = (body["output_config"] as? [String: Any])?["effort"] as? String,
           ["low","medium","high","max"].contains(effort) { result["reasoning_effort"] = effort }
        return result
    }

    static func usage(_ metrics: [String: Any]?) -> [String: Int64] {
        let parsed = metrics.flatMap(TokenUsage.init)
        return ["input_tokens":parsed?.input ?? 0,"output_tokens":parsed?.output ?? 0]
    }

    static func reason(_ raw: String?, hasTools: Bool) -> String {
        if raw == "length" { return "max_tokens" }
        return hasTools || raw == "tool_calls" ? "tool_use" : "end_turn"
    }

    static func response(_ raw: [String: Any], model: String) throws -> [String: Any] {
        guard let choice = (raw["choices"] as? [[String: Any]])?.first,
              let message = choice["message"] as? [String: Any] else { throw AppFailure(message:"模型未返回有效的 Chat 消息。") }
        var content: [[String: Any]] = []
        if let text = message["content"] as? String, !text.isEmpty { content.append(["type":"text","text":text]) }
        let calls = message["tool_calls"] as? [[String: Any]] ?? []
        for call in calls {
            guard let id = call["id"] as? String, let fn = call["function"] as? [String: Any],
                  let name = fn["name"] as? String, let args = fn["arguments"] as? String,
                  let input = try JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: Any] else {
                throw AppFailure(message:"模型返回的工具参数不是完整的 JSON 对象。")
            }
            content.append(["type":"tool_use","id":id,"name":name,"input":input])
        }
        return ["id":"msg_" + UUID().uuidString,"type":"message","role":"assistant","model":model,
                "content":content,"stop_reason":reason(choice["finish_reason"] as? String, hasTools:!calls.isEmpty),
                "stop_sequence":NSNull(),"usage":usage(raw["usage"] as? [String: Any])]
    }
}

struct TeamGatewayMessageStream {
    let model: String
    var metrics: [String: Any]?
    private var started = false
    private var blocks = 0
    private var textBlock: Int?
    private var tools: [Int: Int] = [:]
    private var toolArguments: [Int: String] = [:]
    private var stop: String?

    mutating func events(_ raw: [String: Any]) throws -> Data {
        if let usage = raw["usage"] as? [String: Any] { metrics = usage }
        guard let choice = (raw["choices"] as? [[String: Any]])?.first else { return Data() }
        var events = Data()
        if !started {
            started = true
            events += try packet("message_start", ["message":["id":"msg_" + UUID().uuidString,"type":"message",
              "role":"assistant","model":model,"content":[],"stop_reason":NSNull(),"stop_sequence":NSNull(),
              "usage":TeamGatewayMessages.usage(metrics)]])
        }
        let delta = choice["delta"] as? [String: Any] ?? [:]
        if let text = delta["content"] as? String, !text.isEmpty {
            if textBlock == nil {
                textBlock = blocks; blocks += 1
                events += try packet("content_block_start", ["index":textBlock!,"content_block":["type":"text","text":""]])
            }
            events += try packet("content_block_delta", ["index":textBlock!,"delta":["type":"text_delta","text":text]])
        }
        for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
            guard let key = call["index"] as? Int, let fn = call["function"] as? [String: Any] else { continue }
            if tools[key] == nil {
                guard let id = call["id"] as? String, let name = fn["name"] as? String, !name.isEmpty else {
                    throw AppFailure(message:"工具流缺少名称或 ID。")
                }
                tools[key] = blocks; blocks += 1
                events += try packet("content_block_start", ["index":tools[key]!,"content_block":["type":"tool_use","id":id,"name":name,"input":[:]]])
            }
            if let args = fn["arguments"] as? String, !args.isEmpty {
                toolArguments[key, default: ""] += args
            }
        }
        if let finish = choice["finish_reason"] as? String { stop = finish }
        return events
    }

    func finish() throws -> Data {
        guard started, let stop else { throw AppFailure(message:"模型流未返回完整终态。") }
        var events = Data()
        for (key, index) in tools.sorted(by: { $0.value < $1.value }) {
            let args = toolArguments[key] ?? "{}"
            guard (try? JSONSerialization.jsonObject(with: Data(args.utf8))) is [String: Any] else {
                throw AppFailure(message:"模型返回的工具参数不是完整的 JSON 对象。")
            }
            events += try packet("content_block_delta", ["index":index,"delta":["type":"input_json_delta","partial_json":args]])
        }
        for index in 0..<blocks { events += try packet("content_block_stop",["index":index]) }
        events += try packet("message_delta",["delta":["stop_reason":TeamGatewayMessages.reason(stop, hasTools:!tools.isEmpty),
            "stop_sequence":NSNull()],"usage":TeamGatewayMessages.usage(metrics)])
        events += try packet("message_stop",[:])
        return events
    }

    private func packet(_ kind: String, _ fields: [String: Any]) throws -> Data {
        var body = fields
        body["type"] = kind
        return Data("event: \(kind)\ndata: ".utf8) + (try JSONSerialization.data(withJSONObject:body)) + Data("\n\n".utf8)
    }
}
