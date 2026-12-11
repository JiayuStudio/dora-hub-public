import Foundation
import Darwin
import os

@main struct RuntimeBoot {
    static func main() {
        do { try PublicEdition.prepare() } catch { fputs((error.localizedDescription + "\n"), stderr); exit(78) }
        let env = ProcessInfo.processInfo.environment
        // Official Node sandbox re-entry has a sanitised environment.
        let candidates = [env["CODEX_API_REAL_CLI"]].compactMap { $0 } +
            ["/Applications/ChatGPT.app", "/Applications/Codex.app"].compactMap { path -> String? in
                guard Bundle(path: path)?.bundleIdentifier == "com.openai.codex" else { return nil }
                return path + "/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
            }
        guard let executable = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { exit(78) }
        var arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.contains("app-server"), let options = env["CODEX_API_RUNTIME_OPTIONS"],
           let text = try? String(contentsOfFile: options, encoding: .utf8) {
            let allowed: Set<String> = ["model", "model_provider", "openai_base_url", "model_catalog_json", "model_reasoning_effort", "web_search"]
            var section = ""
            for line in text.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("[") { section = trimmed }
                let key = trimmed.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) ?? ""
                if section.isEmpty && allowed.contains(key) { arguments += ["-c", trimmed] }
                if section == "[model_providers.api_bridge]", !trimmed.hasPrefix("["), !key.isEmpty { arguments += ["-c", "model_providers.api_bridge." + trimmed] }
            }
            if let profile = env["CODEX_API_RUNTIME_PROFILE"], let home = env["CODEX_HOME"],
               let line = text.split(separator: "\n").first(where: { $0.hasPrefix("openai_base_url = ") }),
               let url = URL(string: line.dropFirst("openai_base_url = ".count).trimmingCharacters(in: CharacterSet(charactersIn: "\""))),
               url.scheme == "http", url.host == "127.0.0.1", url.path == "/v1", let port = url.port {
                restoreBridge(profile: URL(fileURLWithPath: profile), home: URL(fileURLWithPath: home), url: url, port: port)
            }
            arguments += ["-c", "skills.max_context_tokens=10000", "-c", "project_doc_max_bytes=65536"]
        }
        let command = [executable] + arguments
        // 凭据通过现有本机健康请求检查。
        let strings = command.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        var argv = strings + [nil]
        execv(command[0], &argv)
        exit(127)
    }

    // Managed desktop re-entry can outlive the loopback worker. Reconnect on the
    // original port without touching the official application's config or account.
    static func restoreBridge(profile: URL, home: URL, url: URL, port: Int) {
        let tools = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        let root = tools.deletingLastPathComponent().resolvingSymlinksInPath()
        guard profile.resolvingSymlinksInPath().path.hasPrefix(root.appendingPathComponent("profiles").path + "/"),
              let token = try? String(contentsOf: profile.appendingPathComponent("bridge-token"), encoding: .utf8) else { return }
        func healthy() -> Bool {
            var request = URLRequest(url: url.appendingPathComponent("health"), timeoutInterval: 0.6)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            let signal = DispatchSemaphore(value: 0)
            let state = OSAllocatedUnfairLock(initialState: false)
            let task = URLSession.shared.dataTask(with: request) { data, response, _ in
                let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
                state.withLock { $0 = (response as? HTTPURLResponse)?.statusCode == 200 && object?["gatewayID"] is String }
                signal.signal()
            }
            task.resume()
            if signal.wait(timeout: .now() + 0.75) == .timedOut { task.cancel(); return false }
            return state.withLock { $0 }
        }
        if healthy() { return }
        let worker = Process()
        worker.executableURL = tools.appendingPathComponent("APIBridge")
        worker.arguments = [profile.path, home.appendingPathComponent("auth.json").path]
        var env = ProcessInfo.processInfo.environment
        env["CODEX_API_BIND_PORT"] = String(port)
        worker.environment = env
        worker.standardInput = FileHandle.nullDevice
        worker.standardOutput = FileHandle.nullDevice
        worker.standardError = FileHandle.nullDevice
        try? worker.run()
        for _ in 0..<10 {
            if healthy() { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        fputs("本机 API 桥连接未恢复，请从启动器重新启动。\n", stderr)
    }

}
