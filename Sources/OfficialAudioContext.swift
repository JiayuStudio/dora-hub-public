import Foundation

func projectUnsupportedToolAudio(_ original: [String: Any]) -> [String: Any]? {
    guard var items = original["input"] as? [[String: Any]] else { return nil }
    func isAudio(_ item: [String: Any]) -> Bool { item["type"] as? String == "input_audio" }
    // Keep directly attached audio on the original path so its failure remains visible.
    guard !items.contains(where: { item in
        isAudio(item) || (item["content"] as? [[String: Any]] ?? []).contains(where: isAudio)
    }) else { return nil }

    let omitted = ["type": "input_text", "text": "[The tool returned audio that this endpoint could not accept. Use a supported audio tool if you need to analyze it.]"]
    var replaced = false
    for index in items.indices {
        guard ["function_call_output", "custom_tool_call_output"].contains(items[index]["type"] as? String ?? ""),
              let output = items[index]["output"] as? [[String: Any]],
              output.contains(where: isAudio) else { continue }
        items[index]["output"] = output.map { isAudio($0) ? omitted : $0 }
        replaced = true
    }
    guard replaced else { return nil }
    var body = original
    body["input"] = items
    return body
}

final class OfficialAudioCompatibility: @unchecked Sendable {
    private let file: URL
    private let lock = NSLock()
    private var rejected: [String: Date]
    private let lifetime: TimeInterval = 24 * 60 * 60
    init(root: URL) {
        file = root.appendingPathComponent("official-audio-compatibility.json")
        rejected = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) } ?? [:]
    }
    private func key(_ account: String, _ model: String, _ suffix: String) -> String { account + "|" + model + "|" + suffix }
    func unavailable(account: String, model: String, suffix: String, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let date = rejected[key(account, model, suffix)] else { return false }
        return now.timeIntervalSince(date) >= 0 && now.timeIntervalSince(date) < lifetime
    }
    func recordRejection(account: String, model: String, suffix: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        rejected = rejected.filter { now.timeIntervalSince($0.value) >= 0 && now.timeIntervalSince($0.value) < lifetime }
        rejected[key(account, model, suffix)] = now
        // Only capability metadata is persisted. No request, audio or server body.
        if let data = try? JSONEncoder().encode(rejected) { try? privateWrite(data, to: file) }
    }
}
