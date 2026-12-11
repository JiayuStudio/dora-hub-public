import Foundation

struct SignalMemoryReceipt: Decodable {
    let at: Double
    let count: Int
    let issue: String?
}

enum SignalMemoryRuntime {
    static func directory(_ root: URL) -> URL { root.appendingPathComponent("openviking-auto") }
    static func enabled(_ root: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory(root).appendingPathComponent("enabled").path) &&
            FileManager.default.fileExists(atPath: root.appendingPathComponent("openviking-connections/main.json").path)
    }
    static func permitsOutsideCodex(_ root: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory(root).appendingPathComponent("external-recall").path)
    }

    static func call(_ operation: String, root: URL, args: ReviewJSON = [:]) -> ReviewJSON {
        let pointer = root.appendingPathComponent("runtime-tools/review-client-path")
        let runtime = (try? String(contentsOf: pointer, encoding: .utf8)).flatMap {
            $0.hasSuffix("/Contents/Resources/Review/reviewctl.py")
                ? URL(fileURLWithPath: $0).deletingLastPathComponent() : nil
        }
        let bundle = Bundle.main.resourceURL?.appendingPathComponent("Review")
        guard let script = [bundle, runtime].compactMap({ $0?.appendingPathComponent("signal_memory_auto.py") })
            .first(where: { FileManager.default.isReadableFile(atPath: $0.path) }),
              let bytes = try? JSONSerialization.data(withJSONObject: args) else { return [:] }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", script.path, operation, root.path]
        var environment = ProcessInfo.processInfo.environment
        environment["DORA_PUBLIC_LIBRARY"] = root.path
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: bytes)
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (try JSONSerialization.jsonObject(with: data) as? ReviewJSON) ?? [:]
        } catch { return [:] }
    }

    static func setMarker(_ enabled: Bool, name: String, root: URL) throws {
        let folder = directory(root)
        let marker = folder.appendingPathComponent(name)
        if enabled {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try privateWrite(Data(), to: marker)
        } else if FileManager.default.fileExists(atPath: marker.path) {
            try FileManager.default.removeItem(at: marker)
        }
    }

    static func receipts(_ root: URL) -> (SignalMemoryReceipt?, SignalMemoryReceipt?, Int) {
        let folder = directory(root)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("pending").path)) ?? []
        func read(_ name: String) -> SignalMemoryReceipt? {
            guard let bytes = try? Data(contentsOf: folder.appendingPathComponent(name + ".json")) else { return nil }
            return try? JSONDecoder().decode(SignalMemoryReceipt.self, from: bytes)
        }
        return (read("read"), read("write"), entries.filter { $0.hasSuffix(".json") }.count)
    }

    static func flushPending(_ root: URL) {
        let pending = directory(root).appendingPathComponent("pending")
        guard enabled(root), (try? FileManager.default.contentsOfDirectory(atPath: pending.path))?
            .contains(where: { $0.hasSuffix(".json") }) == true else { return }
        _ = call("flush", root: root)
    }
}
