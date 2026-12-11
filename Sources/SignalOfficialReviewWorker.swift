import CryptoKit
import Foundation

enum SignalOfficialReviewWorker {
    private static let efforts = ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]

    private struct Route {
        let account: SavedAccount
        let channel: String
        let slug: String
        let label: String
        let supported: [String]
        let upstreamVersion: String

        var id: String { "official/" + account.id + "/" + slug }

        var version: String {
            let fields = [id, account.identity, upstreamVersion] + supported
            return SHA256.hash(data: Data(fields.joined(separator: "\n").utf8))
                .map { String(format: "%02x", $0) }.joined()
        }

        var row: [String: Any] {
            ["provider": "codex-subscription", "id": id, "version": version, "upstreamModel": slug,
             "name": label, "channelName": channel, "efforts": supported]
        }
    }

    private static func routes(_ root: URL, account selected: String? = nil) throws -> [Route] {
        guard try BridgePolicy.read(root).enabled(.official) else { return [] }
        let registry = root.appendingPathComponent("switcher/accounts.json")
        let accounts = (try? Data(contentsOf: registry)).flatMap { try? JSONDecoder().decode([SavedAccount].self, from: $0) } ?? []
        let ordered = OfficialRoutingSettings.read(root).ordered(accounts)
        let primary = teamPrimaryAccountID(root)
        return ordered.flatMap { account -> [Route] in
            let index = accounts.firstIndex(where: { $0.id == account.id }) ?? 0
            guard UUID(uuidString: account.id) != nil,
                  account.identity.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                  selected == nil || selected == account.id else { return [] }
            let path = root.appendingPathComponent("official-catalogs/" + account.id + "/models_cache.json")
            guard let data = try? Data(contentsOf: path), data.count <= 8 * 1024 * 1024,
                  let cache = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  !TeamLiveModelCatalog.isTeamCache(cache),
                  cache["account_identity"] == nil || cache["account_identity"] as? String == account.identity,
                  let models = cache["models"] as? [[String: Any]] else { return [] }
            let channel = teamFixedAccountLabel(account, index: index, primaryAccount: primary)
            var used = Set<String>()
            return models.compactMap { model in
                guard let slug = model["slug"] as? String,
                      slug.range(of: "^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$", options: .regularExpression) != nil,
                      model["visibility"] as? String == "list",
                      conversationalModel(slug),
                      (model["allow_only_chatgpt_workspace_executor"] as? Bool) != true,
                      (model["allow_only_codex_cloud_agent_orchestrator"] as? Bool) != true,
                      let levels = model["supported_reasoning_levels"] as? [[String: Any]],
                      used.insert(slug).inserted else { return nil }
                let known = Set(levels.compactMap { $0["effort"] as? String })
                let supported = efforts.filter { known.contains($0) }
                guard !supported.isEmpty else { return nil }
                return Route(account: account, channel: channel, slug: slug,
                             label: model["display_name"] as? String ?? slug, supported: supported,
                             upstreamVersion: model["comp_hash"] as? String ?? "")
            }
        }
    }

    private static func fixture(_ root: URL) -> (URL, URL)? {
        let env = ProcessInfo.processInfo.environment
        guard let testRoot = env["CODEX_API_TEST_HOME"],
              URL(fileURLWithPath: testRoot).standardizedFileURL.path == root.standardizedFileURL.path,
              let home = env["CODEX_API_TEST_SHARED_HOME"],
              let base = env["CODEX_API_TEST_OFFICIAL_BASE"], let endpoint = URLComponents(string: base),
              endpoint.scheme == "http", endpoint.host == "127.0.0.1", endpoint.port != nil,
              endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
              let url = endpoint.url else { return nil }
        return (URL(fileURLWithPath: home), url.appendingPathComponent("responses"))
    }

    private static func review(_ input: [String: Any], root: URL, sent: inout Bool) async throws -> [String: Any] {
        guard let id = input["id"] as? String, let target = try officialRoute(id),
              let version = input["version"] as? String,
              let route = try routes(root, account: target.account).first(where: { $0.id == id && $0.version == version }),
              let effort = input["reason"] as? String, route.supported.contains(effort),
              let call = input["call"] as? String, call.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
              let timeout = input["timeout"] as? Int, (5...600).contains(timeout),
              let messages = input["messages"] as? [[String: String]], messages.count == 2,
              messages[0]["role"] == "system", messages[1]["role"] == "user",
              let instructions = messages[0]["content"], let user = messages[1]["content"],
              !instructions.isEmpty, !user.isEmpty, instructions.utf8.count + user.utf8.count <= 256000 else {
            throw AppFailure(message: "官方账号、模型、档位或冻结版本已变更。请重新核对并发布审核模型。")
        }

        let test = fixture(root)
        let home = test?.0 ?? PublicEdition.home.appendingPathComponent(".codex")
        let pool = OfficialAccountPool(root: root, authFile: home.appendingPathComponent("auth.json"))
        guard let account = try pool.choices(target: route.account.id, respectCooldown: true).first,
              account.id == route.account.id, account.identity == route.account.identity else {
            throw AppFailure(message: "固定官方账号已达订阅限额或暂不可用，尚未派发审核。")
        }
        let credentials = try await SavedOfficialAccountReader.shared.renewedCredentials(account, root: root,
                                                                                         sharedHome: home, allowDesktopWrite: false)
        guard try routes(root, account: target.account).contains(where: { $0.id == id && $0.version == version }),
              try pool.choices(target: route.account.id, respectCooldown: true).first?.identity == route.account.identity else {
            throw AppFailure(message: "固定官方账号或其模型目录在派发前已变更。")
        }
        var body: [String: Any] = [
            "model": route.slug, "instructions": instructions,
            "input": [["type": "message", "role": "user", "content": [["type": "input_text", "text": user]]]],
            "reasoning": ["effort": effort], "tools": [], "tool_choice": "none", "parallel_tool_calls": false,
            "store": false, "stream": true
        ]
        if let schema = input["schema"] as? [String: Any] {
            body["text"] = ["format": ["type": "json_schema", "name": "team_review", "schema": schema, "strict": true]]
        }
        let endpoint = test?.1 ?? URL(string: "https://chatgpt.com/backend-api/codex/responses")!
        var request = URLRequest(url: endpoint, timeoutInterval: Double(timeout))
        request.httpMethod = "POST"
        request.setValue("Bearer " + credentials.access, forHTTPHeaderField: "Authorization")
        request.setValue(credentials.account, forHTTPHeaderField: "ChatGPT-Account-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
        request.setValue("responses=experimental", forHTTPHeaderField: "OpenAI-Beta")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let base = root.appendingPathComponent("official-usage")
        let shared = UsageRecorder(paths: AppPaths(root: base), model: route.slug)
        let mirror = UsageRecorder(paths: AppPaths(root: base.appendingPathComponent("accounts/" + account.id)), model: route.slug)
        var upstreamUsage: [String: Any]?
        var status = "failed"
        var submittedAt = Date()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Double(timeout)
        config.timeoutIntervalForResource = Double(timeout)
        let session = URLSession(configuration: config, delegate: BalanceRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        sent = true
        submittedAt = Date()
        defer {
            for recorder in [shared, mirror] {
                recorder.record(usage: upstreamUsage, conversation: nil, status: status,
                                requestID: "team-official-review/" + call, at: submittedAt)
            }
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppFailure(message: "官方审核连接未取得 HTTP 回执，未自动重发。")
        }
        guard http.statusCode == 200 else {
            let failure = UpstreamFailure.response(code: http.statusCode, data: Data(),
                                                   retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
            if failure.limited { pool.limited(account.id, failure: failure) }
            throw AppFailure(message: "固定官方账号审核收到 HTTP \(http.statusCode)，未切换账号。")
        }
        var transferred = 0
        for try await line in bytes.lines {
            transferred += line.utf8.count + 1
            guard transferred <= 8 * 1024 * 1024 else {
                throw AppFailure(message: "官方审核回执超过读取上限。")
            }
            guard line.hasPrefix("data:"),
                  let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any],
                  let kind = event["type"] as? String else { continue }
            guard ["response.completed", "response.failed", "response.incomplete", "error"].contains(kind) else { continue }
            guard let result = event["response"] as? [String: Any] else {
                throw AppFailure(message: "官方审核未返回完整回执。")
            }
            upstreamUsage = (result["usage"] as? [String: Any]).flatMap { value in
                TokenUsage(value) == nil ? nil : value
            }
            let actual = result["model"] as? String
            let actualEffort = (result["reasoning"] as? [String: Any])?["effort"] as? String
            let output = result["output"] as? [[String: Any]] ?? []
            let text = output.filter { $0["type"] as? String == "message" && $0["role"] as? String == "assistant" }
                .flatMap { $0["content"] as? [[String: Any]] ?? [] }
                .filter { $0["type"] as? String == "output_text" }
                .compactMap { $0["text"] as? String }.joined(separator: "\n")
            let verified = kind == "response.completed" && result["status"] as? String == "completed" &&
                actual == route.slug && (actualEffort == nil || actualEffort == effort) &&
                output.allSatisfy { ["message", "reasoning"].contains($0["type"] as? String ?? "") } &&
                !text.isEmpty && text.utf8.count <= 256000
            status = verified ? "completed" : "failed"
            var reply: [String: Any] = ["text": verified ? text : "",
                                        "usage": upstreamUsage ?? [:], "actual": actual == route.slug ? id : NSNull()]
            if let actualEffort, efforts.contains(actualEffort) { reply["effort"] = actualEffort }
            return reply
        }
        throw AppFailure(message: "官方审核流在最终回执前断开，未自动重发。")
    }

    static func main(_ root: URL) async {
        var sent = false
        let reply: [String: Any]
        do {
            let bytes = FileHandle.standardInput.readDataToEndOfFile()
            guard bytes.count <= 2_100_000,
                  let input = try JSONSerialization.jsonObject(with: bytes) as? [String: Any] else {
                throw AppFailure(message: "官方审核参数无效。")
            }
            switch input["action"] as? String {
            case "catalog":
                reply = ["ok": true, "data": try routes(root).map(\.row)]
            case "invoke":
                reply = ["ok": true, "data": try await review(input, root: root, sent: &sent)]
            default: throw AppFailure(message: "官方审核操作无效。")
            }
        } catch {
            // 仅输出本机分类。供应商回执、URL 错误和登录令牌都不进入错误事件。
            let message = (error as? AppFailure)?.message ?? (sent
                ? "官方审核连接未取得回执，未自动重发。"
                : "固定官方账号的登录或模型目录暂不可用，尚未派发审核。")
            reply = ["ok": false, "sent": sent, "message": message]
        }
        if let data = try? JSONSerialization.data(withJSONObject: reply) {
            try? FileHandle.standardOutput.write(contentsOf: data)
        }
    }
}
