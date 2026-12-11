import Foundation

enum SignalLocalCatalog {
    static let prefix = "signal/local/"
    static let defaultModel = prefix + "granite"

    private struct Descriptor: Decodable {
        let id: String
        let name: String
        let contextWindow: Int
        let maxOutput: Int
    }

    private struct Pin: Decodable {
        let repo: String
        let revision: String
        let file: String
        let bytes: Int
        let codex: Descriptor?
    }

    static func entries(root: URL, template: [String: Any]?) -> [[String: Any]] {
        let manager = FileManager.default
        let toolFile = root.appendingPathComponent("local-tools/llama-server.path")
        let selected = (try? String(contentsOf: toolFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let backend = selected.flatMap { path -> URL? in
            let url = URL(fileURLWithPath: path)
            return path.hasPrefix("/") && url.lastPathComponent == "llama-server" ? url.resolvingSymlinksInPath() : nil
        } ?? root.appendingPathComponent("signal-runtime/llama-b12892/llama-server")
        guard (try? backend.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              manager.isExecutableFile(atPath: backend.path) else { return [] }
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("Review/signal-models.json")
        let pointer = root.appendingPathComponent("runtime-tools/review-client-path")
        let runtime = (try? String(contentsOf: pointer, encoding: .utf8)).flatMap { path -> URL? in
            guard path.hasSuffix("/Contents/Resources/Review/reviewctl.py") else { return nil }
            return URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("signal-models.json")
        }
        guard let file = [bundled, runtime].compactMap({ $0 }).first(where: { manager.isReadableFile(atPath: $0.path) }),
              let bytes = try? Data(contentsOf: file), let pins = try? JSONDecoder().decode([Pin].self, from: bytes) else { return [] }
        return pins.compactMap { pin in
            let weight = root.appendingPathComponent("signal-models").appendingPathComponent(pin.repo)
                .appendingPathComponent(pin.revision).appendingPathComponent(pin.file)
            guard let descriptor = pin.codex, descriptor.id.hasPrefix(prefix),
                  let values = try? weight.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == pin.bytes else { return nil }
            let connection = Connection(kind: "custom", baseURL: "", model: descriptor.id, transport: "responses")
            var model = apiModelDefinition(connection, exact: nil, template: template)
            model["display_name"] = descriptor.name
            model["description"] = "本机 GGUF 文字对话及 Codex 客户端函数工具。"
            model["context_window"] = descriptor.contextWindow
            model["max_context_window"] = descriptor.contextWindow
            model["auto_compact_token_limit"] = descriptor.contextWindow - descriptor.maxOutput
            model["truncation_policy"] = ["mode": "tokens", "limit": descriptor.maxOutput]
            model["base_instructions"] = "You are a concise coding assistant. Follow the user and workspace instructions. Call an available tool when needed and use its actual result."
            model["model_messages"] = nil
            model["supports_parallel_tool_calls"] = false
            model["supports_reasoning_summaries"] = false
            model["supports_reasoning_summary_parameter"] = false
            model["supports_reasoning_effort_updates"] = false
            model["supports_search_tool"] = false
            model["supports_experimental_context"] = false
            model["supports_image_detail_original"] = false
            model["support_verbosity"] = false
            model["supported_reasoning_levels"] = [["effort": "none", "description": "本机模型直接回答"]]
            model["default_reasoning_level"] = "none"
            model["default_reasoning_summary"] = "none"
            model["input_modalities"] = ["text"]
            model["use_responses_lite"] = false
            model["prefer_websockets"] = false
            model["experimental_supported_tools"] = []
            model["additional_speed_tiers"] = []
            model["service_tiers"] = []
            model["tool_mode"] = NSNull()
            model["supported_in_api"] = true
            return model
        }
    }
}
