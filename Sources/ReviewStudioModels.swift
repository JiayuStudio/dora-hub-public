import SwiftUI

struct ReviewModelGroup: Identifiable {
    let id: String
    let label: String
    let models: [ReviewModelRow]

    static func groups(_ models: [ReviewModelRow]) -> [Self] {
        let selectable = models.filter { $0.provider != "codex" }
        let accounts = Dictionary(grouping: selectable.compactMap { row in
            row.subscription.map { (label: row.providerLabel, account: $0.account) }
        }, by: \.label).mapValues { Set($0.map(\.account)) }
        return Dictionary(grouping: selectable) { $0.subscription.map { "codex-subscription/" + $0.account } ?? $0.provider }.compactMap { group, entries in
            guard let first = entries.first else { return nil }
            let label: String
            if let account = first.subscription {
                let suffix = (accounts[first.providerLabel]?.count ?? 0) > 1 ? " (" + account.account.prefix(8) + ")" : ""
                label = "Codex 订阅 / " + first.providerLabel + suffix
            } else {
                label = first.providerLabel
            }
            let ordered = entries.sorted { $0.modelLabel.localizedStandardCompare($1.modelLabel) == .orderedAscending }
            return Self(id: group, label: label, models: ordered)
        }.sorted { lhs, rhs in
            if lhs.label == rhs.label { return lhs.id < rhs.id }
            return lhs.label.localizedStandardCompare(rhs.label) == .orderedAscending
        }
    }
}

struct ReviewModelOptions: View {
    let models: [ReviewModelRow]
    var disabled: (ReviewModelRow) -> Bool = { _ in false }
    let select: (ReviewModelRow) -> Void

    var body: some View {
        let groups = ReviewModelGroup.groups(models)
        if groups.isEmpty { Text("尚无已验证模型").disabled(true) }
        ForEach(groups) { group in
            Menu(group.label) {
                ForEach(group.models, id: \.reference) { model in
                    Button(model.modelLabel) { select(model) }
                        .disabled(disabled(model))
                }
            }
        }
    }
}

struct ReviewModelPicker: View {
    let role: String
    @Binding var slot: ReviewRole
    let models: [ReviewModelRow]

    private var label: String {
        if let model = models.first(where: { $0.provider == slot.provider && $0.id == slot.model }) { return model.selectionLabel }
        if !slot.model.isEmpty {
            let account = slot.provider == "codex-subscription" ? ReviewSubscriptionModel(slot.model) : nil
            let id = account.map { $0.shortAccount + " / " + $0.slug } ?? slot.model
            return id + "（目录不可用）"
        }
        let families = ["sol":"Sol", "astra":"Astra", "step5":"Step 5", "deepseek":"DeepSeek", "gemma":"Gemma",
                        "granite":"Granite", "human":"人工仲裁", "policy":"本地规则", "bonsai":"Bonsai"]
        return slot.family.isEmpty ? "选择模型" : (families[slot.family] ?? slot.family) + " · 自动选版"
    }

    var body: some View {
        Menu {
            ReviewModelOptions(models: models) { model in
                ReviewReasoningChoices(model.efforts).applyModel(model.selector, to: &slot)
            }
            if !reviewUsesExactModel(slot.provider), !slot.family.isEmpty, !slot.model.isEmpty {
                Button("自动选此系列的稳定版") { slot.model = "" }
            }
        } label: {
            HStack(spacing: 6) {
                Text(label).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .help(label)
        .accessibilityLabel((reviewNames[role] ?? role) + "模型")
        .accessibilityValue(label)
        .accessibilityIdentifier("review-model-" + role)
    }
}

struct ReviewReasoningEditor: View {
    let role: String
    @Binding var slot: ReviewRole
    let models: [ReviewModelRow]

    private var candidates: [ReviewModelRow] {
        models.filter { model in
            model.provider == slot.provider && (slot.model.isEmpty ? model.family == slot.family : model.id == slot.model)
        }
    }

    var body: some View {
        let matching = candidates
        if let primary = matching.first {
            let common = matching.dropFirst().reduce(Set(primary.efforts)) { $0.intersection($1.efforts) }
            let choices = ReviewReasoningChoices(Array(common))
            if choices.levels.isEmpty {
                note(matching.count == 1 ? "推理强度由模型决定" : "选择具体模型以调整推理强度")
            } else {
                let saved = choices.capped(at: slot.ceiling)
                let fixedUnavailable = slot.reasoning == "fixed" && !saved.contains(slot.fixed)
                VStack(alignment: .leading, spacing: 4) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { controls(choices, effectiveCeiling: saved.last) }.fixedSize()
                        VStack(alignment: .leading, spacing: 6) { controls(choices, effectiveCeiling: saved.last) }
                    }
                    if fixedUnavailable { note("已保存的 \(slot.fixed) 档位不可用。请选择档位或切换为自适应。") }
                    else if saved.isEmpty { note("已保存的上限低于模型支持的档位。请选择推理上限。") }
                }
            }
        } else {
            note("选择目录中的模型后可调整推理强度")
        }
    }

    private func note(_ title: String) -> some View {
        Text(title).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("review-effort-status-" + role)
    }

    @ViewBuilder private func controls(_ choices: ReviewReasoningChoices, effectiveCeiling: String?) -> some View {
        Picker("推理强度", selection: Binding(get: { slot.reasoning }, set: { choices.applyMode($0, to: &slot) })) {
            Text("自适应").tag("adaptive")
            Text("固定").tag("fixed")
        }
        .accessibilityLabel((reviewNames[role] ?? role) + "推理强度")
        .accessibilityIdentifier("review-effort-mode-" + role)
        if slot.reasoning == "fixed" {
            Picker("档位", selection: Binding(get: { choices.levels.contains(slot.fixed) ? slot.fixed : "" },
                                               set: { choices.applyFixed($0, to: &slot) })) {
                if !choices.levels.contains(slot.fixed) { Text("请选择").tag("").disabled(true) }
                ForEach(choices.levels, id: \.self) { Text($0).tag($0) }
            }
            .accessibilityLabel((reviewNames[role] ?? role) + "固定推理档位")
            .accessibilityIdentifier("review-effort-fixed-" + role)
        }
        let ceilings = choices.levels.filter { level in
            slot.reasoning != "fixed" || !choices.levels.contains(slot.fixed) || choices.capped(at: level).contains(slot.fixed)
        }
        let selectedCeiling = effectiveCeiling.flatMap { ceilings.contains($0) ? $0 : nil } ?? ""
        Picker("上限", selection: Binding(get: { selectedCeiling }, set: { choices.applyCeiling($0, to: &slot) })) {
            if selectedCeiling.isEmpty { Text("请选择").tag("").disabled(true) }
            ForEach(ceilings, id: \.self) { Text($0).tag($0) }
        }
        .accessibilityLabel((reviewNames[role] ?? role) + "推理上限")
        .accessibilityIdentifier("review-effort-ceiling-" + role)
    }
}

