import Foundation

struct FallbackChoice: Codable, Identifiable, Equatable {
    var id: String // full model route: api/provider/model or official/account/model
    var name: String
}

struct FallbackPolicy: Codable {
    var custom = false
    var includeOfficial = false
    var choices: [FallbackChoice] = []
    static func read(_ root: URL) throws -> Self {
        let file = root.appendingPathComponent("fallback-policy.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        let policy = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        guard Set(policy.choices.map(\.id)).count == policy.choices.count,
              policy.choices.allSatisfy({ value in
                  let parts = value.id.split(separator: "/", maxSplits: 2)
                  return parts.count == 3 && ["api", "official"].contains(String(parts[0])) && parts[2] != "codex-auto-review"
              }) else { throw AppFailure(message: "兜底顺序配置无效，请在启动器重新保存。") }
        return policy
    }
    func save(_ root: URL) throws { try privateWrite(JSONEncoder().encode(self), to: root.appendingPathComponent("fallback-policy.json")) }
    var summary: String {
        custom ? (choices.isEmpty ? "无兜底 · 失败后提示" : choices.map(\.name).joined(separator: " → ")) : "ChatGPT 按账号顺序兜底"
    }
    func routes(after primary: String, officialModel: String) -> [String] {
        let ids = custom ? choices.map(\.id) : ["official/auto/" + officialModel]
        return ids.filter { $0 != primary }
    }
}
