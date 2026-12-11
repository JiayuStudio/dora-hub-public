import AppKit
import SwiftUI

func signalObject(_ text: String) throws -> ReviewJSON {
    guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? ReviewJSON else {
        throw ReviewClientError.failure("需要 JSON 对象")
    }
    return object
}

private func signalEditor(_ value: Binding<String>, _ label: String) -> some View {
    TextEditor(text: value).font(.system(.caption, design: .monospaced)).frame(minHeight: 84)
        .scrollContentBackground(.hidden).padding(6).modifier(SoftFace(inset: true, radius: 10)).accessibilityLabel(label)
}

struct SignalStudio: View {
    @ObservedObject var data: SignalData
    @State private var workflow = false
    @State private var scope = "mode"
    @State private var project = "default"
    @State private var editingMode = "Online"
    @State private var revision = ""
    @State private var draft = "{}"
    @State private var preview = ""
    @State private var status = ""
    @State private var policy = ReviewJSON()
    @State private var role = "L2"
    @State private var roleSettings: ReviewRole?
    @State private var count = 2
    @State private var repairs = 2
    @State private var planning = true
    @State private var arbitration = "conflict"
    @State private var versions: [String] = []
    @State private var old = ""

    private var fields: ReviewJSON { ["scope": scope, "project": project, "mode": editingMode] }
    private var models: [ReviewModelRow] {
        (reviewDecode([ReviewModelRow].self, data.inventory["models"]) ?? []).filter {
            $0.canSelect(for: role, mode: editingMode)
        }
    }

    private func read(_ value: Any) {
        guard let object = value as? ReviewJSON, let resolved = object["policy"] as? ReviewJSON else { return }
        revision = object["layerRevision"] as? String ?? ""
        policy = resolved
        draft = prettyReview(object["layer"] ?? [:])
        showPreview(object)
        let flow = resolved["workflow"] as? ReviewJSON ?? [:]
        count = flow["reviews"] as? Int ?? 2
        repairs = flow["rework"] as? Int ?? 2
        planning = (flow["steps"] as? [String] ?? []).contains("plan")
        arbitration = flow["arbitration"] as? String ?? "conflict"
        readRole()
    }

    private func readRole() {
        roleSettings = reviewDecode(ReviewRole.self, (policy["roles"] as? ReviewJSON)?[role])
    }

    private func showPreview(_ object: ReviewJSON) {
        preview = prettyReview(["policy": object["policy"] ?? [:], "origins": object["origins"] ?? [:]])
    }

    private func reload() {
        guard !data.busy else { return }
        revision = ""
        versions = []
        old = ""
        status = ""
        data.call("signalPreview", fields, read)
    }

