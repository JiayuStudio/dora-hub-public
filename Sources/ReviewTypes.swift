import Foundation

typealias ReviewJSON = [String: Any]

struct ReviewRole: Codable, Equatable {
    var provider: String, family: String, model: String, fallbacks: [ReviewSelector]
    var reasoning: String, fixed: String, ceiling: String, budgetMode: String?, budget: Int, maxOutput: Int, concurrency: Int, timeout: Int, permissions: [String]
}
struct ReviewConfiguration: Codable, Equatable {
    var mode: String, floors: [String:Int], maxRework: Int, roles: [String:ReviewRole]
}

struct ReviewResolvedRole: Codable {
    let provider: String, id: String, version: String?, family: String, billing: String, vendor: String
    let efforts: [String], tools: String
    let name: String?, channelName: String?
    let images: Bool?

    func routeLabel(primaryAccount: String?) -> String {
        guard provider == "codex-subscription", let account = ReviewSubscriptionModel(id) else { return id }
        let label = account.account == primaryAccount ? "主账号" : (channelName ?? account.shortAccount)
        return label + " / " + account.slug
    }
}
struct ReviewSelector: Codable, Hashable {
    var provider: String, family: String, model: String
}
let reviewRoles = ["L0","L1","L2","L2B","L3","L4","L5"]
let reviewWorkRoles = ["L2", "L2B"]
let reviewReviewerRoles = ["L3", "L4", "L5"]
let reviewNames = ["L0":"调度","L1":"规划","L2":"主执行","L2B":"替补执行","L3":"正向审核","L4":"反向审核","L5":"仲裁"]
let reviewLevels = ["none","minimal","low","medium","high","xhigh","max","ultra"]

struct ReviewSubscriptionModel {
    let account: String
    let slug: String
    var shortAccount: String { "账号 " + account.prefix(8) }

    init?(_ id: String) {
        let parts = id.split(separator: "/", maxSplits: 2)
        guard parts.count == 3, parts[0] == "official" else { return nil }
        account = String(parts[1])
        slug = String(parts[2])
    }
}

struct ReviewReasoningChoices {
    let levels: [String]

    init(_ capabilities: [String]) {
        levels = reviewLevels.filter(capabilities.contains)
    }

    func capped(at ceiling: String) -> [String] {
        guard let top = reviewLevels.firstIndex(of: ceiling) else { return [] }
        return levels.filter { reviewLevels[...top].contains($0) }
    }

    func applyModel(_ model: ReviewSelector, to slot: inout ReviewRole) {
        slot.provider = model.provider
        slot.family = model.family
        slot.model = model.model
        guard let ceiling = capped(at: slot.ceiling).last ?? levels.first else {
            slot.reasoning = "adaptive"
            slot.fixed = "none"
            slot.ceiling = "none"
            return
        }
        slot.ceiling = ceiling
        if !capped(at: ceiling).contains(slot.fixed) { slot.fixed = ceiling }
    }

    func applyMode(_ mode: String, to slot: inout ReviewRole) {
        let current = capped(at: slot.ceiling)
        guard let fallback = current.last ?? levels.first else { return }
        slot.reasoning = mode
        if current.isEmpty { slot.ceiling = fallback }
        if mode == "fixed" && !current.contains(slot.fixed) { slot.fixed = fallback }
    }

    func applyFixed(_ level: String, to slot: inout ReviewRole) {
        guard levels.contains(level) else { return }
        if !capped(at: slot.ceiling).contains(level) { slot.ceiling = level }
        slot.fixed = level
    }

    func applyCeiling(_ level: String, to slot: inout ReviewRole) {
        guard levels.contains(level) else { return }
        if slot.reasoning == "fixed" {
            if !levels.contains(slot.fixed) { slot.fixed = level }
            if !capped(at: level).contains(slot.fixed) { return }
        }
        slot.ceiling = level
    }
}

enum ReviewClientError: LocalizedError {
    case failure(String)
    var errorDescription: String? { if case .failure(let message) = self { return message }; return nil }
}
