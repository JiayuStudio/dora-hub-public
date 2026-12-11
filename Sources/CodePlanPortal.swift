import Foundation

struct CodePlanPortal: Identifiable, Equatable {
    let name: String
    let destination: URL
    let action: String
    let endpoints: [String]
    var id: String { destination.absoluteString }

    private init(_ name: String, _ page: String, _ endpoints: [String], action: String = "官网登录") {
        self.name = name
        self.destination = URL(string: page)!
        self.action = action
        self.endpoints = endpoints
    }

    static let plans: [Self] = [
        Self("阶跃星辰 Step Plan", "https://platform.stepfun.com/step-plan",
             ["https://api.stepfun.com/step_plan/v1", "https://api.stepfun.com/step_plan"]),
        Self("智谱 GLM Coding Plan（ZCode）", "https://bigmodel.cn/coding-plan/personal/usage",
             ["https://open.bigmodel.cn/api/v1", "https://open.bigmodel.cn/api/coding/paas/v4",
              "https://open.bigmodel.cn/api/anthropic"]),
        Self("MiniMax M Plan", "https://platform.minimax.cn/console/plan",
             ["https://api.minimax.cn", "https://api.minimax.cn/v1",
              "https://api.minimaxi.com", "https://api.minimaxi.com/v1"]),
        Self("NowCoding（快兔算力）", "https://ktcoding.cn/quota.html",
             ["https://api.nowcoding.cn/v1"], action: "查询套餐额度"),
        Self("Step Plan 国际站", "https://platform.stepfun.ai/step-plan",
             ["https://api.stepfun.ai/step_plan/v1", "https://api.stepfun.ai/step_plan"]),
        Self("MiniMax M Plan 国际站", "https://platform.minimax.io/console/plan",
             ["https://api.minimax.io", "https://api.minimax.io/v1"])
    ]

    static let platforms: [Self] = [
        Self("ChatGPT / Codex", "https://chatgpt.com/auth/login", []),
        Self("JuAPI", "https://www.juapi.net/login", ["https://www.juapi.net/v1"]),
        Self("DeepSeek 开放平台", "https://platform.deepseek.com/sign_in",
             ["https://api.deepseek.com", "https://api.deepseek.com/v1"]),
        Self("词花", "https://router.cehwa.com/login", ["https://router.cehwa.com/v1"]),
        Self("智谱标准 API", "https://bigmodel.cn/usercenter", ["https://open.bigmodel.cn/api/paas/v4"]),
        Self("火山方舟", "https://console.volcengine.com/ark", ["https://ark.cn-beijing.volces.com/api/v3"])
    ]

    static let all = plans + platforms

    static func forEndpoint(_ address: String?) -> Self? {
        guard let address else { return nil }
        let normalized = address.hasSuffix("/") ? String(address.dropLast()) : address
        return all.first { $0.endpoints.contains(normalized) }
    }
}
