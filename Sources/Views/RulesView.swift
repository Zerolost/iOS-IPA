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
            SectionHeader(title: "本地规则优先", systemImage: "arrow.triangle.branch")
            Text("命中顺序：本地规则 → 目标别名/关键词 → AI 分类 → 默认目标。规则优先级数值越大越先匹配。")
              .font(.caption).foregroundStyle(.secondary)
            Button("新增规则") { Haptics.tap(); showAdd = true }.buttonStyle(.glassProminent)
          }
          if config.config.rules.isEmpty {
            GlassCard { Text("暂无规则，可在不启用 AI 的情况下按关键词精准路由。").font(.caption).foregroundStyle(.secondary) }
          }
          ForEach(config.config.rules) { r in
            ListRowCard(spacing: 9) {
              HStack {
                Text(r.name).font(.headline)
                Spacer()
                StatusPill(title: r.isRegex ? "正则" : "包含", color: r.isRegex ? .purple : .blue)
                StatusPill(title: "P\(r.priority)", color: .gray)
              }
              Text(r.pattern).font(.caption.monospaced()).foregroundStyle(.secondary)
              Text("→ " + (config.config.destinations.first(where: { $0.id == r.destinationId })?.routeLabel ?? "目标已删除"))
                .font(.caption)
              HStack(spacing: 10) {
                Button("编辑") { Haptics.tap(); editing = r }.buttonStyle(.glass)
                Button(r.enabled ? "停用" : "启用") { Haptics.tap(); toggle(r) }.buttonStyle(.glass)
                Button("删除") { Haptics.warning(); config.config.rules.removeAll { $0.id == r.id } }.buttonStyle(.glass)
              }
              .font(.caption)
            }
          }
        }
        .padding(16)
      }
      .scrollContentBackground(.hidden)
      .softScrollEdges()
      .background(alignment: .top) { AppBackground() }
      .navigationTitle("规则")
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
  @State private var draft: Rule = Rule(name: "", pattern: "", destinationId: "")

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          GlassCard {
            SectionHeader(title: rule == nil ? "新增规则" : "编辑规则", systemImage: "square.and.pencil")
            LabeledField(title: "规则名", text: $draft.name, placeholder: "苹果相关")
            LabeledField(title: "匹配内容", text: $draft.pattern, placeholder: "iPhone|iPad|苹果")
            Picker("目标", selection: $draft.destinationId) {
              ForEach(config.config.destinations) { Text($0.routeLabel).tag($0.id) }
            }
            Toggle("正则表达式", isOn: $draft.isRegex)
            Stepper("优先级 \(draft.priority)", value: $draft.priority, in: 0...100)
            Toggle("启用", isOn: $draft.enabled)
          }
          Button("保存") {
            if draft.destinationId.isEmpty { draft.destinationId = config.config.destinations.first?.id ?? "" }
            var list: [Rule] = config.config.rules
            if let i: Int = list.firstIndex(where: { $0.id == draft.id }) { list[i] = draft }
            else { list.append(draft) }
            config.config.rules = list
            config.saveNow()
            Haptics.success()
            dismiss()
          }
          .buttonStyle(.glassProminent)
        }
        .padding(16)
      }
      .scrollContentBackground(.hidden)
      .softScrollEdges()
      .background(alignment: .top) { AppBackground() }
      .navigationTitle(rule == nil ? "新增规则" : "编辑规则")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("关闭") { Haptics.tap(); dismiss() }
        }
      }
      .onAppear {
        if let rule { draft = rule }
        if draft.destinationId.isEmpty { draft.destinationId = config.config.destinations.first?.id ?? "" }
      }
    }
  }
}
