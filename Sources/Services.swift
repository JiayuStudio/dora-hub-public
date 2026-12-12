import Foundation

enum ServiceCatalog {
    static func parse(provider: Provider, models: [String: Any], pricing: [String: Any]) throws -> Provider {
        guard let rows = models["data"] as? [[String: Any]], !rows.isEmpty else { throw AppFailure(message: "服务没有返回可用模型目录。") }
        let definitions = pricing["supported_endpoint"] as? [String: [String: Any]] ?? [:]
        var endpoints: [String: ServiceEndpoint] = [:], aliases: [String: String] = [:]
        for (kind, definition) in definitions {
            guard let raw = definition["path"] as? String else { continue }
            let source = raw.hasPrefix("/") ? definition : definitions[raw]
            guard let source, let path = source["path"] as? String, path.hasPrefix("/"), !path.hasPrefix("//"), !path.contains(".."),
                  let method = source["method"] as? String, ["GET", "POST"].contains(method) else { continue }
            let name = raw.hasPrefix("/") ? kind : raw
            aliases[kind] = name; endpoints[name] = ServiceEndpoint(path: path, method: method)
        }
        let defaults = ["openai": "/v1/chat/completions", "openai-response": "/v1/responses", "anthropic": "/v1/messages", "image-generation": "/v1/images/generations", "image-edit": "/v1/images/edits", "openai-video": "/v1/video/generations", "gemini": "/v1beta/models/{model}:generateContent"]
        if provider.isJuAPI { aliases["0"] = "anthropic" }
        var kinds: [String: [String]] = [:]
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty else { continue }
            kinds[id] = Array(Set((row["supported_endpoint_types"] as? [String] ?? []).map { aliases[$0] ?? $0 })).sorted()
            for kind in kinds[id]! where endpoints[kind] == nil {
                if let path = defaults[kind] { endpoints[kind] = ServiceEndpoint(path: path, method: "POST") }
            }
        }
        for (id, kind) in provider.customModels ?? [:] {
            kinds[id] = [kind]
            let path = URL(string: provider.connection.baseURL)?.path ?? ""
            if endpoints[kind] == nil { endpoints[kind] = ServiceEndpoint(path: path + (kind == "openai-response" ? "/responses" : kind == "anthropic" ? "/messages" : "/chat/completions"), method: "POST") }
        }
        guard !kinds.isEmpty else { throw AppFailure(message: "模型目录没有有效 ID。") }
        var limits = provider.modelLimits ?? [:]
        for row in (pricing["data"] as? [[String: Any]] ?? []) + rows {
            guard let id = row["id"] as? String ?? row["model_name"] as? String else { continue }
            func positive(_ names: [String]) -> Int? {
                for name in names { if let value = row[name] as? Int, value > 0 { return value } }
                return nil
            }
            let context = positive(["context_window", "max_context_window", "context_length", "max_model_len"])
            let output = positive(["max_output_tokens", "max_completion_tokens", "max_tokens"])
            if context != nil || output != nil { limits[id] = ModelLimits(context: context, output: output, source: "渠道模型目录") }
        }
        var result = provider; result.modelLimits = limits.isEmpty ? nil : limits
        result.models = kinds.keys.sorted(); result.endpointTypes = kinds; result.serviceEndpoints = endpoints; result.catalogAt = Date()
        result.connection.transport = "auto"
        if !result.models.contains(result.connection.model), let first = result.models.first(where: result.chatModel) { result.connection.model = first }
        result.note = "目录 \(result.models.count) · 对话 \(result.models.filter(result.chatModel).count) · 接口自适应；调用权限按实际响应判断。"
        return result
    }
    static func refresh(_ provider: Provider, key: String) async throws -> Provider {
        guard provider.isJuAPI, let base = URLComponents(string: provider.connection.baseURL), base.scheme == "https", let host = base.host else { throw AppFailure(message: "当前自动目录适配用于 JuAPI。") }
        async let models = ServiceHTTP.request(URL(string: provider.connection.baseURL + "/models")!, token: key)
        async let pricing = ServiceHTTP.request(URL(string: "https://" + host + "/api/pricing")!, token: "")
        return try await parse(provider: provider, models: ServiceHTTP.checked(models), pricing: ServiceHTTP.checked(pricing))
    }
}

struct ServiceQuota: Codable {
    var at = Date()
    var plan: String
    var allowed: Bool?
    var amount: Double?
    var currency: String?
    var detail: String = ""
    var limitsNote: String = ""
    var primary: QuotaWindow? = nil
    var secondary: QuotaWindow? = nil
    var compactValue: String {
        if let primary, let secondary { return String(format: "5h %.0f%% · 周 %.0f%%", primary.remaining, secondary.remaining) }
        if let primary { return String(format: "5h %.0f%%", primary.remaining) }
        if let secondary { return String(format: "周 %.0f%%", secondary.remaining) }
        if let amount { return (currency == "USD" ? "$" : "¥") + String(format: "%.2f", amount) }
        return "—"
    }
}

