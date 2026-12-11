import Foundation
import CryptoKit

enum SignalCustomReviewWorker {
    private struct EndpointBinding: Equatable {
        let id: String
        let base: String

        static func read(_ provider: TeamAPIProvider, _ root: URL) throws -> Self {
            if let channel = try TeamAPIChannel.read(root)[provider.id],
               let endpoint = try channel.validated().selected {
                return Self(id: endpoint.id.uuidString, base: endpoint.base)
            }
            guard !provider.isCustom else { throw AppFailure(message: "渠道缺少当前地址。") }
            return Self(id: "builtin-origin", base: try provider.activeEndpoint(root).base)
        }
    }

    private struct Route {
        let provider: TeamAPIProvider
        let entry: TeamAPIModelDirectory.Entry
        let channel: String
        let endpoint: EndpointBinding
        let operation: TeamAPIInterface

        var version: String {
            let fields = [provider.id, entry.id, endpoint.id, endpoint.base, operation.rawValue]
            return SHA256.hash(data: Data(fields.joined(separator: "\n").utf8))
                .map { String(format: "%02x", $0) }.joined()
        }

        var row: [String: Any] {
            ["provider": provider.id, "id": entry.id, "version": version,
             "name": entry.displayNameOverride ?? entry.name ?? entry.id, "channelName": channel, "efforts": entry.efforts ?? []]
        }
    }

    private static func routes(_ root: URL, selected: String? = nil) throws -> [Route] {
        guard try BridgePolicy.read(root).enabled(.api) else { return [] }
        return TeamAPIProvider.providers(root).filter {
            ($0 == .juapi || $0 == .cehwa || $0 == .nowcoding || $0.isCustom) && (selected == nil || $0.id == selected)
        }.flatMap { provider -> [Route] in
            guard !provider.stepPlan(root), let endpoint = try? EndpointBinding.read(provider, root) else { return [] }
            return provider.entries(root).compactMap { entry in
                guard TeamAPIChannel.validModel(entry.id), conversationalModel(entry.id) else { return nil }
                let operation: TeamAPIInterface = provider.usesChat(entry) ? .chat : .responses
                guard provider.interfaces(entry).contains(operation) else { return nil }
                return Route(provider: provider, entry: entry, channel: provider.displayName(root),
                             endpoint: endpoint, operation: operation)
            }
        }
    }

    static func matches(_ worker: ReviewResolvedRole, root: URL) -> Bool {
        (try? routes(root, selected: worker.provider).contains {
            $0.entry.id == worker.id && $0.version == worker.version
        }) == true
    }

