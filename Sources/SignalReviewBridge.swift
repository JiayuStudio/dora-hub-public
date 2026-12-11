import Foundation
import Network
import CryptoKit

enum SignalReviewBridge {
    private struct InputIssue: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    static func explicitWorkflow(_ body: ReviewJSON) -> Bool {
        let text = latestRawUserText(body).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.range(of: #"^(?:执行并审核\s*[:：]|工作并审核\s*[:：]|查看审核结果\s*[:：]|审核上(?:一条回复|一个回答|一条回答|一次回答)(?:[。！!？?]?$|\s*[:：])|审核以下内容\s*[:：]|(?:请)?审核(?:当前 Git 变更| Git 变更|当前变更|\s*[`"]))"#,
                          options: .regularExpression) != nil
    }

    private struct Selection {
        let root: URL
        let files: [String: String]
        let kind: String
        let omitted: Int
    }

    static func handle(_ connection: NWConnection, original: ReviewJSON, suffix: String, headers: [String: String],
                       conversation: String?, home: URL, bridge: Bridge) {
        guard suffix == "/responses" else {
            bridge.fail(connection, message: "请在原对话暂时切回工作模型完成上下文压缩，再切回审核模型。")
            return
        }
        let turn = requestTurn(original, headers: headers)
        let route = original["model"] as? String ?? ReviewModelProfile.modelID
        let rawText = latestRawUserText(original).trimmingCharacters(in: .whitespacesAndNewlines)
        // 只有用户消息开头的命令可开启工作流程。附件或引用里的请求标记不授权执行。
        let work = rawText.range(of: #"^(?:执行|工作)并审核\s*[:：]"#, options: .regularExpression) != nil
        let isLookup = rawText.hasPrefix("查看审核结果：") || rawText.hasPrefix("查看审核结果:")
        let text = (work || isLookup ? rawText : latestTaskText(original)).trimmingCharacters(in: .whitespacesAndNewlines)
        let stream = original["stream"] as? Bool ?? false
        DispatchQueue.global(qos: .utility).async {
            var event = RouteEvent(requestedModel: route, model: "SIGNAL 审核",
                provider: "SIGNAL 审核", destination: "review", operation: "Codex 直接审核",
                phase: "connecting", reason: "只读选区")
            event.taskID = conversation
            event.turnID = turn
            event.taskLabel = "审核"
            var streaming = false
            do {
                guard let conversation, UUID(uuidString: conversation) != nil, let turn, !turn.isEmpty else {
                    throw ReviewClientError.failure("审核请求缺少可验证的 Codex 会话或轮次标识。")
                }
                guard !text.isEmpty else { throw InputIssue("请描述本轮审核的目标，并指定工作区内要审核的文件。") }
                guard let profile = try ReviewModelProfile.read(bridge.libraryRoot, id: route), profile.enabled else {
                    throw ReviewClientError.failure("审核模型尚未发布。请在 Dora Hub Public的审核路由页启用并更新到 Codex。")
                }
                let root = bridge.libraryRoot
                let created: ReviewJSON
                let omitted: Int
                event.model = profile.name
                if isLookup {
                    let id = String(text.dropFirst("查看审核结果：".count)).trimmingCharacters(in: .whitespaces)
                    guard id.range(of: #"^[0-9a-f]{32}$"#, options: .regularExpression) != nil else {
                        throw ReviewClientError.failure("请在「查看审核结果：」后填入本对话里的任务号。")
                    }
                    created = ["id": id]
                    omitted = 0
                    event.reason = "读取同一对话的审核结果"
                } else {
                    event.reason = "R\(profile.level) · 冻结选区"
                    bridge.journal.record(event)
                    let key = SHA256.hash(data: Data((conversation.lowercased() + "\n" + turn + (route == ReviewModelProfile.modelID ? "" : "\n" + route)).utf8))
                        .map { String(format: "%02x", $0) }.joined()
                    var arguments: ReviewJSON = ["text": text, "key": key, "conversation": conversation,
                        "profile": profile.revision, "id": route, "workProtocol": 1]
                    let operation: String
                    if let target = try selectedAnswer(rawText, original: original) {
                        arguments["text"] = target.goal
                        arguments["answer"] = target.content
                        operation = "signalReviewAnswer"
                        omitted = 0
                    } else {
                        guard let cwd = LocalConversationHistory.workspace(conversation: conversation, home: home) else {
                            throw InputIssue("当前对话的工作目录还未保存。同一对话可输入「审核上一个回答」，或在项目中指定文件。")
                        }
                        let selection = try selectFiles(text: text, cwd: cwd)
                        arguments["cwd"] = selection.root.path
                        arguments["files"] = selection.files
                        arguments["selection"] = selection.kind
                        omitted = selection.omitted
                        operation = work ? "signalReviewWork" : "signalReviewRun"
                    }
                    if let effort = (original["reasoning"] as? ReviewJSON)?["effort"] {
                        arguments["effort"] = effort
                    }
                    if let generator = bridge.journal.knownReviewGenerator(conversation, turn: turn) {
                        arguments["generators"] = [generator]
                    }
                    created = try rpc(operation, arguments, root: root)
                }
                guard let id = created["id"] as? String else {
                    throw ReviewClientError.failure("审核服务没有返回任务标识。")
                }
                if stream {
                    startStream(connection)
                    streaming = true
                }
                event.phase = "streaming"
                bridge.journal.record(event)
                let active = ["ready", "running"]
                var state = created["state"] as? String ?? "draft"
                var result = created
                let deadline = DispatchTime.now() + .seconds(240)
                repeat {
                    // 等待时发送 SSE 注释保活。审核仍由本机 daemon 持有。
                    if streaming { sendChunk(connection, Data(": SIGNAL review\n\n".utf8)) }
                    if case .cancelled = connection.state { break }
                    if case .failed = connection.state { break }
                    result = try rpc("signalReviewResult", ["id": id, "conversation": conversation, "wait": active.contains(state) ? 5 : 0], root: root)
                    state = result["state"] as? String ?? "draft"
                } while active.contains(state) && .now() < deadline
                guard let owner = result["conversation"] as? String, owner.lowercased() == conversation.lowercased() else {
                    throw ReviewClientError.failure("审核任务属于另一条 Codex 对话。")
                }
                let response = makeResponse(model: route, text: answer(result, omitted: omitted), usage: isLookup ? nil : usage(result))
                event.phase = "completed"
                event.http = 200
                event.reason = statusLabel(state)
                bridge.journal.record(event)
                if streaming { finishStream(connection, try responseEvents(response)) }
                else { bridge.reply(connection, code: 200, content: try JSONSerialization.data(withJSONObject: response)) }
            } catch let issue as InputIssue {
                // 选区预检未启动审核。按正常模型回合返回提示，避免 Codex 将其作为断线重试。
                event.phase = "completed"
                event.http = 200
                event.reason = "等待补充审核范围"
                bridge.journal.record(event)
                let response = makeResponse(model: route, text: issue.message, usage: nil)
                if stream {
                    startStream(connection)
                    finishStream(connection, (try? responseEvents(response)) ?? Data())
                } else {
                    bridge.reply(connection, code: 200, content: (try? JSONSerialization.data(withJSONObject: response)) ?? Data())
                }
            } catch {
                event.phase = "failed"
                event.reason = (error as? AppFailure)?.message ?? (error as? ReviewClientError)?.localizedDescription ?? "直接审核未完成。"
                bridge.journal.record(event)
                if streaming {
                    let response = makeResponse(model: route, text: event.reason + "。运行记录可在审核浮窗查询。", usage: nil)
                    finishStream(connection, (try? responseEvents(response)) ?? Data())
                } else {
                    bridge.reply(connection, code: 422, content: (try? JSONSerialization.data(withJSONObject:
                        ["error": ["type": "review_request_error", "message": event.reason]])) ?? Data())
                }
            }
        }
    }

    private static func selectedAnswer(_ text: String, original: ReviewJSON) throws -> (goal: String, content: String)? {
        let pasted = text.hasPrefix("审核以下内容：") || text.hasPrefix("审核以下内容:")
        let goal: String
        let content: String
        if pasted {
            goal = "审核用户明确提交的文本，指出可以从文本本身核实的问题。"
            content = String(text.dropFirst("审核以下内容：".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if let command = text.range(of: #"^审核上(?:一条回复|一个回答|一条回答|一次回答)(?:[。！!？?]?$|\s*[:：])"#, options: .regularExpression) {
            let focus = text[command.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            goal = focus.isEmpty ? "审核上一个回答的准确性、逻辑和遗漏。" : focus
            let items = original["input"] as? [ReviewJSON] ?? []
            guard let user = items.lastIndex(where: { $0["role"] as? String == "user" }),
                  let answer = items[..<user].last(where: { item in
                      let phase = item["phase"] as? String
                      return item["type"] as? String == "message" && item["role"] as? String == "assistant"
                          && (phase == nil || phase == "final_answer")
                  }) else {
                throw InputIssue("本轮没有收到上一个回答的正文。请在这个对话中输入「审核以下内容：」，再粘贴想审核的段落。")
            }
            content = (answer["content"] as? [ReviewJSON] ?? [])
                .filter { $0["type"] as? String == "output_text" }
                .compactMap { $0["text"] as? String }.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else { return nil }
        guard !content.isEmpty, content.utf8.count <= 8_000 else {
            throw InputIssue("审核文本为空或超过 8 KB。请在这个对话中输入「审核以下内容：」，再粘贴想审核的段落。")
        }
        return (goal, content)
    }

    private static func rpc(_ op: String, _ args: ReviewJSON, root: URL) throws -> ReviewJSON {
        guard let value = try ReviewRPC.call(op, args, root: root) as? ReviewJSON else {
            throw ReviewClientError.failure("审核服务回执无效。")
        }
        return value
    }

    private static func startStream(_ connection: NWConnection) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { if $0 != nil { connection.cancel() } })
    }

    private static func sendChunk(_ connection: NWConnection, _ bytes: Data) {
        guard !bytes.isEmpty else { return }
        var chunk = Data((String(bytes.count, radix: 16) + "\r\n").utf8)
        chunk.append(bytes)
        chunk.append(Data("\r\n".utf8))
        connection.send(content: chunk, completion: .contentProcessed { if $0 != nil { connection.cancel() } })
    }

    private static func finishStream(_ connection: NWConnection, _ bytes: Data) {
        sendChunk(connection, bytes)
        connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    private static func makeResponse(model: String, text: String, usage: ReviewJSON?) -> ReviewJSON {
        ["id": "resp_review_" + UUID().uuidString, "object": "response", "created_at": Int(Date().timeIntervalSince1970),
         "model": model, "status": "completed", "output": [["type": "message",
             "id": "msg_review_" + UUID().uuidString, "role": "assistant", "status": "completed",
             "content": [["type": "output_text", "text": text, "annotations": []]]]],
         "error": NSNull(), "incomplete_details": NSNull(), "usage": usage.map { $0 as Any } ?? NSNull()]
    }

    private static func selectFiles(text: String, cwd: String) throws -> Selection {
        let root = URL(fileURLWithPath: cwd, isDirectory: true).resolvingSymlinksInPath()
        guard (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw InputIssue("当前 Codex 工作目录不存在。请先在 Codex 打开文件所在的项目。")
        }
        let expr = try NSRegularExpression(pattern: #"`([^`\r\n]+)`|"([^"\r\n]+)"|'([^'\r\n]+)'|[^\s，。；、：`"'<>()\[\]{},;]+"#)
        let extensions = Set(["txt", "md", "swift", "py", "js", "mjs", "ts", "tsx", "jsx", "json", "toml", "yaml", "yml",
            "html", "css", "c", "h", "cpp", "go", "rs", "sh", "rb", "java", "kt", "cs", "sql", "vue", "svelte", "xml", "plist"])
        let tokens = expr.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match -> String? in
            for index in 1..<match.numberOfRanges {
                if let range = Range(match.range(at: index), in: text) { return String(text[range]) }
            }
            guard let range = Range(match.range, in: text) else { return nil }
            return String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".:!?"))
        }
        var explicit: Set<String> = []
        for token in tokens {
            let path = token.hasPrefix("@") ? String(token.dropFirst()) : token
            if path.contains("://") { continue }
            let url = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)).standardizedFileURL
            let properties = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            // 识别可读文件或显式文本路径。指定的文件缺失时不转为整组 Git 变更。
            let looksLikeFile = extensions.contains(url.pathExtension.lowercased()) ||
                (path.contains("/") && properties?.isRegularFile == true)
            guard looksLikeFile else { continue }
            guard url.path.hasPrefix(root.path + "/"), properties?.isRegularFile == true else {
                throw InputIssue("指定的审核文件不在当前工作区或不可读。请核对工作区内的相对路径。")
            }
            explicit.insert(String(url.path.dropFirst(root.path.count + 1)))
        }
        let paths = try explicit.isEmpty ? changedFiles(root) : explicit
        var files: [String: String] = [:], omitted = 0, bytes = 0
        for path in paths.sorted() {
            let url = root.appendingPathComponent(path)
            let names = path.split(separator: "/")
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard !names.isEmpty, !names.contains(where: { $0.hasPrefix(".") }),
                  url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
                  values?.isRegularFile == true, let size = values?.fileSize, size <= 96_000,
                  let data = try? Data(contentsOf: url), data.count <= 96_000, !data.contains(0),
                  let value = String(data: data, encoding: .utf8) else {
                if !explicit.isEmpty { throw InputIssue("指定选区须为工作区内 96 KB 以内的 UTF-8 普通文件。") }
                omitted += 1
                continue
            }
            files[path] = value
            bytes += data.count
            guard files.count <= 24 && bytes <= 192_000 else {
                throw InputIssue("当前选区过大。请指定最多 24 个文件，总量不超过 192 KB。")
            }
        }
        guard !files.isEmpty else {
            if omitted > 0 {
                throw InputIssue("当前 Git 变更中没有可审核的文本文件。请在消息中指定工作区内的 UTF-8 文件。")
            }
            throw InputIssue("当前工作区没有可审核的 Git 变更。请指定要审核的文件。要在原对话审核回复，可以输入「审核上一个回答」。")
        }
        return Selection(root: root, files: files, kind: explicit.isEmpty ? "git" : "explicit", omitted: omitted)
    }

    private static func git(_ root: URL, _ arguments: [String]) throws -> (Int32, Data) {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "--no-pager", "-c", "core.hooksPath=/dev/null"] + arguments
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("GIT_") }
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_CONFIG_NOSYSTEM"] = "1"
        environment["GIT_CONFIG_GLOBAL"] = "/dev/null"
        process.environment = environment
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    private static func changedFiles(_ root: URL) throws -> Set<String> {
        guard try git(root, ["rev-parse", "--is-inside-work-tree"]).0 == 0 else { return [] }
        let diff = ["diff", "--name-only", "--diff-filter=ACMRT", "--no-ext-diff", "--no-textconv", "--relative", "-z"]
        let worktree = try git(root, diff + ["--", "."])
        let staged = try git(root, diff + ["--cached", "--", "."])
        let untracked = try git(root, ["ls-files", "--others", "--exclude-standard", "-z", "--", "."])
        guard worktree.0 == 0, staged.0 == 0, untracked.0 == 0 else {
            throw InputIssue("无法读取当前 Git 变更。请明确指定工作区内的审核文件。")
        }
        return Set((worktree.1 + staged.1 + untracked.1).split(separator: 0).compactMap { String(data: $0, encoding: .utf8) })
    }

