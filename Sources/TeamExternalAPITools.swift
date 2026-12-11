import Foundation

struct TeamAPIPath: Equatable, Sendable {
    var id: String
    var name: String
    var tool: Bool = false
}

enum TeamExternalAPITools {
    private static let bridgeCalls: Set<String> = ["call_service", "submit_video", "poll_video", "web_search", "web_fetch"]
    private static let knownHosts = [
        "juapi.net": "JuAPI", "www.juapi.net": "JuAPI", "api.openai.com": "OpenAI API",
        "api.deepseek.com": "DeepSeek", "generativelanguage.googleapis.com": "Gemini",
        "open.bigmodel.cn": "智谱", "dashscope.aliyuncs.com": "通义", "api.minimax.cn": "MiniMax",
        "api.ktcoding.cn": "KTCoding"
    ]

    static func isTeamJuAPIRequest(_ name: String) -> Bool {
        let parts = name.lowercased().replacingOccurrences(of: "__", with: ".").split(separator: ".")
        let server = parts.dropLast().joined(separator: ".")
        return (server == "mcp.team_juapi" || server == "team_juapi") &&
            parts.last.map { ["call_service", "web_search", "web_fetch"].contains($0) } == true
    }

    // JuAPI MCP 按键排序写回执。只读取正文之前的短头，长回执也能识别。
    static func juapiHTTP(in head: String) -> Int? {
        let header = #"\{"http":[1-5][0-9]{2},"model":"[A-Za-z0-9_.:/-]{1,192}","provider":"JuAPI","result":"#
        guard let range = head.range(of: header, options: .regularExpression) else { return nil }
        return Int(head[range].dropFirst(#"{"http":"#.count).prefix(3))
    }

    static func targets(name: String, input: String) -> [String] {
        let name = name.lowercased().replacingOccurrences(of: "__", with: ".")
        let input = String(input.prefix(32_768))
        let found: [String]
        if name == "exec" || name == "functions.exec" {
            guard input.contains("exec_command") || input.contains("call_service") else { return [] }
            found = wrappedCalls(input)
        } else {
            guard name == "exec_command" || name == "functions.exec_command" || name == "mcp.node_repl.js" ||
                  name.hasPrefix("mcp.api_services.") || name.hasPrefix("api_services.") else { return [] }
            guard let args = try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any] else { return [] }
            if name.hasSuffix("exec_command") { found = commandTargets(args["cmd"] as? String ?? "") }
            else if name == "mcp.node_repl.js" { found = clientTargets(args["code"] as? String ?? "", python: false) }
            else if bridgeCalls.contains(name.split(separator: ".").last.map(String.init) ?? "") {
                found = [bridgeName(args["provider_id"] as? String)]
            } else { found = [] }
        }
        var seen = Set<String>()
        return Array(found.filter { seen.insert($0).inserted }.prefix(8))
    }

    private static func bridgeName(_ provider: String?) -> String {
        let value = provider?.lowercased() ?? ""
        if value == "juapi" || value.hasPrefix("juapi-") { return "JuAPI" }
        return knownHosts[value] ?? "API 桥"
    }

    private static func endpoint(_ raw: String) -> String? {
        guard let url = URLComponents(string: raw), ["https", "http"].contains(url.scheme ?? ""),
              url.user == nil, url.password == nil, let host = url.host?.lowercased(), host.contains("."),
              !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
              host.split(separator: ".").last?.contains(where: \.isLetter) == true else { return nil }
        let path = url.path.lowercased()
        let hostedAPI = knownHosts[host] != nil && !["juapi.net", "www.juapi.net"].contains(host)
        if hostedAPI || host.hasPrefix("api.") || path.hasPrefix("/api/") || path.hasPrefix("/backend-api/") ||
            path.range(of: #"^/v[0-9]+(?:/|$)"#, options: .regularExpression) != nil {
            return knownHosts[host] ?? String(host.prefix(90))
        }
        return nil
    }

    private static func wrappedCalls(_ code: String) -> [String] {
        let tokens = TeamHostTools.lex(code)
        var names: [String] = []
        for i in tokens.indices where i + 4 < tokens.count {
            guard tokens[i] == .word("tools"), tokens[i + 1] == .mark("."),
                  case .word(let callee) = tokens[i + 2], tokens[i + 3] == .mark("("),
                  tokens[i + 4] == .mark("{") else { continue }
            if callee == "exec_command", let cmd = literalField("cmd", tokens: tokens, after: i + 4) {
                names += commandTargets(cmd)
            } else if callee == "mcp__api_services__call_service" {
                names.append(bridgeName(literalField("provider_id", tokens: tokens, after: i + 4)))
            }
        }
        return names
    }

    private static func literalField(_ key: String, tokens: [TeamHostTools.Token], after index: Int) -> String? {
        var depth = 1
        for j in (index + 1)..<tokens.count {
            if depth == 1, j + 2 < tokens.count, tokens[j] == .word(key) || tokens[j] == .literal(key),
               tokens[j + 1] == .mark(":"), case .literal(let value) = tokens[j + 2] { return value }
            if tokens[j] == .mark("{") { depth += 1 }
            if tokens[j] == .mark("}") { depth -= 1 }
            if depth == 0 { break }
        }
        return nil
    }

    private static func commandTargets(_ command: String) -> [String] {
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = command.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let words = shellWords(firstLine.hasSuffix("\\") ? command : firstLine)
        guard let first = words.first else { return [] }
        let executable = URL(fileURLWithPath: first).lastPathComponent
        if executable == "curl" {
            var results: [String] = [], consumesValue = false
            let options: Set<String> = ["-H", "--header", "-d", "--data", "--data-raw", "--data-binary", "--data-urlencode",
                "--json", "-F", "--form", "-o", "--output", "-u", "--user", "-e", "--referer", "-x", "--proxy", "-b", "--cookie", "-T", "--upload-file"]
            for word in words.dropFirst() {
                if consumesValue { consumesValue = false; continue }
                if options.contains(word) { consumesValue = true; continue }
                if let name = endpoint(word.hasPrefix("--url=") ? String(word.dropFirst(6)) : word) { results.append(name) }
            }
            return results
        }
        let python = executable == "python" || executable == "python3"
        guard python || executable == "node" else { return [] }
        if python, words.count >= 4, words[1].hasSuffix("/api-bridge-services/scripts/invoke.py"), bridgeCalls.contains(words[2]),
           let args = try? JSONSerialization.jsonObject(with: Data(words[3].utf8)) as? [String: Any] {
            return [bridgeName(args["provider_id"] as? String)]
        }
        if let inline = words.firstIndex(of: python ? "-c" : "-e"), words.indices.contains(inline + 1) {
            return clientTargets(words[inline + 1], python: python)
        }
        guard let opener = firstLine.range(of: "<<"),
              let newline = command.firstIndex(of: "\n") else { return [] }
        let marker = firstLine[opener.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "-'\" \t"))
        guard !marker.isEmpty, !marker.contains(where: \.isWhitespace) else { return [] }
        let body = command[command.index(after: newline)...].split(separator: "\n", omittingEmptySubsequences: false)
            .prefix { $0.trimmingCharacters(in: .whitespaces) != marker }.joined(separator: "\n")
        return clientTargets(body, python: python)
    }

