import SwiftUI

struct TeamModelOrderView: View {
    @ObservedObject var monitor: RouteMonitor
    @Environment(\.dismiss) private var dismiss
    @Environment(\.teamSkin) private var skin
    @State private var models: [TeamCatalogModel] = []
    @State private var pins: [String] = []
    @State private var saved: [String] = []
    @State private var search = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("模型顺序").font(.system(.title2, design: skin.headingDesign).bold())
            Text("默认官方模型在首位，其后按置顶顺序显示。Auto 账号顺序在主窗口另设。")
                .font(.callout).foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 7) {
                Text("置顶顺序").font(.headline).accessibilityAddTraits(.isHeader)
                if pins.isEmpty {
                    Text("还没有置顶模型").font(.callout).foregroundStyle(.secondary).padding(.vertical, 12)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(pins.enumerated()), id: \.element) { index, id in
                                pinnedRow(id, index: index)
                                if index < pins.count - 1 { Divider() }
                            }
                        }.padding(.horizontal, 8)
                    }.frame(height: min(156, CGFloat(pins.count) * 44))
                }
            }.padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .modifier(TeamCard(color: skin.blue))

            HStack {
                Text("可选模型").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                TextField("搜索模型、账号或渠道", text: $search)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 240)
            }
            ScrollView {
                LazyVStack(spacing: 0) {
                    if available.isEmpty {
                        Text(models.isEmpty ? "目录尚无可选模型，刷新后再查看。"
                             : query.isEmpty ? "所有可选模型均已置顶。" : "没有符合搜索条件的模型。")
                            .font(.callout).foregroundStyle(.secondary).padding(.vertical, 18)
                    }
                    ForEach(available) { model in
                        let pinned = pins.contains(model.id)
                        let action = pinned ? "取消置顶" : "置顶"
                        HStack {
                            modelLabel(model.pinName, source: model.source)
                            Spacer()
                            Button {
                                if pinned { pins.removeAll { $0 == model.id } }
                                else { pins.append(model.id) }
                            } label: {
                                Label(action, systemImage: pinned ? "pin.slash" : "pin")
                            }
                            .accessibilityLabel("\(action) \(model.pinName) \(model.source)")
                        }.padding(.horizontal, 3).padding(.vertical, 6)
                        Divider()
                    }
                }
            }.frame(height: 196)
            if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button("恢复默认顺序") { pins = [] }.disabled(pins.isEmpty)
                Spacer()
                Button("关闭", role: .cancel) { dismiss() }.buttonStyle(TeamButton())
                Button("保存顺序", action: save).buttonStyle(TeamButton(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(pins == saved)
            }
        }.padding(22).frame(width: 550).background(TeamPaper())
            .onAppear {
                do {
                    saved = try TeamModelOrder.read(monitor.root).pinned
                    pins = saved
                    reloadModels()
                } catch { self.error = "无法读取已保存的模型顺序。" }
            }
            .onChange(of: monitor.modelCatalogState.changedAt) { _, _ in reloadModels() }
    }

    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var available: [TeamCatalogModel] {
        let pinned = Set(pins)
        return models.dropFirst().filter { model in
            query.isEmpty ? !pinned.contains(model.id) : model.matchesPinSearch(query)
        }
    }

    private func pinnedRow(_ id: String, index: Int) -> some View {
        let model = models.first { $0.id == id }
        let name = model?.pinName ?? id
        let source = id == models.first?.id ? "当前为默认官方模型" : model?.source ?? "当前未显示"
        return HStack(spacing: 9) {
            Text("\(index + 1)").font(.callout.monospacedDigit().bold())
                .foregroundStyle(.secondary).frame(width: 24, alignment: .trailing)
            modelLabel(name, source: source)
            Spacer()
            Button { pins.swapAt(index, index - 1) } label: { Image(systemName: "arrow.up") }
                .disabled(index == 0).accessibilityLabel("上移 \(name) \(source)").help("上移")
            Button { pins.swapAt(index, index + 1) } label: { Image(systemName: "arrow.down") }
                .disabled(index == pins.count - 1).accessibilityLabel("下移 \(name) \(source)").help("下移")
            Button { pins.removeAll { $0 == id } } label: { Image(systemName: "pin.slash") }
                .accessibilityLabel("取消置顶 \(name) \(source)").help("取消置顶")
        }.frame(height: 43)
    }

    private func modelLabel(_ name: String, source: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.callout).lineLimit(1).truncationMode(.middle).help(name)
            Text(source).font(.caption).foregroundStyle(.secondary)
        }.accessibilityElement(children: .combine)
    }

    private func reloadModels() {
        do { models = try TeamCatalogModel.pinOptions(in: monitor.root); error = nil }
        catch { self.error = "无法读取模型目录。请刷新后重试。" }
    }

    private func save() {
        do {
            try TeamModelOrder(pinned: pins).save(monitor.root)
            monitor.refreshModelCatalog(localOnly: true)
            dismiss()
        } catch { self.error = "模型顺序保存失败。请重试。" }
    }
}
