import Foundation
import CryptoKit

struct MappedTool {
    let name: String
    let namespace: String?
    let custom: Bool
    var discovery = false
    static let search = Self(name: "team_discover_tools", namespace: nil, custom: false, discovery: true)
    var upstream: String {
        let qualified = namespace.map { $0 + "__" + name } ?? name
        if qualified.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) != nil { return qualified }
        let alias = SHA256.hash(data: Data(qualified.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return "team_tool_" + alias
    }
    func searchItem(callID: String, arguments: String, status: String) throws -> [String: Any] {
        guard let fields = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any] else {
            throw AppFailure(message: "工具搜索参数必须是 JSON 对象。")
        }
        return ["type": "tool_search_call", "execution": "client", "id": "tsc_" + UUID().uuidString,
                "call_id": callID, "arguments": fields, "status": status]
    }
    static func resolve(_ name: String, in mapping: [String: Self]) -> Self? {
        if let exact = mapping[name] { return exact }
        if name == "tool_search", let discovery = mapping[Self.search.upstream], discovery.discovery { return discovery }
        let matches = mapping.values.filter { tool in
            guard !tool.discovery else { return false }
            if name == tool.name { return true }
            if let namespace = tool.namespace { return name == namespace + "." + tool.name || name == namespace + "::" + tool.name }
            return false
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

// Responses 的工具选择只接收 name 和 type。用平铺定义传递指定工具，
// 收到调用后再恢复 Codex 的命名空间。
func forceNamespacedResponseTool(_ body: inout [String: Any]) throws -> MappedTool? {
    guard let choice = body["tool_choice"] as? [String: Any], let name = choice["name"] as? String,
          let namespace = choice["namespace"] as? String, let kind = choice["type"] as? String,
          ["function", "custom"].contains(kind) else { return nil }
    var tools = body["tools"] as? [[String: Any]] ?? []
    guard let slot = tools.firstIndex(where: { $0["type"] as? String == "namespace" && $0["name"] as? String == namespace }),
          var children = tools[slot]["tools"] as? [[String: Any]],
          let index = children.firstIndex(where: { $0["type"] as? String == kind && $0["name"] as? String == name }) else {
        throw AppFailure(message: "指定的工具未在本次请求声明。")
    }
    let mapped = MappedTool(name: name, namespace: namespace, custom: kind == "custom")
    var selected = children.remove(at: index)
    selected["name"] = mapped.upstream
    if children.isEmpty { tools.remove(at: slot) }
    else { tools[slot]["tools"] = children }
    guard !tools.contains(where: { $0["name"] as? String == mapped.upstream }) else {
        throw AppFailure(message: "指定工具在兼容接口重名。")
    }
    tools.append(selected)
    body["tools"] = tools
    body["tool_choice"] = ["type": kind, "name": mapped.upstream]
    return mapped
}

final class NamespacedResponseTool {
    let mapped: MappedTool
    private var lines = Data()
    init(_ mapped: MappedTool) { self.mapped = mapped }

    private func restore(_ object: [String: Any]) -> [String: Any] {
        func item(_ value: [String: Any]) -> [String: Any] {
            guard ["function_call", "custom_tool_call"].contains(value["type"] as? String ?? ""),
                  value["name"] as? String == mapped.upstream else { return value }
            var result = value
            result["name"] = mapped.name
            result["namespace"] = mapped.namespace
            return result
        }
        var result = object
        if let output = result["output"] as? [[String: Any]] { result["output"] = output.map(item) }
        if let value = result["item"] as? [String: Any] { result["item"] = item(value) }
        if let response = result["response"] as? [String: Any], let output = response["output"] as? [[String: Any]] {
            var restored = response
            restored["output"] = output.map(item)
            result["response"] = restored
        }
        return result
    }
    func response(_ data: Data) throws -> Data {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        return try JSONSerialization.data(withJSONObject: restore(object))
    }
    func stream(_ data: Data) throws -> Data {
        lines.append(data)
        var result = Data()
        while let end = lines.firstIndex(of: 10) {
            let line = lines[..<end]
            if line.starts(with: Data("data:".utf8)),
               let object = try? JSONSerialization.jsonObject(with: line.dropFirst(5)) as? [String: Any] {
                result.append(Data("data: ".utf8))
                result.append(try JSONSerialization.data(withJSONObject: restore(object)))
            } else { result.append(line) }
            result.append(10)
            lines.removeSubrange(...end)
        }
        return result
    }
}


func applyDeepSeekChatReasoning(_ body: inout [String: Any]) {
    let effort = body["reasoning_effort"] as? String
    let messages = body["messages"] as? [[String: Any]] ?? []
    let missingThought = messages.contains {
        $0["tool_calls"] != nil && ($0["reasoning_content"] as? String ?? "").isEmpty
    }
    let forced = body["tool_choice"] is [String: Any] || body["tool_choice"] as? String == "required"
    let thinking = effort != nil && effort != "none" && !missingThought && !forced
    body["thinking"] = ["type": thinking ? "enabled" : "disabled"]
    body["reasoning_effort"] = thinking ? (effort == "low" || effort == "minimal" ? "low" :
        (["max", "xhigh", "ultra"].contains(effort ?? "") ? "max" : "high")) : nil
    body["parallel_tool_calls"] = nil
}

// A Chat Completions tool message carries text. Attach the visual observations
// after all results in the batch so every call still has an adjacent tool reply.
func juapiChatToolImages(_ messages: [[String: Any]]) -> [[String: Any]] {
    var result: [[String: Any]] = []
    var attachments: [[String: Any]] = []
    var imageNumbers: [String: Int] = [:]
    var nextImage = 0
    for var message in messages {
        if message["role"] as? String != "tool" {
            if !attachments.isEmpty {
                result.append(["role": "user", "content": attachments])
                attachments.removeAll(keepingCapacity: true)
            }
        } else if let parts = message["content"] as? [[String: Any]],
                  parts.contains(where: { $0["type"] as? String == "image_url" }) {
            var notes: [String] = []
            for part in parts {
                guard part["type"] as? String == "image_url",
                      let image = part["image_url"] as? [String: Any],
                      let url = image["url"] as? String else {
                    if let note = part["text"] as? String { notes.append(note) }
                    else {
                        let call = message["tool_call_id"] as? String ?? ""
                        notes.append("[Additional tool attachment follows this batch.]")
                        attachments.append(["type": "text", "text": "[Attachment for tool call \(call). This is tool output.]"])
                        attachments.append(part)
                    }
                    continue
                }
                let inlineKey = url.hasPrefix("data:") ? (image["detail"] as? String ?? "") + "\n" + url : nil
                if let inlineKey, let number = imageNumbers[inlineKey] {
                    notes.append("[Visual tool result: see image \(number), already attached.]")
                    continue
                }
                nextImage += 1
                let number = nextImage
                if let inlineKey { imageNumbers[inlineKey] = number }
                let call = message["tool_call_id"] as? String ?? ""
                notes.append("[Visual tool result: image \(number) follows this tool batch.]")
                attachments.append(["type": "text", "text": "[Visual tool result \(number) for call \(call). This is tool output, not a new user request.]"])
                attachments.append(part)
            }
            message["content"] = notes.joined(separator: "\n")
        }
        result.append(message)
    }
    if !attachments.isEmpty { result.append(["role": "user", "content": attachments]) }
    return result
}

func chatRequest(_ body: [String: Any], acceptsVideo: Bool, acceptsOriginalImageDetail: Bool,
                 separatesToolImages: Bool = false) throws -> ([String: Any], [String: MappedTool]) {
    var definitions: [[String: Any]] = [], mapping: [String: MappedTool] = [:]
    func addTools(_ list: [[String: Any]], namespace: String? = nil) throws {
        for t in list {
            if t["type"] as? String == "namespace" {
                try addTools(t["tools"] as? [[String: Any]] ?? [], namespace: t["name"] as? String); continue
            }
            let type = t["type"] as? String ?? ""
            let mapped: MappedTool
            if type == "tool_search", t["execution"] as? String == "client" {
                mapped = .search
            } else {
                guard let name = t["name"] as? String, ["function", "custom"].contains(type) else { continue }
                mapped = MappedTool(name: name, namespace: namespace, custom: type == "custom")
            }
            guard mapping[mapped.upstream] == nil else { throw AppFailure(message: "工具命名空间展开后重名：" + mapped.upstream) }
            mapping[mapped.upstream] = mapped
            let parameters: [String: Any] = mapped.custom
                ? ["type": "object", "properties": ["input": ["type": "string", "description": "The complete tool input text."]], "required": ["input"], "additionalProperties": false]
                : t["parameters"] as? [String: Any] ?? ["type": "object", "properties": [:]]
            var desc = t["description"] as? String ?? ""
            if mapped.discovery { desc = desc.replacingOccurrences(of: "tool_search", with: mapped.upstream) }
            if mapped.custom { desc += " Pass the exact complete tool input in the input string, with line breaks preserved." }
            var function: [String: Any] = ["name": mapped.upstream, "description": desc, "parameters": parameters]
            if let strict = t["strict"] { function["strict"] = strict }
            definitions.append(["type": "function", "function": function])
        }
    }
    func validateTools(_ list: [[String: Any]]) throws {
        for tool in list {
            if ["web_search", "web_search_preview"].contains(tool["type"] as? String ?? "") {
                if (body["tool_choice"] as? [String: Any])?["type"] as? String == tool["type"] as? String || body["tool_choice"] as? String == "required" {
                    throw AppFailure(message: "此兼容接口不支持强制调用 OpenAI 原生联网工具")
                }
                // Optional tools are capabilities, not an instruction to execute a search.
                // Advertise only supported tools; explicit search calls still fail below.
                continue
            }
            guard let type = tool["type"] as? String,
                  ["function", "custom", "namespace"].contains(type) ||
                    (type == "tool_search" && tool["execution"] as? String == "client") else {
                throw AppFailure(message: "此 API 协议不支持原生工具：" + (tool["type"] as? String ?? "未知类型"))
            }
            if type == "namespace" { try validateTools(tool["tools"] as? [[String: Any]] ?? []) }
        }
    }
    try validateTools(body["tools"] as? [[String: Any]] ?? [])
    try addTools(body["tools"] as? [[String: Any]] ?? [])
    func content(_ value: Any?) throws -> Any {
        if let text = value as? String { return text }
        var parts: [[String: Any]] = []
        for part in value as? [[String: Any]] ?? [] {
            if acceptsVideo, apiVideoPart(part), let url = apiVideoURL(part) {
                parts.append(["type": "video_url", "video_url": ["url": url]])
                continue
            }
            switch part["type"] as? String {
            case "input_text", "output_text", "text": parts.append(["type": "text", "text": part["text"] as? String ?? ""])
            case "input_audio": parts.append(part)
            case "video_url": parts.append(part)
            case "input_video":
                guard let url = part["video_url"] as? String else { throw AppFailure(message: "视频兼容接口需要内联内容或 HTTPS 地址。") }
                parts.append(["type": "video_url", "video_url": ["url": url]])
            case "input_file":
                guard let data = part["file_data"] as? String else { throw AppFailure(message: "跨供应商文件需要内联内容，不使用其他服务的专属 file_id。") }
                parts.append(["type": "file", "file": ["file_data": data, "filename": part["filename"] ?? "attachment.pdf"]])
            case "input_image":
                guard let url = part["image_url"] as? String else { throw AppFailure(message: "兼容接口需要可传递的图像 URL 或内联图像，不能跨供应商读取 file_id。") }
                var image: [String: Any] = ["url": url]
                if let detail = part["detail"] as? String {
                    image["detail"] = detail == "original" && !acceptsOriginalImageDetail ? "high" : detail
                }
                parts.append(["type": "image_url", "image_url": image])
            default: throw AppFailure(message: "所选 Chat Completions 接口无法转换输入内容类型：" + (part["type"] as? String ?? "未知"))
            }
        }
        if parts.allSatisfy({ $0["type"] as? String == "text" }) { return parts.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        return parts
    }
    var messages: [[String: Any]] = [], reasoning = ""
    if let instructions = body["instructions"] as? String, !instructions.isEmpty { messages.append(["role": "system", "content": instructions]) }
    let input: [[String: Any]]
    if let text = body["input"] as? String { input = [["role": "user", "content": text]] }
    else { input = body["input"] as? [[String: Any]] ?? [] }
    for item in input {
        switch item["type"] as? String ?? "message" {
        case "reasoning":
            reasoning = ((item["content"] as? [[String: Any]]) ?? (item["summary"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
        case "function_call", "custom_tool_call", "tool_search_call":
            let discovery = item["type"] as? String == "tool_search_call"
            let custom = item["type"] as? String == "custom_tool_call"
            let mapped = discovery ? MappedTool.search : MappedTool(name: item["name"] as? String ?? "",
                namespace: item["namespace"] as? String, custom: custom)
            let upstream = mapped.upstream
            let arguments: String
            if discovery || custom {
                let fields = discovery ? item["arguments"] as? [String: Any] ?? [:] : ["input": item["input"] as? String ?? ""]
                arguments = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
            } else { arguments = item["arguments"] as? String ?? "{}" }
            let call: [String: Any] = ["id": item["call_id"] as? String ?? "", "type": "function", "function": ["name": upstream, "arguments": arguments]]
            if messages.last?["role"] as? String == "assistant", var calls = messages.last?["tool_calls"] as? [[String: Any]] {
                calls.append(call); messages[messages.count - 1]["tool_calls"] = calls
            } else {
                var message: [String: Any] = ["role": "assistant", "content": NSNull(), "tool_calls": [call]]
                if !reasoning.isEmpty { message["reasoning_content"] = reasoning; reasoning = "" }
                messages.append(message)
            }
        case "function_call_output", "custom_tool_call_output":
            let output = item["output"]
            messages.append(["role": "tool", "tool_call_id": item["call_id"] as? String ?? "", "content": try content(output)])
        case "tool_search_output":
            let names = (item["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            let output = String(decoding: try JSONSerialization.data(withJSONObject: names), as: UTF8.self)
            messages.append(["role": "tool", "tool_call_id": item["call_id"] as? String ?? "", "content": output])
        case "message":
            let role = item["role"] as? String ?? "user"
            var message: [String: Any] = ["role": role == "developer" ? "system" : role]
            message["content"] = try content(item["content"])
            if role == "assistant", !reasoning.isEmpty { message["reasoning_content"] = reasoning; reasoning = "" }
            messages.append(message)
        default: throw AppFailure(message: "当前兼容接口不支持输入类型：" + (item["type"] as? String ?? "未知"))
        }
    }
    let stream = body["stream"] as? Bool ?? false
    let projected = separatesToolImages ? juapiChatToolImages(messages) : messages
    var request: [String: Any] = ["model": body["model"] ?? "", "messages": projected, "stream": stream]
    if stream { request["stream_options"] = ["include_usage": true] }
    if let choice = body["tool_choice"] as? [String: Any], choice["type"] as? String == "allowed_tools" {
        let allowed = Set((choice["tools"] as? [[String: Any]] ?? []).compactMap { tool -> String? in
            if tool["type"] as? String == "tool_search" { return MappedTool.search.upstream }
            return (tool["name"] as? String).map {
                MappedTool(name: $0, namespace: tool["namespace"] as? String, custom: false).upstream
            }
        })
        mapping = mapping.filter { allowed.contains($0.key) }
        definitions = definitions.filter {
            ((($0["function"] as? [String: Any])?["name"]) as? String).map(allowed.contains) == true
        }
        if choice["mode"] as? String == "required", definitions.isEmpty {
            throw AppFailure(message: "指定范围内没有所选 API 可调用的工具。")
        }
        if !definitions.isEmpty { request["tool_choice"] = choice["mode"] as? String == "required" ? "required" : "auto" }
    }
    if !definitions.isEmpty { request["tools"] = definitions }
    if let max = body["max_output_tokens"] { request["max_tokens"] = max }
    for key in ["temperature", "top_p", "parallel_tool_calls", "stop", "seed", "frequency_penalty", "presence_penalty", "logit_bias", "logprobs", "top_logprobs", "service_tier"] {
        if let value = body[key] { request[key] = value }
    }
    if let effort = (body["reasoning"] as? [String: Any])?["effort"] { request["reasoning_effort"] = effort }
    if let text = body["text"] as? [String: Any] {
        if let verbosity = text["verbosity"] { request["verbosity"] = verbosity }
        if let format = text["format"] as? [String: Any] {
            if format["type"] as? String == "json_schema" {
                var schema = format; schema.removeValue(forKey: "type")
                request["response_format"] = ["type": "json_schema", "json_schema": schema]
            } else { request["response_format"] = format }
        }
    }
    if let choice = body["tool_choice"] as? String, ["auto", "none", "required"].contains(choice), !definitions.isEmpty { request["tool_choice"] = choice }
    if let choice = body["tool_choice"] as? [String: Any],
       let qualified = (choice["type"] as? String == "tool_search" ? MappedTool.search.upstream :
            (choice["name"] as? String).map { MappedTool(name: $0, namespace: choice["namespace"] as? String, custom: false).upstream }) {
        guard mapping[qualified] != nil else { throw AppFailure(message: "指定工具未提供给所选接口：" + qualified) }
        request["tool_choice"] = ["type": "function", "function": ["name": qualified]]
    }
    return (request, mapping)
}

// 参数只接受完整对象。损坏的载荷不进入调用事件或错误文本。
struct ChatToolArgumentError: Error {
    let truncated: Bool
    var message: String {
        let cause = truncated ? "模型达到输出上限，工具参数被截断。" : "模型返回的工具参数不是完整的 JSON 对象。"
        return cause + " 本批工具未提交，请在原对话继续未完成的步骤。"
    }
}

private func chatToolArgumentText(_ value: Any?) throws -> String {
    if let text = value as? String { return text }
    if let object = value as? [String: Any] {
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    if value == nil || value is NSNull { return "" }
    throw ChatToolArgumentError(truncated: false)
}

func responsesObject(_ upstream: [String: Any], model: String, mapping: [String: MappedTool], validateToolArguments: Bool = false) throws -> [String: Any] {
    guard let choice = (upstream["choices"] as? [[String: Any]])?.first, let message = choice["message"] as? [String: Any] else {
        throw AppFailure(message: "服务返回的对话格式无法识别。")
    }
    var output: [[String: Any]] = []
    if let reasoning = message["reasoning_content"] as? String, !reasoning.isEmpty {
        output.append(["type": "reasoning", "id": "rs_" + UUID().uuidString, "summary": [["type": "summary_text", "text": reasoning]]])
    }
    if let text = message["content"] as? String, !text.isEmpty {
        if !mapping.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<｜DSML｜function_calls>") {
            throw AppFailure(message: "服务把 DSML 工具指令作为正文返回，未生成结构化工具调用；该文本不会执行。")
        }
        output.append(["type": "message", "id": "msg_" + UUID().uuidString, "role": "assistant", "status": "completed", "content": [["type": "output_text", "text": text, "annotations": []]]])
    }
    let calls = message["tool_calls"] as? [[String: Any]] ?? []
    let incomplete = choice["finish_reason"] as? String == "length"
    if validateToolArguments && !calls.isEmpty {
        if incomplete { throw ChatToolArgumentError(truncated: true) }
        let finish = choice["finish_reason"] as? String
        guard finish == "tool_calls" || finish == "stop" else {
            throw AppFailure(message: "工具调用响应未完整结束。本批工具未提交，请在原对话继续。")
        }
    }
    for call in calls {
        guard let function = call["function"] as? [String: Any], let name = function["name"] as? String,
              let mapped = MappedTool.resolve(name, in: mapping) else {
            throw AppFailure(message: "服务返回了未知工具调用。")
        }
        var arguments = function["arguments"] as? String ?? "{}"
        if validateToolArguments {
            let text = try chatToolArgumentText(function["arguments"])
            arguments = text.isEmpty ? "{}" : text
            guard (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) is [String: Any] else {
                throw ChatToolArgumentError(truncated: false)
            }
        }
        if mapped.discovery {
            guard let callID = call["id"] as? String, !callID.isEmpty else { throw AppFailure(message: "工具搜索缺少调用 ID。") }
            output.append(try mapped.searchItem(callID: callID, arguments: arguments, status: "completed"))
            continue
        }
        var item: [String: Any] = ["type": mapped.custom ? "custom_tool_call" : "function_call",
            "id": (mapped.custom ? "ctc_" : "fc_") + UUID().uuidString,
            "call_id": call["id"] ?? UUID().uuidString, "name": mapped.name, "status": "completed"]
        if let namespace = mapped.namespace { item["namespace"] = namespace }
        if mapped.custom {
            let parsed = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]
            guard let text = parsed?["input"] as? String else { throw AppFailure(message: "工具输入格式不正确。") }
            item["input"] = text
        } else { item["arguments"] = arguments }
        output.append(item)
    }
    if choice["finish_reason"] as? String == "tool_calls", (message["tool_calls"] as? [[String: Any]] ?? []).isEmpty {
        throw AppFailure(message: "服务声明调用工具，但未返回结构化 tool_calls。")
    }
    let usage = upstream["usage"] as? [String: Any]
    var result: [String: Any] = ["id": "resp_" + UUID().uuidString, "object": "response", "created_at": Int(Date().timeIntervalSince1970),
        "model": model, "status": incomplete ? "incomplete" : "completed", "output": output,
        "error": NSNull(), "incomplete_details": incomplete ? ["reason": "max_output_tokens"] : NSNull(), "usage": NSNull()]
    if let usage {
        var normalized = usage
        normalized["input_tokens"] = usage["prompt_tokens"]; normalized["output_tokens"] = usage["completion_tokens"]
        normalized["input_tokens_details"] = usage["prompt_tokens_details"]; normalized["output_tokens_details"] = usage["completion_tokens_details"]
        result["usage"] = normalized
    }
    return result
}

func responseEvents(_ response: [String: Any]) throws -> Data {
    var result = Data(), sequence = 0
    func emit(_ type: String, _ fields: [String: Any]) throws {
        var event = fields; event["type"] = type; event["sequence_number"] = sequence; sequence += 1
        result.append(Data("event: \(type)\ndata: ".utf8))
        result.append(try JSONSerialization.data(withJSONObject: event)); result.append(Data("\n\n".utf8))
    }
    var initial = response; initial["output"] = []; initial["status"] = "in_progress"
    try emit("response.created", ["response": initial])
    for (index, item) in (response["output"] as? [[String: Any]] ?? []).enumerated() {
        var start = item; start["status"] = "in_progress"
        let type = item["type"] as? String ?? ""
        if type == "message" { start["content"] = [] }
        if type == "function_call" { start["arguments"] = "" }
        if type == "custom_tool_call" { start["input"] = "" }
        try emit("response.output_item.added", ["output_index": index, "item": start])
        if type == "message" {
            for (contentIndex, part) in (item["content"] as? [[String: Any]] ?? []).enumerated() {
                let common: [String: Any] = ["item_id": item["id"]!, "output_index": index, "content_index": contentIndex]
                try emit("response.content_part.added", common.merging(["part": ["type": "output_text", "text": "", "annotations": []]]) { _, b in b })
                try emit("response.output_text.delta", common.merging(["delta": part["text"] ?? ""]) { _, b in b })
                try emit("response.output_text.done", common.merging(["text": part["text"] ?? ""]) { _, b in b })
                try emit("response.content_part.done", common.merging(["part": part]) { _, b in b })
            }
        } else if type == "function_call" || type == "custom_tool_call" {
            let field = type == "function_call" ? "arguments" : "input"
            try emit("response.\(type)_\(field).delta", ["item_id": item["id"]!, "output_index": index, "delta": item[field] ?? ""])
            try emit("response.\(type)_\(field).done", ["item_id": item["id"]!, "output_index": index, field: item[field] ?? ""])
        }
        try emit("response.output_item.done", ["output_index": index, "item": item])
    }
    try emit(response["status"] as? String == "incomplete" ? "response.incomplete" : "response.completed", ["response": response])
    return result
}

func anthropicRequest(_ chat: [String: Any]) throws -> [String: Any] {
    func content(_ value: Any?) throws -> [[String: Any]] {
        if let text = value as? String { return text.isEmpty ? [] : [["type": "text", "text": text]] }
        return try (value as? [[String: Any]] ?? []).map { part in
            if part["type"] as? String == "text" { return part }
            if let image = part["image_url"] as? [String: Any], let url = image["url"] as? String {
                if url.hasPrefix("data:"), let comma = url.firstIndex(of: ","), let semi = url.firstIndex(of: ";") {
                    return ["type": "image", "source": ["type": "base64", "media_type": String(url[url.index(url.startIndex, offsetBy: 5)..<semi]), "data": String(url[url.index(after: comma)...])]]
                }
                return ["type": "image", "source": ["type": "url", "url": url]]
            }
            if let file = part["file"] as? [String: Any], let url = file["file_data"] as? String,
               url.hasPrefix("data:application/pdf;base64,"), let comma = url.firstIndex(of: ",") {
                return ["type": "document", "source": ["type": "base64", "media_type": "application/pdf", "data": String(url[url.index(after: comma)...])]]
            }
            throw AppFailure(message: "Anthropic 接口不支持此输入内容。")
        }
    }
    var messages: [[String: Any]] = [], system: [[String: Any]] = []
    for message in chat["messages"] as? [[String: Any]] ?? [] {
        let role = message["role"] as? String ?? "user"
        var parts = try content(message["content"])
        if role == "system" { system += parts; continue }
        if role == "tool" { parts = [["type": "tool_result", "tool_use_id": message["tool_call_id"] ?? "", "content": parts]] }
        for call in message["tool_calls"] as? [[String: Any]] ?? [] {
            let function = call["function"] as? [String: Any] ?? [:]
            let input = try JSONSerialization.jsonObject(with: Data((function["arguments"] as? String ?? "{}").utf8))
            parts.append(["type": "tool_use", "id": call["id"] ?? "", "name": function["name"] ?? "", "input": input])
        }
        guard !parts.isEmpty else { continue }
        let target = role == "assistant" ? "assistant" : "user"
        if messages.last?["role"] as? String == target { messages[messages.count - 1]["content"] = (messages.last?["content"] as? [[String: Any]] ?? []) + parts }
        else { messages.append(["role": target, "content": parts]) }
    }
    var result: [String: Any] = ["model": chat["model"] ?? "", "messages": messages, "stream": chat["stream"] ?? false,
                               "max_tokens": chat["max_tokens"] ?? vendorModelLimits(chat["model"] as? String ?? "")?.output ?? 4096]
    if !system.isEmpty { result["system"] = system }
    if let tools = chat["tools"] as? [[String: Any]], !tools.isEmpty {
        result["tools"] = tools.compactMap { tool -> [String: Any]? in
            guard let f = tool["function"] as? [String: Any] else { return nil }
            return ["name": f["name"] ?? "", "description": f["description"] ?? "", "input_schema": f["parameters"] ?? ["type": "object"]]
        }
    }
    if let choice = chat["tool_choice"] as? String { result["tool_choice"] = ["type": choice == "required" ? "any" : choice] }
    if let choice = chat["tool_choice"] as? [String: Any], let function = choice["function"] as? [String: Any] { result["tool_choice"] = ["type": "tool", "name": function["name"] ?? ""] }
    for key in ["temperature", "top_p"] { result[key] = chat[key] }
    if let stop = chat["stop"] { result["stop_sequences"] = (stop as? String).map { [$0] } ?? stop }
    // Adaptive thinking is a protocol capability, not a guessed model version. Keep explicit vendor settings only.
    return result
}

func anthropicUsage(_ value: [String: Any]) -> [String: Any] {
    let plain = (value["input_tokens"] as? NSNumber)?.int64Value ?? 0
    let cached = (value["cache_read_input_tokens"] as? NSNumber)?.int64Value ?? 0
    let written = (value["cache_creation_input_tokens"] as? NSNumber)?.int64Value ?? 0
    let output = (value["output_tokens"] as? NSNumber)?.int64Value ?? 0
    return ["prompt_tokens": plain + cached + written, "completion_tokens": output, "total_tokens": plain + cached + written + output,
            "prompt_tokens_details": ["cached_tokens": cached, "cache_write_tokens": written]]
}

func anthropicChatObject(_ object: [String: Any]) throws -> [String: Any] {
    if object["error"] != nil { return object }
    guard let parts = object["content"] as? [[String: Any]], let reason = object["stop_reason"] as? String else { throw AppFailure(message: "Anthropic 返回内容不完整。") }
    var message: [String: Any] = ["role": "assistant", "content": parts.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")]
    message["reasoning_content"] = parts.compactMap { $0["thinking"] as? String }.joined(separator: "\n")
    let calls = try parts.filter { $0["type"] as? String == "tool_use" }.map { part -> [String: Any] in
        ["id": part["id"] ?? "", "type": "function", "function": ["name": part["name"] ?? "", "arguments": String(decoding: try JSONSerialization.data(withJSONObject: part["input"] ?? [:]), as: UTF8.self)]]
    }
    if !calls.isEmpty { message["tool_calls"] = calls }
    var result: [String: Any] = ["choices": [["message": message, "finish_reason": reason == "tool_use" ? "tool_calls" : reason == "max_tokens" ? "length" : "stop"]]]
    if let usage = object["usage"] as? [String: Any] { result["usage"] = anthropicUsage(usage) }
    return result
}

final class AnthropicChatStream {
    var buffer = Data(), usage: [String: Any] = [:], tools: Set<Int> = [], argumentDeltas: Set<Int> = []
    var stopReason: String?, finished = false
    func receive(_ data: Data) throws -> Data {
        buffer.append(data); var output = Data()
        func emit(_ delta: [String: Any] = [:], reason: String? = nil, tokens: [String: Any]? = nil) throws {
            var event: [String: Any] = ["choices": [["index": 0, "delta": delta, "finish_reason": reason as Any? ?? NSNull()]]]
            if let tokens { event["usage"] = tokens }
            output.append(Data("data: ".utf8)); output.append(try JSONSerialization.data(withJSONObject: event)); output.append(Data("\n\n".utf8))
        }
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<end]); buffer.removeSubrange(...end)
            guard line.starts(with: Data("data:".utf8)) else { continue }
            guard let event = try JSONSerialization.jsonObject(with: line.dropFirst(5)) as? [String: Any] else { continue }
            let index = event["index"] as? Int ?? 0, delta = event["delta"] as? [String: Any] ?? [:]
            switch event["type"] as? String {
            case "error": throw AppFailure(message: "Anthropic 流返回错误。")
            case "message_start":
                usage = (event["message"] as? [String: Any])?["usage"] as? [String: Any] ?? [:]
            case "content_block_start":
                let block = event["content_block"] as? [String: Any] ?? [:]
                if block["type"] as? String == "tool_use" {
                    tools.insert(index)
                    var function: [String: Any] = ["name": block["name"] ?? ""]
                    if let input = block["input"] as? [String: Any], !input.isEmpty { function["arguments"] = String(decoding: try JSONSerialization.data(withJSONObject: input), as: UTF8.self); argumentDeltas.insert(index) }
                    try emit(["tool_calls": [["index": index, "id": block["id"] ?? "", "function": function]]])
                } else if let text = block["text"] as? String, !text.isEmpty { try emit(["content": text]) }
            case "content_block_delta":
                if let text = delta["text"] { try emit(["content": text]) }
                if let thinking = delta["thinking"] { try emit(["reasoning_content": thinking]) }
                if let json = delta["partial_json"] as? String, !json.isEmpty { argumentDeltas.insert(index); try emit(["tool_calls": [["index": index, "function": ["arguments": json]]]]) }
            case "content_block_stop":
                if tools.contains(index), !argumentDeltas.contains(index) { try emit(["tool_calls": [["index": index, "function": ["arguments": "{}"]]]]) }
            case "message_delta":
                if let reason = delta["stop_reason"] as? String { stopReason = reason }
                usage.merge(event["usage"] as? [String: Any] ?? [:]) { _, new in new }
            case "message_stop":
                guard let reason = stopReason else { throw AppFailure(message: "Anthropic 流缺少结束原因。") }
                try emit(reason: reason == "tool_use" ? "tool_calls" : reason == "max_tokens" ? "length" : "stop", tokens: usage.isEmpty ? nil : anthropicUsage(usage))
                output.append(Data("data: [DONE]\n\n".utf8)); finished = true
            default: break
            }
        }
        return output
    }
}

// Translate actual structured Chat Completions deltas, never assistant prose or DSML.
final class ChatResponseStream {
    let model: String, mapping: [String: MappedTool]
    let id = "resp_" + UUID().uuidString
    var buffer = Data(), sequence = 0, created = false, finished = false
    var output: [[String: Any]] = [], textIndex: Int?, reasoningIndex: Int?
    var calls: [Int: (id: String, name: String, arguments: String, output: Int?)] = [:]
    var usage: [String: Any]?, finishReason: String?
    let validateToolArguments: Bool
    private let allowUnspecifiedFinish: Bool
    private var invalidArgumentChunk = false
    private var sawLegacyToolCall = false
    var completionStatus: String { finishReason == nil || finishReason == "length" ? "incomplete" : "completed" }

    init(model: String, mapping: [String: MappedTool], validateToolArguments: Bool = false, allowUnspecifiedFinish: Bool = false) {
        self.allowUnspecifiedFinish = allowUnspecifiedFinish
        self.model = model; self.mapping = mapping; self.validateToolArguments = validateToolArguments
    }
    func receive(_ data: Data, onPartialFailure: (Data) -> Void = { _ in }) throws -> Data {
        var result = Data()
        do { try decode(data, into: &result) }
        catch {
            if !result.isEmpty { onPartialFailure(result) }
            throw error
        }
        return result
    }

    private func decode(_ data: Data, into result: inout Data) throws {
        guard !finished else { return }
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<end]); buffer.removeSubrange(...end)
            guard line.starts(with: Data("data:".utf8)) else { continue }
            let payload = line.dropFirst(5).trimmingASCIIWhitespace()
            if payload.isEmpty { continue }
            if payload == Data("[DONE]".utf8) { result.append(try complete(explicitDone: true)); return }
            let obj = try JSONSerialization.jsonObject(with: payload) as? [String: Any] ?? [:]
            let type = obj["type"] as? String
            if type == "error" || type == "response.failed" || (obj["error"] != nil && !(obj["error"] is NSNull)) {
                let detail = obj["error"] as? [String: Any] ?? (obj["response"] as? [String: Any])?["error"] as? [String: Any]
                let known = ["insufficient_quota", "rate_limit_exceeded", "context_length_exceeded", "model_not_found", "invalid_request_error", "server_error", "content_filter"]
                let code = [detail?["code"], detail?["type"]].compactMap { $0 as? String }.first(where: known.contains)
                throw AppFailure(message: "Chat Completions 上游返回错误" + (code.map { "（" + $0 + "）" } ?? "") + "。")
            }
            if type?.hasPrefix("response.") == true {
                throw AppFailure(message: "Chat Completions 端点返回了 Responses 事件，请核对渠道模型的协议设置。")
            }
            if let value = obj["usage"] as? [String: Any] { usage = value }
            guard let choice = (obj["choices"] as? [[String: Any]])?.first else { continue }
            if !created {
                created = true
                result.append(try emit("response.created", ["response": envelope(status: "in_progress", output: [])]))
            }
            let delta = choice["delta"] as? [String: Any] ?? [:]
            if delta["function_call"] is [String: Any] { sawLegacyToolCall = true }
            if let reasoning = delta["reasoning_content"] as? String, !reasoning.isEmpty {
                if reasoningIndex == nil {
                    reasoningIndex = output.count
                    let item: [String: Any] = ["type": "reasoning", "id": "rs_" + UUID().uuidString, "summary": [["type": "summary_text", "text": ""]]]
                    output.append(item); result.append(try emit("response.output_item.added", ["output_index": reasoningIndex!, "item": item]))
                    result.append(try emit("response.reasoning_summary_part.added", ["output_index": reasoningIndex!, "item_id": item["id"]!, "summary_index": 0, "part": ["type": "summary_text", "text": ""]]))
                }
                let index = reasoningIndex!; var summary = output[index]["summary"] as! [[String: Any]]
                summary[0]["text"] = (summary[0]["text"] as! String) + reasoning; output[index]["summary"] = summary
                result.append(try emit("response.reasoning_summary_text.delta", ["output_index": index, "item_id": output[index]["id"]!, "summary_index": 0, "delta": reasoning]))
            }
            if let text = delta["content"] as? String, !text.isEmpty {
                if textIndex == nil {
                    textIndex = output.count
                    let item: [String: Any] = ["type": "message", "id": "msg_" + UUID().uuidString, "role": "assistant", "status": "in_progress", "content": [["type": "output_text", "text": "", "annotations": []]]]
                    output.append(item); result.append(try emit("response.output_item.added", ["output_index": textIndex!, "item": item.merging(["content": []]) { _, b in b }]))
                    result.append(try emit("response.content_part.added", ["output_index": textIndex!, "item_id": item["id"]!, "content_index": 0, "part": ["type": "output_text", "text": "", "annotations": []]]))
                }
                let index = textIndex!; var content = output[index]["content"] as! [[String: Any]]
                content[0]["text"] = (content[0]["text"] as! String) + text; output[index]["content"] = content
                result.append(try emit("response.output_text.delta", ["output_index": index, "item_id": output[index]["id"]!, "content_index": 0, "delta": text]))
            }
            for call in delta["tool_calls"] as? [[String: Any]] ?? [] {
                guard let index = call["index"] as? Int else { throw AppFailure(message: "工具流缺少 index。") }
                var state = calls[index] ?? ("", "", "", nil)
                if let id = call["id"] as? String, id != state.id { state.id += id }
                let function = call["function"] as? [String: Any] ?? [:]
                if let name = function["name"] as? String, name != state.name || MappedTool.resolve(name, in: mapping) == nil {
                    state.name += name
                }
                let value = function["arguments"]
                let arguments: String
                if validateToolArguments {
                    do { arguments = try chatToolArgumentText(value) }
                    catch is ChatToolArgumentError {
                        invalidArgumentChunk = true
                        calls[index] = state
                        continue
                    }
                } else {
                    arguments = try (value as? String ?? (value as? [String: Any])
                        .map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) } ?? "")
                }
                state.arguments += arguments
                // Function names may arrive in fragments. Custom-tool JSON is decoded
                // only once complete, so partial wrapper JSON never becomes patch text.
                if !validateToolArguments, !arguments.isEmpty, !state.id.isEmpty, let mapped = MappedTool.resolve(state.name, in: mapping), !mapped.custom, !mapped.discovery {
                    let first = state.output == nil
                    if first {
                        state.output = output.count
                        var item: [String: Any] = ["type": "function_call", "id": "fc_" + UUID().uuidString, "call_id": state.id, "name": mapped.name, "arguments": "", "status": "in_progress"]
                        if let namespace = mapped.namespace { item["namespace"] = namespace }
                        output.append(item); result.append(try emit("response.output_item.added", ["output_index": state.output!, "item": item]))
                    }
                    let out = state.output!; output[out]["arguments"] = state.arguments
                    let delta = first ? state.arguments : arguments
                    result.append(try emit("response.function_call_arguments.delta", ["output_index": out, "item_id": output[out]["id"]!, "delta": delta]))
                }
                calls[index] = state
            }
            if let reason = choice["finish_reason"] as? String, !reason.isEmpty { finishReason = reason }
        }
    }

    func endOfInput(publish: (Data) -> Void) throws {
        // Some gateways close HTTP immediately after the JSON on their final data line.
        if !buffer.isEmpty && !finished { publish(try receive(Data([10]), onPartialFailure: publish)) }
        if !finished { publish(try complete(explicitDone: false)) }
    }

    func envelope(status: String, output: [[String: Any]]) -> [String: Any] {
        var value: [String: Any] = ["id": id, "object": "response", "created_at": Int(Date().timeIntervalSince1970), "model": model, "status": status, "output": output, "error": NSNull(), "usage": NSNull(), "incomplete_details": NSNull()]
        if let usage {
            var normalized = usage
            normalized["input_tokens"] = usage["prompt_tokens"]; normalized["output_tokens"] = usage["completion_tokens"]
            normalized["input_tokens_details"] = usage["prompt_tokens_details"]; normalized["output_tokens_details"] = usage["completion_tokens_details"]
            value["usage"] = normalized
        }
        if status == "incomplete", finishReason == "length" { value["incomplete_details"] = ["reason": "max_output_tokens"] }
        return value
    }
    private func complete(explicitDone: Bool) throws -> Data {
        guard !finished else { return Data() }
        if finishReason == nil {
            if !calls.isEmpty || sawLegacyToolCall {
                throw AppFailure(message: "Chat Completions 工具流缺少 finish_reason，本批工具未完成。")
            }
            let content = textIndex.flatMap { output[$0]["content"] as? [[String: Any]] }
            guard let text = content?.first?["text"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AppFailure(message: "Chat Completions 流结束时没有收到可用正文或完整工具回执。")
            }
            guard explicitDone && allowUnspecifiedFinish else {
                throw AppFailure(message: "Chat Completions 流在 finish_reason 前中断。")
            }
        }
        if finishReason == "tool_calls" && calls.isEmpty { throw AppFailure(message: "服务声明调用工具，但没有结构化 tool_calls。") }
        if !mapping.isEmpty, calls.isEmpty, let index = textIndex,
           let parts = output[index]["content"] as? [[String: Any]], let text = parts.first?["text"] as? String,
           text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<｜DSML｜function_calls>") {
            throw AppFailure(message: "服务返回 DSML 正文，缺少结构化工具调用；文本未执行，当前输出不跨线路重放。")
        }
        if validateToolArguments && !calls.isEmpty {
            if finishReason == "length" { throw ChatToolArgumentError(truncated: true) }
            if invalidArgumentChunk { throw ChatToolArgumentError(truncated: false) }
            guard finishReason == "tool_calls" || finishReason == "stop" else {
                throw AppFailure(message: "工具调用响应未完整结束。本批工具未提交，请在原对话继续。")
            }
        }
        var result = Data()
        for key in calls.keys.sorted() {
            let state = calls[key]!
            guard let mapped = MappedTool.resolve(state.name, in: mapping) else {
                let simple = state.name.range(of: #"^[A-Za-z0-9_.:-]{1,96}$"#, options: .regularExpression) != nil
                throw AppFailure(message: simple ? "服务返回了未声明的工具 " + state.name + "。" : "服务返回了不完整的工具名。")
            }
            let callID = state.id.isEmpty ? "call_team_" + UUID().uuidString : state.id
            let arguments = state.arguments.isEmpty ? "{}" : state.arguments
            guard (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) is [String: Any] else {
                if validateToolArguments { throw ChatToolArgumentError(truncated: false) }
                throw AppFailure(message: "工具参数不是完整的 JSON 对象。")
            }
            if mapped.discovery {
                let item = try mapped.searchItem(callID: callID, arguments: arguments, status: "in_progress")
                let index = output.count
                output.append(item)
                result.append(try emit("response.output_item.added", ["output_index": index, "item": item]))
                continue
            }
            var index = state.output
            if index == nil {
                index = output.count
                var item: [String: Any] = ["type": mapped.custom ? "custom_tool_call" : "function_call",
                    "id": (mapped.custom ? "ctc_" : "fc_") + UUID().uuidString,
                    "call_id": callID, "name": mapped.name, "status": "in_progress"]
                if let namespace = mapped.namespace { item["namespace"] = namespace }
                let field = mapped.custom ? "input" : "arguments"
                let input: String
                if mapped.custom {
                    let obj = try JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]
                    guard let text = obj?["input"] as? String else { throw AppFailure(message: "自定义工具输入 JSON 不完整。") }
                    input = text
                } else { input = arguments }
                item[field] = ""; output.append(item)
                result.append(try emit("response.output_item.added", ["output_index": index!, "item": item]))
                output[index!][field] = input
                result.append(try emit("response.\(mapped.custom ? "custom_tool_call_input" : "function_call_arguments").delta", ["output_index": index!, "item_id": item["id"]!, "delta": input]))
            }
        }
        for index in output.indices {
            output[index]["status"] = "completed"; let item = output[index], type = item["type"] as! String
            let common: [String: Any] = ["output_index": index, "item_id": item["id"]!]
            if type == "message", let parts = item["content"] as? [[String: Any]], let part = parts.first {
                result.append(try emit("response.output_text.done", common.merging(["content_index": 0, "text": part["text"]!]) { _, b in b }))
                result.append(try emit("response.content_part.done", common.merging(["content_index": 0, "part": part]) { _, b in b }))
            } else if type == "function_call" || type == "custom_tool_call" {
                let field = type == "function_call" ? "arguments" : "input"
                result.append(try emit("response.\(type)_\(field).done", common.merging([field: item[field]!]) { _, b in b }))
            } else if type == "reasoning" {
                let part = (item["summary"] as! [[String: Any]])[0]
                result.append(try emit("response.reasoning_summary_text.done", common.merging(["summary_index": 0, "text": part["text"]!]) { _, b in b }))
                result.append(try emit("response.reasoning_summary_part.done", common.merging(["summary_index": 0, "part": part]) { _, b in b }))
            }
            result.append(try emit("response.output_item.done", ["output_index": index, "item": item]))
        }
        let status = completionStatus
        result.append(try emit("response." + status, ["response": envelope(status: status, output: output)])); finished = true
        return result
    }
    func emit(_ type: String, _ fields: [String: Any]) throws -> Data {
        var event = fields; event["type"] = type; event["sequence_number"] = sequence; sequence += 1
        var data = Data("event: \(type)\ndata: ".utf8); data.append(try JSONSerialization.data(withJSONObject: event)); data.append(Data("\n\n".utf8)); return data
    }
}

private extension Data {
    func trimmingASCIIWhitespace() -> Data { Data(drop(while: { $0 == 32 || $0 == 9 }).reversed().drop(while: { $0 == 13 || $0 == 32 || $0 == 9 }).reversed()) }
}