    private func change(_ apply: Bool, fromControls: Bool) {
        status = ""
        do {
            var patch = try signalObject(draft)
            if fromControls && workflow {
                var flow = patch["workflow"] as? ReviewJSON ?? [:]
                var steps = ["dispatch"]
                if planning { steps.append("plan") }
                steps += ["execute", "test", "positive"]
                if count == 2 { steps.append("reverse") }
                steps.append("arbitrate")
                flow["steps"] = steps
                flow["reviews"] = count
                flow["rework"] = repairs
                flow["arbitration"] = arbitration
                patch["workflow"] = flow
            } else if fromControls, let roleSettings {
                var slots = patch["roles"] as? [String: ReviewJSON] ?? [:]
                var slot = slots[role] ?? [:]
                slot["provider"] = roleSettings.provider
                slot["family"] = roleSettings.family
                slot["model"] = roleSettings.model
                slot["reasoning"] = roleSettings.reasoning
                slot["ceiling"] = roleSettings.ceiling
                slot["fixed"] = roleSettings.fixed
                slots[role] = slot
                patch["roles"] = slots
            }
            draft = prettyReview(patch)
            let args = fields.merging(["patch": patch, "previous": revision]) { _, value in value }
            data.call(apply ? "signalPolicySave" : "signalPreview", args) { value in
                if apply {
                    read(value)
                    status = "范围策略已保存。"
                } else if let object = value as? ReviewJSON {
                    showPreview(object)
                    status = "策略预览已更新。"
                }
            }
        } catch {
            data.message = error.localizedDescription
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack { scopeFields }.fixedSize()
                VStack(alignment: .leading) { scopeFields }
            }
            if scope == "project" {
                TextField("项目标识", text: $project).onSubmit(reload)
                    .onChange(of: project) { _, _ in revision = ""; versions = []; old = "" }
                Button("读取项目策略", action: reload).disabled(data.busy)
            }
            Picker("编辑内容", selection: $workflow) {
                Text("岗位策略").tag(false)
                Text("工作流").tag(true)
            }.pickerStyle(.segmented)
            if workflow { workflowFields } else { roleFields }
            HStack {
                Button("预览策略") { change(false, fromControls: true) }
                Button("保存范围策略") { change(true, fromControls: true) }
            }.disabled(revision.isEmpty || data.busy)
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            DisclosureGroup("JSON、导入导出与版本") { advancedFields.padding(.top, 6) }
            if !preview.isEmpty {
                DisclosureGroup("生效策略与字段来源") {
                    Text(preview).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .onAppear {
            if signalModes.contains(data.mode), data.mode != editingMode { editingMode = data.mode }
            else { reload() }
        }
        .onChange(of: scope) { _, _ in reload() }
        .onChange(of: role) { _, _ in readRole() }
        .onChange(of: editingMode) { _, _ in reload() }
    }

    @ViewBuilder private var scopeFields: some View {
        Picker("范围", selection: $scope) {
            Text("全局").tag("global")
            Text("模式").tag("mode")
            Text("项目").tag("project")
        }.disabled(data.busy)
        Picker("模式", selection: $editingMode) {
            ForEach(signalModes, id: \.self) { Text($0).tag($0) }
        }.disabled(data.busy)
    }

    private var workflowFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("规划步骤", isOn: $planning)
            Stepper("独立审核 \(count) 次", value: $count, in: 1...2)
            Stepper("自动返工上限 \(repairs) 次", value: $repairs, in: 0...8)
            Picker("仲裁", selection: $arbitration) {
                Text("有分歧时").tag("conflict")
                Text("每次").tag("always")
                Text("人工").tag("human")
            }.fixedSize()
            Text("调度 → " + (planning ? "规划 → " : "") + "执行 → 客观测试 → 正审"
                 + (count == 2 ? " → 反审" : "") + " → 仲裁")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var roleFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("岗位", selection: $role) {
                ForEach(reviewRoles, id: \.self) { Text($0 + "  " + (reviewNames[$0] ?? "")).tag($0) }
            }.fixedSize()
            if let slot = Binding($roleSettings) {
                ReviewModelPicker(role: role, slot: slot, models: models)
                ReviewReasoningEditor(role: role, slot: slot, models: models)
            }
        }
    }

    private var advancedFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            signalEditor($draft, "当前范围的策略增量")
            ViewThatFits(in: .horizontal) {
                HStack { advancedActions }.fixedSize()
                VStack(alignment: .leading) { advancedActions }
            }
            Button("读取版本") {
                data.call("signalPolicyVersions", fields) { value in
                    versions = (value as? [ReviewJSON] ?? []).compactMap { $0["revision"] as? String }
                    old = versions.first ?? ""
                }
            }.disabled(revision.isEmpty || data.busy)
            if !versions.isEmpty {
                HStack {
                    Picker("历史版本", selection: $old) {
                        ForEach(versions, id: \.self) { Text(String($0.prefix(14))).tag($0) }
                    }
                    Button("恢复此版本") {
                        data.call("signalPolicyRollback", fields.merging(["revision": old, "previous": revision]) { _, value in value }, read)
                    }
                }.disabled(revision.isEmpty || data.busy)
            }
        }
    }

    @ViewBuilder private var advancedActions: some View {
        Button("校验 JSON") { change(false, fromControls: false) }.disabled(revision.isEmpty || data.busy)
        Button("保存 JSON") { change(true, fromControls: false) }.disabled(revision.isEmpty || data.busy)
        Button("导出") {
            data.call("signalPolicyExport", fields) { value in
                let picker = NSSavePanel()
                picker.nameFieldStringValue = "Token-Bridge-policy.json"
                guard picker.runModal() == .OK, let url = picker.url else { return }
                do { try Data(prettyReview(value).utf8).write(to: url, options: .atomic) }
                catch { data.message = error.localizedDescription }
            }
        }.disabled(revision.isEmpty || data.busy)
        Button("导入") {
            let picker = NSOpenPanel()
            guard picker.runModal() == .OK, let url = picker.url else { return }
            do {
                let object = try signalObject(String(contentsOf: url))
                let args = fields.merging(["previous": revision, "document": object]) { _, value in value }
                data.call("signalPolicyImport", args, read)
            } catch { data.message = error.localizedDescription }
        }.disabled(revision.isEmpty || data.busy)
    }
}