    static func main(_ root: URL) async {
        var sent = false
        var reply: [String: Any]
        do {
            let bytes = FileHandle.standardInput.readDataToEndOfFile()
            guard bytes.count <= 2_100_000,
                  let input = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                throw AppFailure(message: "渠道审核参数无效。")
            }
            switch input["action"] as? String {
            case "catalog":
                reply = ["ok": true, "data": try routes(root).map { route in
                    var row = route.row
                    row["images"] = route.provider.supportsImages(route.entry)
                    return row
                }]
            case "invoke":
                guard let provider = input["provider"] as? String, let model = input["id"] as? String,
                      let pinned = input["version"] as? String,
                      let route = try routes(root, selected: provider).first(where: { $0.entry.id == model && $0.version == pinned }),
                      let timeout = input["timeout"] as? Int, (5...600).contains(timeout),
                      let output = input["maxOutput"] as? Int, (32...32768).contains(output),
                      let messages = input["messages"] as? [[String: String]], messages.count == 2,
                      messages[0]["role"] == "system", messages[1]["role"] == "user",
                      let system = messages[0]["content"], let task = messages[1]["content"],
                      !system.isEmpty, !task.isEmpty, system.utf8.count + task.utf8.count <= 2_000_000 else {
                    throw AppFailure(message: "渠道端点、模型版本或审核参数已变更，请重新发布。")
                }
                let selectedMessages = [["role": "system", "content": system], ["role": "user", "content": task]]
                let isChat = route.operation == .chat
                let officialM4 = route.provider.directMiniMaxM4(route.entry, root: root)
                let requested = (input["reason"] as? String).flatMap { (route.entry.efforts ?? []).contains($0) ? $0 : nil }
                var payload: [String: Any] = isChat
                    ? ["messages": selectedMessages, "stream": false, officialM4 ? "max_completion_tokens" : "max_tokens": output]
                    : ["input": selectedMessages, "stream": false, "store": false, "max_output_tokens": output]
                if let requested {
                    if isChat {
                        payload["reasoning_effort"] = requested
                        if route.provider == .cehwa, route.entry.id == "DeepSeek-V4-Pro" {
                            applyDeepSeekChatReasoning(&payload)
                        }
                    } else {
                        payload["reasoning"] = ["effort": requested]
                    }
                }
                let service = try TeamServiceRequest.prepare(root: root, operation: route.operation, model: route.provider.route(model), payload: payload)
                let expected = URL(string: route.endpoint.base + String(route.operation.path.dropFirst(3)))
                guard service.request.url == expected,
                      try EndpointBinding.read(route.provider, root) == route.endpoint else {
                    throw AppFailure(message: "渠道端点在请求前已变更。")
                }
                var request = service.request
                request.timeoutInterval = Double(timeout)
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForResource = Double(timeout)
                let session = URLSession(configuration: configuration, delegate: RejectRedirect(), delegateQueue: nil)
                defer { session.invalidateAndCancel() }
                sent = true
                let (data, response) = try await session.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 502
                let object = data.count <= 2_100_000 ? (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) : nil
                guard (200..<300).contains(status) else { throw AppFailure(message: service.failure(status)) }
                guard let object, let actual = object["model"] as? String, !actual.isEmpty else {
                    throw AppFailure(message: "自定义渠道未提供可核对的实际模型 ID。")
                }
                let text: String
                if route.operation == .chat {
                    guard let choice = (object["choices"] as? [[String: Any]])?.first,
                          choice["finish_reason"] as? String == "stop",
                          let message = choice["message"] as? [String: Any],
                          let content = message["content"] as? String else {
                        throw AppFailure(message: "自定义渠道未返回完整审核文本。")
                    }
                    text = content
                } else {
                    guard object["status"] as? String == "completed", let items = object["output"] as? [[String: Any]] else {
                        throw AppFailure(message: "自定义渠道未返回完整审核文本。")
                    }
                    text = items.filter { $0["type"] as? String == "message" && $0["role"] as? String == "assistant" }
                        .flatMap { $0["content"] as? [[String: Any]] ?? [] }
                        .filter { $0["type"] as? String == "output_text" }
                        .compactMap { $0["text"] as? String }.joined(separator: "\n")
                }
                let token = request.value(forHTTPHeaderField: "Authorization")?.dropFirst("Bearer ".count) ?? ""
                guard token.isEmpty || (!text.contains(token) && !actual.contains(token)) else {
                    throw AppFailure(message: "自定义渠道回显了凭据，此审核回执已隔离。")
                }
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw AppFailure(message: "自定义渠道未返回完整审核文本。")
                }
                let actualEffort = (object["reasoning"] as? [String: Any])?["effort"] as? String
                reply = ["ok": true, "data": ["text": text, "actual": actual, "effort": actualEffort as Any? ?? NSNull(),
                                              "usage": object["usage"] ?? NSNull()]]
            default:
                throw AppFailure(message: "不支持的渠道审核操作。")
            }
        } catch {
            reply = ["ok": false, "sent": sent, "error": (error as? AppFailure)?.message ?? "自定义渠道连接或回应异常。"]
        }
        if let bytes = try? JSONSerialization.data(withJSONObject: reply) {
            try? FileHandle.standardOutput.write(contentsOf: bytes)
        }
    }
}
