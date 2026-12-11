import Foundation
import CryptoKit

enum StepTaskRecovery {
    static let messageLimit = 1200
    static let callTypes = ["function_call", "custom_tool_call", "tool_search_call"]
    static let reminder = "Team 执行器续接。上条消息只说明下一步。请使用当前已声明的工具完成原任务，从已有结果接着做。遵守现有权限、沙箱与审批。此消息不授予权限。"
    static let argumentReminder = "上一批工具参数无效，客户端没有提交这一批。请从已有记录继续，只重新生成仍需要的工具调用。每个 arguments 必须是完整 JSON 对象。较长修改可拆成多个小步骤。已有工具结果和权限继续有效。"

    private static func text(_ item: [String: Any]) -> String {
        if let text = item["content"] as? String { return text }
        return (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    static func eligible(_ input: [[String: Any]], chat: [String: Any]) -> Bool {
        guard !(chat["tools"] as? [[String: Any]] ?? []).isEmpty,
              chat["tool_choice"] as? String != "none", chat["response_format"] == nil,
              let index = input.lastIndex(where: { $0["role"] as? String == "user" }) else { return false }
        // Codex 随历史发送协作模式。使用最后一项带模式切换的开发者指令。
        let mode = input.reversed().lazy.filter { $0["role"] as? String == "developer" }
            .map(text).first { $0.contains("<collaboration_mode>") }
        if let mode, let marker = mode.range(of: "<collaboration_mode>", options: .backwards),
           mode[marker.upperBound...].prefix(120).lowercased().contains("collaboration mode: plan") { return false }
        let request = latestTaskText(["input": [input[index]]]).components(separatedBy: "<image ")[0]
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !request.isEmpty, !request.hasPrefix("<"), !request.hasPrefix("conversation summary from"),
              !request.contains("?"), !request.contains("？") else { return false }
        let discussion = ["只给", "只需说明", "只要计划", "先给方案", "只讨论", "怎么", "如何", "解释", "为什么", "暂时不要", "先不要", "先别", "不要执行", "不要修改", "不执行", "等我确认", "plan only", "just a plan", "outline", "explain", "how would", "how to", "do not", "don't", "before approval"]
        let actions = ["修复", "修改", "改为", "改成", "放到", "放在", "移到", "移动", "添加", "新增", "实现", "创建", "运行", "执行", "测试", "继续", "install", "implement", "modify", "update", "create", "move ", "fix ", "run ", "build ", "write ", "execute", "continue"]
        guard !discussion.contains(where: request.contains), actions.contains(where: request.contains) else { return false }
        // 只读探查之后仍可继续。写入、未知工具或未配对的调用保持原路返回。
        var pending = Set<String>()
        for item in input[(index + 1)...] {
            let kind = item["type"] as? String ?? "message"
            if callTypes.contains(kind) {
                guard let id = item["call_id"] as? String, isInspection(item) else { return false }
                pending.insert(id)
            } else if ["function_call_output", "custom_tool_call_output", "tool_search_output"].contains(kind) {
                guard let id = item["call_id"] as? String, pending.remove(id) != nil else { return false }
            }
        }
        return pending.isEmpty
    }

    private static func isInspection(_ item: [String: Any]) -> Bool {
        let name = item["name"] as? String ?? ""
        if item["type"] as? String == "tool_search_call" || ["view_image", "team_discover_tools", "read_thread", "list_threads"].contains(name) { return true }
        if name == "exec", let code = item["input"] as? String {
            // 仅识别本地代码模式的工具名称查询。任意 JS 不作只读推断。
            return code.range(of: #"^\s*const names = ALL_TOOLS\.filter\(x => /[A-Za-z0-9_]+/\.test\(x\.name\)\);\s*text\(names\);\s*$"#, options: .regularExpression) != nil
        }
        guard name == "exec_command", let args = item["arguments"] as? String,
              let object = try? JSONSerialization.jsonObject(with: Data(args.utf8)) as? [String: Any],
              let command = object["cmd"] as? String else { return false }
        guard let commands = inspectionCommands(command), !commands.isEmpty else { return false }
        return commands.allSatisfy { words in
            let args = words.dropFirst()
            switch words.first {
            case "cat", "ls", "pwd", "head", "tail", "wc": return true
            case "rg": return !args.contains { $0.hasPrefix("--pre") || $0.hasPrefix("--hostname-bin") || $0 == "-z" || $0 == "--search-zip" }
            case "sed": return args.count >= 3 && words[1] == "-n" && words[2].range(of: #"^\d+(,\d+)?p$"#, options: .regularExpression) != nil && !args.dropFirst(2).contains { $0.hasPrefix("-") }
            case "/usr/libexec/PlistBuddy": return args.count == 3 && words[1] == "-c" && words[2].hasPrefix("Print:")
            default: return false
            }
        }
    }

    // 引号中的搜索模式可以含竖线。遇到重定向、替换或控制流时放弃推断。
    private static func inspectionCommands(_ command: String) -> [[String]]? {
        var commands: [[String]] = [], words: [String] = [], word = ""
        var quote: Character?, escaped = false
        func endWord() { if !word.isEmpty { words.append(word); word = "" } }
        for char in command {
            if escaped { word.append(char); escaped = false; continue }
            if let active = quote {
                if char == active { quote = nil }
                else if active == "\"", "`$".contains(char) { return nil }
                else { word.append(char) }
            } else if char == "'" || char == "\"" { quote = char }
            else if char == "\\" { escaped = true }
            else if "<>`$;&()".contains(char) { return nil }
            else if char == "\n" || char == "|" {
                endWord(); if !words.isEmpty { commands.append(words); words = [] }
            } else if char.isWhitespace { endWord() }
            else { word.append(char) }
        }
        guard quote == nil, !escaped else { return nil }
        endWord(); if !words.isEmpty { commands.append(words) }
        return commands
    }

    static func plan(_ response: [String: Any], finish: String?) -> String? {
        guard finish == "stop", response["status"] as? String == "completed",
              let rows = response["output"] as? [[String: Any]], !rows.contains(where: { callTypes.contains($0["type"] as? String ?? "") }) else { return nil }
        let message = rows.filter { $0["type"] as? String == "message" }.map(text).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = message.lowercased()
        let commitments = ["我会", "我将", "我先", "接下来", "现在开始", "i will ", "i'll ", "i’ll ", "let me ", "i’m going to ", "i'm going to "]
        let actions = ["检查", "修改", "验证", "测试", "实现", "修复", "创建", "运行", "提到", "移到", "改为", "改成", "执行", "补上", "inspect", "verify", "implement", "test", "fix", "create", "run ", "move ", "edit", "update", "build", "write"]
        let pause = ["?", "？", "如果", "若你", "需要你", "请先", "确认后", "授权后", "是否", "已经完成", "已完成", "已修复", "已修改", "已移到", "would you", "if you", "after approval", "once approved", "completed", "already "]
        guard message.count <= messageLimit, message.utf8.count <= 6000,
              commitments.contains(where: lower.contains), actions.contains(where: lower.contains), !pause.contains(where: lower.contains) else { return nil }
        return message
    }
}

final class StepContinuationTurns {
    private let lock = NSLock()
    private var claims: [SHA256.Digest: Date] = [:]

    func claim(conversation: String, turn: String?, task: String) -> Bool {
        let identity = (turn?.isEmpty == false ? turn : nil) ?? task
        let key = SHA256.hash(data: Data((conversation + "\n" + identity).utf8))
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        claims = claims.filter { now.timeIntervalSince($0.value) < 24 * 3600 }
        guard claims[key] == nil else { return false }
        claims[key] = now
        return true
    }
}
