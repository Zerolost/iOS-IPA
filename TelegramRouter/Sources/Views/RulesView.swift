import SwiftUI
import Combine
import UIKit

@available(iOS 26.0, *)
struct RulesView: View {
  @EnvironmentObject private var config: ConfigStore
  @State private var showAdd: Bool = false
  @State private var editing: Rule?

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVStack(spacing: 16) {
          GlassCard {
            SectionHeader(title: "匹配顺序", systemImage: "arrow.triangle.branch")
            Text("本地规则 → 目标别名或关键词 → AI 分类 → 默认目标。优先级数值越大，规则越先匹配。")
              .font(.footnote).foregroundStyle(.secondary)
            Button("新增规则", systemImage: "plus") { Haptics.tap(); showAdd = true }
              .buttonStyle(.glassProminent).controlSize(.large)
          }
          if config.config.rules.isEmpty {
            RouterEmpty(title: "暂无规则", systemImage: "text.magnifyingglass",
                        detail: "添加关键词或正则表达式，便可在不启用 AI 时匹配目标。")
          }
          ForEach(config.config.rules) { r in
            ListRowCard {
              Text(r.name).font(.headline).accessibilityAddTraits(.isHeader)
              RouterFlow {
                StatusPill(title: r.enabled ? "已启用" : "已停用", color: r.enabled ? .green : .gray)
                StatusPill(title: r.isRegex ? "正则" : "包含", color: r.isRegex ? .purple : .blue)
                StatusPill(title: "P\(r.priority)", color: .gray)
                  .accessibilityLabel("优先级 \(r.priority)")
              }
              Text(r.pattern).font(.footnote.monospaced()).textSelection(.enabled)
              Label(config.config.destinations.first(where: { $0.id == r.destinationId })?.routeLabel ?? "目标已删除",
                    systemImage: "arrow.turn.down.right")
                .font(.subheadline).foregroundStyle(.secondary)
              Divider()
              RouterFlow {
                Button("编辑") { Haptics.tap(); editing = r }.buttonStyle(.glass)
                Button(r.enabled ? "停用" : "启用") { Haptics.tap(); toggle(r) }
                  .buttonStyle(.glass).routerFeedback(r.enabled)
                RouterDelete(title: "删除规则「\(r.name)」？") {
                  Haptics.warning(); config.config.rules.removeAll { $0.id == r.id }
                }
              }
              .font(.subheadline.weight(.medium)).controlSize(.large)
            }
          }
        }
        .padding(16)
      }
      .routerBackdrop()
      .navigationTitle("规则")
      .navigationSubtitle("共 \(config.config.rules.count) 条规则")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("新增规则", systemImage: "plus") { Haptics.tap(); showAdd = true }
        }
      }
      .sheet(isPresented: $showAdd) { RuleEditor(rule: nil).presentationBackground(.ultraThinMaterial) }
      .sheet(item: $editing) { RuleEditor(rule: $0).presentationBackground(.ultraThinMaterial) }
    }
  }

  private func toggle(_ r: Rule) {
    guard let i: Int = config.config.rules.firstIndex(where: { $0.id == r.id }) else { return }
    config.config.rules[i].enabled.toggle()
  }
}

@available(iOS 26.0, *)
struct RuleEditor: View {
  @EnvironmentObject private var config: ConfigStore
  @Environment(\.dismiss) private var dismiss
  let rule: Rule?
  @State private var prepared: Bool = false
  @State private var draft: Rule = Rule(name: "", pattern: "", destinationId: "")

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          GlassCard {
            SectionHeader(title: "匹配条件", systemImage: "text.magnifyingglass")
            LabeledField(title: "规则名", text: $draft.name, placeholder: "苹果相关")
            LabeledField(title: "匹配内容", text: $draft.pattern, placeholder: "iPhone|iPad|苹果")
            Toggle("正则表达式", isOn: $draft.isRegex)
          }
          ListRowCard {
            SectionHeader(title: "投递目标", systemImage: "paperplane")
            Picker("目标", selection: $draft.destinationId) {
              if !hasDestination { Text("请选择目标").tag(draft.destinationId) }
              ForEach(config.config.destinations) { Text($0.routeLabel).tag($0.id) }
            }
            .routerFeedback(draft.destinationId)
            if !hasDestination {
              Text(config.config.destinations.isEmpty ? "请先在「目标」中添加投递目标。" : "请选择有效的投递目标。")
                .font(.footnote).foregroundStyle(.secondary)
            }
            Stepper("优先级 \(draft.priority)", value: $draft.priority, in: 0...100)
              .routerFeedback(draft.priority, numeric: true)
            Toggle("启用", isOn: $draft.enabled)
          }
        }
        .padding(16)
      }
      .scrollDismissesKeyboard(.interactively)
      .routerBackdrop()
      .navigationTitle(rule == nil ? "新增规则" : "编辑规则")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { RouterEditorActions(available: hasDestination, save: save) }
      .onAppear {
        guard !prepared else { return }
        prepared = true
        if let rule { draft = rule }
        if draft.destinationId.isEmpty { draft.destinationId = config.config.destinations.first?.id ?? "" }
      }
    }
  }

  private var hasDestination: Bool {
    config.config.destinations.contains(where: { $0.id == draft.destinationId })
  }

  private func save() {
    if draft.destinationId.isEmpty { draft.destinationId = config.config.destinations.first?.id ?? "" }
    var list: [Rule] = config.config.rules
    if let i: Int = list.firstIndex(where: { $0.id == draft.id }) { list[i] = draft }
    else { list.append(draft) }
    config.config.rules = list
    config.saveNow()
    Haptics.success()
    dismiss()
  }
}