    private static func usage(_ result: ReviewJSON) -> ReviewJSON? {
        guard let groups = result["totals"] as? [String: ReviewJSON], !groups.isEmpty else { return nil }
        func sum(_ key: String) -> Int? {
            var total = 0
            for group in groups.values {
                guard (group["missing"] as? [String: Int])?[key] == nil,
                      let value = (group["usage"] as? [String: Int])?[key] else { return nil }
                total += value
            }
            return total
        }
        guard let input = sum("input"), let output = sum("output"), let total = sum("total") else { return nil }
        var response: ReviewJSON = ["input_tokens": input, "output_tokens": output, "total_tokens": total]
        if let cached = sum("cached") { response["input_tokens_details"] = ["cached_tokens": cached] }
        if let reasoning = sum("reasoning") { response["output_tokens_details"] = ["reasoning_tokens": reasoning] }
        return response
    }

    private static func statusLabel(_ state: String) -> String {
        ["complete": "审核通过", "blocked": "审核已阻断", "draft": "等待本次授权", "approval": "等待授权",
         "final_approval": "等待人工结论", "ready": "审核排队中", "running": "审核运行中", "paused": "审核已暂停",
         "fused": "审核已熔断", "uncertain": "审核回执未定"][state] ?? "审核状态未定"
    }

