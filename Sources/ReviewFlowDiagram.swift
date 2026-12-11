import SwiftUI

struct ReviewFlowDiagram: View {
    @Binding var level: Int
    let arbitration: String
    @Binding var selectedRole: String

    private let levels = ["单审", "双审", "双审与仲裁", "人工授权"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("选一条路径设定审核等级。点击节点设置该层的模型。")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(1...4, id: \.self) { row in
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 12) {
                        levelButton(row).frame(width: 108, alignment: .leading)
                        path(row).fixedSize()
                    }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) {
                        levelButton(row)
                        ScrollView(.horizontal) { path(row).padding(2) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .modifier(SoftFace(inset: level == row, radius: 9))
            }
            if level == 4 {
                Text("R4 请在 Codex 发起明确审核，并在审核浮窗授权。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if level > 1 {
                Text("后台审核缺少独立候选时，按路由策略尝试 R1。实际等级显示在「任务」。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.padding(12).modifier(SoftFace(radius: 12))
    }

    private func levelButton(_ row: Int) -> some View {
        Button {
            level = row
            if (row == 1 && selectedRole == "L4") ||
                (selectedRole == "L5" && !hasArbitration(row)) {
                selectedRole = "L3"
            }
        } label: {
            HStack(spacing: 5) {
                Text("R\(row)").monospaced()
                Text(levels[row - 1])
            }.font(.caption.weight(.semibold))
        }
        .buttonStyle(SoftButton(selected: level == row))
        .accessibilityAddTraits(level == row ? .isSelected : [])
        .accessibilityIdentifier("review-level-\(row)")
    }

    private func hasArbitration(_ row: Int) -> Bool {
        row >= 2 || arbitration == "always"
    }

    private func path(_ row: Int) -> some View {
        HStack(spacing: 7) {
            step("客观测试"); link
            if row == 4 { step("授权"); link }
            node("正审", role: "L3", row: row)
            if row >= 2 { link; node("反审", role: "L4", row: row) }
            if hasArbitration(row) {
                Image(systemName: row == 2 && arbitration != "always" ? "arrow.triangle.branch" : "arrow.right")
                    .font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                let condition = row == 2 && arbitration != "always" ? "有分歧" : "每次"
                if arbitration == "human" {
                    step(row == 4 ? "人工仲裁与最终授权" : condition + " · 人工")
                } else {
                    node("仲裁", role: "L5", row: row, condition: condition)
                }
            }
            if row == 4 && arbitration != "human" { link; step("最终授权") }
        }
    }

    private func node(_ title: String, role: String, row: Int, condition: String? = nil) -> some View {
        Button {
            selectedRole = role
        } label: {
            HStack(spacing: 4) {
                if let condition { Text(condition).foregroundStyle(.secondary) }
                Text(role).monospaced().foregroundStyle(.secondary)
                Text(title).fontWeight(.semibold)
            }.font(.caption)
        }
        .buttonStyle(SoftButton(selected: level == row && selectedRole == role))
        .accessibilityLabel("R\(row) \(condition.map { $0 + " " } ?? "")\(role) \(title)")
        .accessibilityIdentifier("review-node-\(row)-\(role)")
    }

    private func step(_ title: String) -> some View {
        Text(title).font(.caption).foregroundStyle(.secondary)
    }

    private var link: some View {
        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
    }
}