struct ServiceResponse {
    var code: Int
    var object: [String: Any]
}
final class ServiceRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}

func externalAPISessionConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    // An explicit empty dictionary disables inherited HTTP proxies for this session.
    // DNS and packet routing still come from macOS.
    configuration.connectionProxyDictionary = [:]
    return configuration
}

enum ServiceHTTP {
    static func request(_ url: URL, token: String, body: [String: Any]? = nil, bareAuthorization: Bool = false,
                        headers: [String: String] = [:], maximumBytes: Int = 256 * 1024,
                        useSystemProxy: Bool = false) async throws -> ServiceResponse {
        var request = URLRequest(url: url)
        request.httpMethod = body == nil ? "GET" : "POST"
        if !token.isEmpty { request.setValue((bareAuthorization ? "" : "Bearer ") + token, forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body); request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.timeoutInterval = 15; request.cachePolicy = .reloadIgnoringLocalCacheData
        let configuration = useSystemProxy ? URLSessionConfiguration.ephemeral : externalAPISessionConfiguration()
        let session = URLSession(configuration: configuration, delegate: ServiceRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard data.count < maximumBytes, let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw AppFailure(message: "服务返回格式无法识别。") }
        return ServiceResponse(code: (response as? HTTPURLResponse)?.statusCode ?? 0, object: object)
    }
    static func checked(_ response: ServiceResponse) throws -> [String: Any] {
        guard (200..<300).contains(response.code), response.object["status"] == nil || response.object["status"] as? Int == 0 else {
            throw AppFailure(message: "服务请求未成功（HTTP \(response.code)）。请检查登录或稍后刷新。")
        }
        return response.object
    }
}

enum DirectServiceQuota {
    static func endpoint(_ provider: Provider) throws -> URL {
        if provider.isZhipu && provider.subscription == true { return URL(string: "https://open.bigmodel.cn/api/monitor/usage/quota/limit")! }
        if provider.isMiniMax && provider.subscription == true {
            let host = URL(string: provider.connection.baseURL)?.host == "api.minimax.io" ? "www.minimax.io" : "www.minimax.cn"
            return URL(string: "https://" + host + "/v1/token_plan/remains")!
        }
        guard let base = URL(string: provider.connection.baseURL), base.scheme == "https", base.host == "api.deepseek.com",
              base.port == nil, base.user == nil, base.password == nil else { throw AppFailure(message: "仅查询 DeepSeek 官方服务地址的额度。") }
        return URL(string: "https://api.deepseek.com/user/balance")!
    }
    static func fetch(_ provider: Provider, paths: AppPaths) async throws -> ServiceQuota {
        var url = try endpoint(provider)
        // Isolated UI fixtures use the same parser without contacting production services.
        if let testHome = ProcessInfo.processInfo.environment["CODEX_API_TEST_HOME"],
           paths.root.path.hasPrefix(testHome + "/"),
           let test = ProcessInfo.processInfo.environment["CODEX_API_TEST_SERVICES_BASE"].flatMap(URL.init(string:)),
           test.scheme == "http", test.host == "127.0.0.1", test.user == nil, test.password == nil {
            url = test.appendingPathComponent(provider.id + url.path)
        }
        let key = try String(contentsOf: paths.secret, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let response = try await ServiceHTTP.request(url, token: key, bareAuthorization: provider.isZhipu)
        let obj = try ServiceHTTP.checked(response)
        if provider.isZhipu { return try zhipu(obj) }
        if provider.isMiniMax { return try miniMax(obj, model: provider.connection.model) }
        return try money(provider, object: obj)
    }
    static func zhipu(_ object: [String: Any]) throws -> ServiceQuota {
        guard object["success"] as? Bool != false else { throw AppFailure(message: "智谱套餐额度查询未成功，请核对套餐 Key。") }
        let data = object["data"] as? [String: Any] ?? object
        let rows = data["limits"] as? [[String: Any]] ?? []
        var primary: QuotaWindow?, secondary: QuotaWindow?
        var primaryCredits: String?, secondaryCredits: String?
        for row in rows where ["TOKENS_LIMIT", "CREDIT_LIMIT", "CREDITS_LIMIT"].contains(row["type"] as? String ?? "") {
            let unit = row["unit"] as? Int, number = row["number"] as? Int
            let minutes: Int
            if unit == 6 && number == 1 { minutes = 10080 }
            else if unit == 3 && number == 5 { minutes = 300 }
            else if unit == nil && row["type"] as? String == "TOKENS_LIMIT" { minutes = 300 }
            else { continue }
            var percent = row["percentage"] as? Double
            if let total = row["usage"] as? Double, total > 0, let used = row["currentValue"] as? Double {
                let remaining = (row["remaining"] as? Double) ?? max(0, total - used)
                percent = 100 * (1 - remaining / total)
                if (row["type"] as? String ?? "").contains("CREDIT") {
                    let label = String(format: "%.0f/%.0f", remaining, total)
                    if minutes == 300 { primaryCredits = label } else { secondaryCredits = label }
                }
            }
            guard let percent, percent.isFinite, (0...100).contains(percent) else { continue }
            let reset = (row["nextResetTime"] as? Double).map { $0 > 10_000_000_000 ? $0 / 1000 : $0 }
            let window = QuotaWindow(usedPercent: percent, windowDurationMins: minutes, resetsAt: reset)
            if minutes == 300 { primary = window } else { secondary = window }
        }
        guard primary != nil || secondary != nil else { throw AppFailure(message: "智谱未返回可识别的套餐额度；请在套餐页查看。") }
        return ServiceQuota(plan: "GLM Coding Plan", allowed: [primary, secondary].compactMap { $0 }.allSatisfy { $0.remaining > 0 }, amount: nil, currency: nil,
            detail: [primaryCredits.map { "5h " + $0 }, secondaryCredits.map { "周 " + $0 }].compactMap { $0 }.joined(separator: " · ") + (primaryCredits != nil || secondaryCredits != nil ? " 积分" : "Coding Plan 订阅额度"), limitsNote: "5 小时额度滚动恢复；以官方返回的恢复时间为准。", primary: primary, secondary: secondary)
    }
    static func miniMax(_ object: [String: Any], model: String) throws -> ServiceQuota {
        let status = (object["base_resp"] as? [String: Any])?["status_code"] as? Int
        guard status == nil || status == 0 else { throw AppFailure(message: "MiniMax 订阅额度查询失败（状态 \(status!)），请检查订阅 Key。") }
        let rows = object["model_remains"] as? [[String: Any]] ?? []
        guard let row = rows.first(where: { $0["model_name"] as? String == model }) ?? rows.first(where: { ($0["model_name"] as? String ?? "").lowercased().contains("text") }) ?? rows.first else {
            throw AppFailure(message: "订阅未返回额度窗口；请在 MiniMax 套餐页核对。")
        }
        func window(_ percent: String, _ reset: String, minutes: Int) -> QuotaWindow? {
            guard let remaining = row[percent] as? Double, (0...100).contains(remaining) else { return nil }
            return QuotaWindow(usedPercent: 100 - remaining, windowDurationMins: minutes,
                resetsAt: (row[reset] as? Double).map { $0 > 10_000_000_000 ? $0 / 1000 : $0 })
        }
        let primary = window("current_interval_remaining_percent", "end_time", minutes: 300)
        let secondary = window("current_weekly_remaining_percent", "weekly_end_time", minutes: 10080)
        guard primary != nil || secondary != nil else { throw AppFailure(message: "订阅未返回百分比；请到官方套餐页查看，未知额度不会显示成零。") }
        return ServiceQuota(plan: "MiniMax M Plan", allowed: nil, amount: nil, currency: nil,
            detail: "官方订阅剩余额度", limitsNote: "按量余额与订阅独立；百分比不代表每个模型均有访问权限。", primary: primary, secondary: secondary)
    }
    static func money(_ provider: Provider, object: [String: Any]) throws -> ServiceQuota {
        _ = try endpoint(provider)
            let items = object["balance_infos"] as? [[String: Any]] ?? []
            guard let item = items.first(where: { $0["currency"] as? String == "CNY" }) ?? items.first,
                  let amount = (item["total_balance"] as? String).flatMap(Double.init), amount.isFinite,
                  let currency = item["currency"] as? String, ["CNY", "USD"].contains(currency) else { throw AppFailure(message: "DeepSeek 未返回可识别的余额。") }
            let cash = (item["topped_up_balance"] as? String).flatMap(Double.init)
            let gift = (item["granted_balance"] as? String).flatMap(Double.init)
            let symbol = currency == "CNY" ? "¥" : "$"
            var detail = ""
            if let cash, let gift { detail = String(format: "充值余额 %@%.2f · 赠金 %@%.2f", symbol, cash, symbol, gift) }
            return ServiceQuota(plan: "DeepSeek 官方 · 按量", allowed: object["is_available"] as? Bool, amount: amount, currency: currency, detail: detail,
                limitsNote: "按量计费，无已公开的 5 小时/周订阅额度接口；并发限额见官方控制台。")
    }
}