    private static func clientTargets(_ code: String, python: Bool) -> [String] {
        let tokens = TeamHostTools.lex(code, hashComments: python)
        let opensRequest = tokens.indices.contains { i in
            i + 1 < tokens.count && (tokens[i] == .word("urlopen") ||
                (i >= 2 && tokens[i] == .word("open") && tokens[i - 1] == .mark(".") && tokens[i - 2] == .word("opener"))) &&
                tokens[i + 1] == .mark("(")
        }
        return tokens.indices.compactMap { i in
            guard i + 2 < tokens.count, tokens[i + 1] == .mark("("), case .literal(let url) = tokens[i + 2],
                  case .word(let method) = tokens[i] else { return nil }
            if python {
                let receiver = i >= 2 && tokens[i - 1] == .mark(".") ? tokens[i - 2] : nil
                let request = method == "request" && receiver == .word("request") && opensRequest
                let requests = ["get", "post", "put", "patch", "delete"].contains(method) && receiver == .word("requests")
                guard method == "urlopen" || request || requests else { return nil }
            } else {
                guard method == "fetch", i == 0 || tokens[i - 1] != .mark(".") else { return nil }
            }
            return endpoint(url)
        }
    }

    private static func shellWords(_ command: String) -> [String] {
        var words: [String] = [], word = "", quote: Character?, escaped = false
        for c in command {
            if escaped { if !c.isNewline { word.append(c) }; escaped = false; continue }
            if c == "\\" && quote != "'" { escaped = true; continue }
            if let active = quote {
                if c == active { quote = nil } else { word.append(c) }
                continue
            }
            if c == "'" || c == "\"" { quote = c; continue }
            if ";|&<>".contains(c) || (word.isEmpty && c == "#") { break }
            if c.isWhitespace { if !word.isEmpty { words.append(word); word = "" }; continue }
            word.append(c)
        }
        if !word.isEmpty && quote == nil { words.append(word) }
        return words
    }
}

extension RouteEvent {
    var externalAPIPath: TeamAPIPath? {
        guard destination == "api", !provider.isEmpty else { return nil }
        return TeamAPIPath(id: "route:" + id, name: isGatewayCall ? "网关 · " + provider : provider)
    }

}
