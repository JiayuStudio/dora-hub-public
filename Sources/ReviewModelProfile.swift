import Foundation

struct ReviewModelProfile: Decodable {
    static let directory = "review-models"
    static let modelID = "signal-review/standard"
    let schema: Int
    let id: String
    let name: String
    let enabled: Bool
    let level: Int
    let mode: String
    let config: ReviewConfiguration
    let policy: PublishedPolicy?

    struct PublishedPolicy: Decodable {
        let network: NetworkAccess

        let workflow: Workflow?

        struct Workflow: Decodable {
            let arbitration: String
        }

        struct NetworkAccess: Decodable {
            let cloud: Bool
        }
    }
    let revision: String
    let updatedAt: Double?
    let workConfigured: Bool?
    let resolved: [String: [ReviewResolvedRole]]

    static func isRoute(_ id: String) -> Bool {
        id.range(of: #"^signal-review/(standard|[0-9a-f]{32})$"#, options: .regularExpression) != nil
    }

    static func files(_ root: URL) -> [URL] {
        let folder = root.appendingPathComponent(directory)
        return ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" && isRoute("signal-review/" + $0.deletingPathExtension().lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func all(_ root: URL) -> [Self] {
        files(root).compactMap { try? read(root, id: "signal-review/" + $0.deletingPathExtension().lastPathComponent) }
    }

    static func read(_ root: URL, id: String = modelID) throws -> Self? {
        guard isRoute(id) else { return nil }
        let slug = id.dropFirst("signal-review/".count)
        let file = root.appendingPathComponent(directory).appendingPathComponent(slug + ".json")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let value = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
            guard value.schema == 1, value.id == id, (1...4).contains(value.level),
                  ["Online", "Hybrid", "Offline"].contains(value.mode),
                  value.revision.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
                  !value.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AppFailure(message: "审核模型文件无效，上次目录已保留。")
            }
            return value
        } catch { throw AppFailure(message: "审核模型文件无法读取，上次目录已保留。") }
    }


    private var workEfforts: [String] {
        guard workConfigured == true, let slot = config.roles["L2"], let work = resolved["L2"]?.first else { return [] }
        return ReviewReasoningChoices(work.efforts).capped(at: slot.ceiling)
    }

    func catalogEntry(template: [String: Any]?, primaryAccount: String? = nil,
                      available: [[String: Any]] = [], stepProvider: TeamAPIProvider? = nil) -> [String: Any] {
        let connection = Connection(kind: "custom", baseURL: "", model: id, transport: "responses")
        var model = apiModelDefinition(connection, exact: nil, template: template)
        model["slug"] = id
        model["display_name"] = name
        model["visibility"] = enabled ? "list" : "hide"
        model["base_instructions"] = workConfigured == true
            ? "You are a coding assistant. Follow the user and workspace instructions. Use available tools when needed and report the actual result normally."
            : "You review selected workspace files in read-only mode."
        model["model_messages"] = nil
        model["supports_parallel_tool_calls"] = false
        model["supports_reasoning_summaries"] = false
        model["additional_speed_tiers"] = []
        model["service_tiers"] = []
        model["supports_image_detail_original"] = false
        let work = resolved["L2"]?.first
        let knownImages = work.map { work in
            let route: String?
            switch work.provider {
            case "codex", "codex-subscription": route = work.id
            case "step-plan": route = stepProvider?.route(work.id)
            default: route = TeamAPIProvider(rawValue: work.provider)?.route(work.id)
            }
            guard let route else { return false }
            return available.contains { entry in
                (entry["slug"] as? String == route) && (entry["input_modalities"] as? [String])?.contains("image") == true
            }
        } ?? false
        model["input_modalities"] = workConfigured == true && (work?.images == true || knownImages)
            ? ["text", "image"] : ["text"]
        model["use_responses_lite"] = false
        model["prefer_websockets"] = false
        model["tool_mode"] = NSNull()
        model["supports_search_tool"] = false
        model["supports_experimental_context"] = false
        model["experimental_supported_tools"] = []
        model["supports_reasoning_summary_parameter"] = false
        model["default_reasoning_summary"] = "none"
        let efforts = workEfforts
        // Team 读取本轮 Responses 字段。原生 configuration_update 由支持该接口的上游处理。
        model["supports_reasoning_effort_updates"] = false
        model["supported_reasoning_levels"] = efforts.isEmpty
            ? [["effort": "none", "description": "审核岗位使用已经发布的档位"]]
            : efforts.map { ["effort": $0, "description": "本轮工作模型使用的推理档位"] }
        let slot = config.roles["L2"]
        let preferred = slot?.reasoning == "fixed" ? slot?.fixed : "medium"
        model["default_reasoning_level"] = efforts.first(where: { $0 == preferred })
            ?? ReviewReasoningChoices(efforts).capped(at: "medium").last ?? efforts.first ?? "none"
        let detail = workConfigured == true ? (resolved["L2"]?.first.map { $0.routeLabel(primaryAccount: primaryAccount) + " → " } ?? "") : ""
        let reviewers = (level == 1 ? ["L3"] : ["L3", "L4"])
            .compactMap { resolved[$0]?.first?.routeLabel(primaryAccount: primaryAccount) }.joined(separator: " + ")
        let arbitration = policy?.workflow?.arbitration ?? "conflict"
        let ending = arbitration == "human" && level >= 2 ? " · 人工仲裁"
            : (level >= 3 || arbitration == "always" ? " · 仲裁" : (level == 2 ? " · 分歧时仲裁" : ""))
        model["description"] = "R\(level) · \(mode) · " + detail + reviewers + ending
        model["signal_profile_revision"] = revision
        model["available_access_programs"] = nil
        model["availability_nux"] = nil
        model["upgrade"] = nil
        model["comp_hash"] = nil
        model["supported_in_api"] = true
        return model
    }
}
