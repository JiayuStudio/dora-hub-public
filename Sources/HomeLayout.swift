// Home dashboard row ordering and channel options, stored within this edition's library.
import Foundation
import SwiftUI

struct HomeLayout: Codable, Equatable {
    struct Option: Identifiable {
        let id: String
        let title: String
    }

    static let defaults = ["main", "zcode", "juapi", "deepseek", "step5", "minimax", "secondary"]
    static let maximumRows = 7
    var rows = Self.defaults

    func placing(_ item: String, at target: String?) -> [String]? {
        if let target, target == item || !rows.contains(target) { return nil }
        var updated = rows
        let index = target.flatMap { rows.firstIndex(of: $0) } ?? rows.count
        if let source = updated.firstIndex(of: item) {
            updated.remove(at: source)
        } else if updated.count == Self.maximumRows {
            guard target != nil else { return nil }
            updated.remove(at: index)
        }
        updated.insert(item, at: min(index, updated.count))
        return updated == rows ? nil : updated
    }

    static func options(_ root: URL) -> [Option] {
        let fixed: [(String, String)] = [("main", "Codex 主账号"), ("secondary", "Codex 副账号"),
            ("zcode", "ZCode"), ("juapi", "JuAPI"), ("deepseek", "DeepSeek"), ("step5", "Step Plan"),
            ("minimax", "MiniMax"), ("tokens", "今日 Token"), ("routes", "活动线路")]
        let known = Set(fixed.map(\.0))
        return fixed.map { Option(id: $0.0, title: $0.1) }
            + TeamAPIProvider.providers(root).filter { !known.contains($0.id) }.map {
                Option(id: $0.id, title: $0.displayName(root))
            }
    }
}

@MainActor final class HomeLayoutStore: ObservableObject {
    @Published private(set) var layout = HomeLayout()
    private let root: URL
    private var file: URL { root.appendingPathComponent("home-layout.json") }
    var options: [HomeLayout.Option] { HomeLayout.options(root) }

    init(root: URL = AppPaths().root) {
        self.root = root
        if let data = try? Data(contentsOf: file),
           let stored = try? JSONDecoder().decode(HomeLayout.self, from: data),
           (1...HomeLayout.maximumRows).contains(stored.rows.count),
           Set(stored.rows).count == stored.rows.count {
            layout = stored
        }
    }

    func save(_ rows: [String]) throws {
        let allowed = Set(options.map(\.id))
        guard (1...HomeLayout.maximumRows).contains(rows.count),
              Set(rows).count == rows.count, rows.allSatisfy(allowed.contains) else {
            throw AppFailure(message: "请选择 1 至 \(HomeLayout.maximumRows) 个不同的首页项目。")
        }
        let updated = HomeLayout(rows: rows)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try privateWrite(JSONEncoder().encode(updated), to: file)
        layout = updated
    }
}