    private static func answer(_ result: ReviewJSON, omitted: Int) -> String {
        let state = result["state"] as? String ?? ""
        let id = result["id"] as? String ?? ""
        let snapshot = (result["snapshot"] as? String ?? "")
        let revision = (result["profile"] as? String ?? "")
        var lines = ["## " + statusLabel(state), "任务 \(id) · 快照 \(snapshot.prefix(16)) · 配置 \(revision.prefix(12))"]
        if let error = result["error"] as? String, !error.isEmpty { lines.append(error) }
        if result["selection"] as? String == "answer" { lines.append("选区 本轮明确选中的对话文本") }
        else if let files = result["files"] as? [String] { lines.append("选区 " + files.joined(separator: "、")) }
        if omitted > 0 { lines.append("略过 \(omitted) 个隐藏、非普通文本或超限文件。") }
        if let evidence = result["evidence"] as? [ReviewJSON], !evidence.isEmpty {
            lines.append(result["work"] as? Bool == true ? "### 快照验收" : "### 基线证据")
            for item in evidence {
                let passed = item["passed"] as? Bool == true ? "通过" : "未通过"
                lines.append("- \(item["id"] ?? "") \(item["file"] ?? "") · \(item["test"] ?? "") · \(passed)")
            }
        }
        let reviews = result["reviews"] as? [String: ReviewJSON] ?? [:]
        let calls = result["calls"] as? [ReviewJSON] ?? []
        for call in calls where ["L2", "L2B"].contains(call["role"] as? String ?? "") {
            let role = call["role"] as? String ?? "L2"
            lines.append("- \(reviewNames[role] ?? role) · \(call["model"] ?? "未知") · 请求档位 \(call["requested"] ?? "渠道默认") · 回执档位 \(call["actual"] ?? "未知")")
        }
        for role in reviewReviewerRoles {
            guard let review = reviews[role] else { continue }
            lines.append("### \(reviewNames[role] ?? role) · \(review["model"] ?? "未知")")
            if let call = calls.last(where: { $0["role"] as? String == role && $0["status"] as? String == "completed" }) {
                lines.append("请求档位 " + (call["requested"] as? String ?? "未知") + " · 回执档位 " + (call["actual"] as? String ?? "未知"))
            }
            let verdict = review["verdict"] as? String ?? ""
            lines.append("结论 " + (["pass":"通过", "revise":"要求修正", "block":"阻断"][verdict] ?? "未知"))
            if let rationale = review["rationale"] as? String { lines.append(rationale) }
            for issue in review["issues"] as? [ReviewJSON] ?? [] {
                let severity = issue["severity"] ?? "未知"
                lines.append("- \(severity) · \(issue["finding"] ?? "")")
                lines.append("  位置 \(issue["location"] ?? "未知")。复现 \(issue["reproduction"] ?? "未知")。")
                if let refs = issue["evidence"] as? [String] { lines.append("  证据 " + refs.joined(separator: "、")) }
            }
        }
        if let groups = result["totals"] as? [String: ReviewJSON], !groups.isEmpty {
            lines.append("### 实际用量")
            for key in groups.keys.sorted() {
                let group = groups[key] ?? [:]
                let totals = group["usage"] as? [String: Int] ?? [:]
                let missing = group["missing"] as? [String: Int] ?? [:]
                let fields = [("input", "输入"), ("cached", "缓存命中"), ("output", "输出"), ("reasoning", "推理"), ("total", "总计")]
                let label = ["subscription":"订阅", "local":"本地", "metered":"按量", "custom":"外部 API"][key] ?? key
                lines.append("- " + label + " · " + fields.map { field, name in
                    let value = totals[field].map(String.init) ?? "未知"
                    return name + " " + value + (missing[field] != nil && totals[field] != nil ? "（含未知回执）" : "")
                }.joined(separator: " · "))
            }
        }
        if ["ready", "running", "draft", "approval", "final_approval", "paused"].contains(state) {
            lines.append("在审核浮窗按任务号查看进度或完成授权。")
            lines.append("稍后在本对话输入「查看审核结果：\(id)」。")
        }
        if result["work"] as? Bool == true {
            if let changes = result["proposedFiles"] as? [String: String] {
                if changes.isEmpty {
                    lines.append("已通过审核的快照没有文件变更。")
                } else if let data = try? JSONSerialization.data(withJSONObject: changes, options: [.sortedKeys]),
                          let contents = String(data: data, encoding: .utf8) {
                    // JSON 改写反引号，避免文件内容结束 Markdown 代码块。
                    lines += ["### 已审核的建议文件", "```json", contents.replacingOccurrences(of: "`", with: "\\u0060"), "```"]
                }
            }
            lines.append("执行成果留在任务快照，原项目文件保持原样。")
        } else {
            lines.append("本次审核只读。")
        }
        return lines.joined(separator: "\n")
    }
}
