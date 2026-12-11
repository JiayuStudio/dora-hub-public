import Foundation

enum ReviewRPC {
    static func call(_ operation: String, _ arguments: ReviewJSON, root: URL, reviewHome: String? = nil,
                     connectedOnly: Bool = false) throws -> Any {
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("Review/reviewctl.py")
        let pointer = root.appendingPathComponent("runtime-tools/review-client-path")
        let runtime = (try? String(contentsOf: pointer, encoding: .utf8)).flatMap {
            $0.hasSuffix("/Contents/Resources/Review/reviewctl.py") ? URL(fileURLWithPath: $0) : nil
        }
        guard let script = [bundled, runtime].compactMap({ $0 }).first(where: {
            FileManager.default.isReadableFile(atPath: $0.path)
        }) else { throw ReviewClientError.failure("安装包缺少本地审核服务") }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", script.path, operation] + (connectedOnly ? ["--connected-only"] : [])
        var environment = ProcessInfo.processInfo.environment
        environment["TEAM_REVIEW_HOME"] = reviewHome ?? root.appendingPathComponent("signal-v35").path
        environment["TEAM_MODEL_LIBRARY"] = root.path
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let data = try JSONSerialization.data(withJSONObject: arguments)
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: data)
        try input.fileHandleForWriting.close()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let response = try? JSONSerialization.jsonObject(with: bytes) as? ReviewJSON,
              response["ok"] as? Bool == true, let value = response["data"] else {
            let error = (try? JSONSerialization.jsonObject(with: bytes) as? ReviewJSON)?["error"] as? String
            throw ReviewClientError.failure(error ?? "本地审核服务未返回结果")
        }
        return value
    }
}
