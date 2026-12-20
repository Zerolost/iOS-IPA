import SwiftUI
import Combine
import UIKit

@available(iOS 26.0, *)
struct TargetsView: View {
  @EnvironmentObject private var config: ConfigStore
  @EnvironmentObject private var engine: RouterEngine
  @State private var showAdd: Bool = false
  @State private var editing: Destination?

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVStack(spacing: 16) {
          GlassCard {
            SectionHeader(title: "精准投递目标", systemImage: "target")
            Text("绑定频道、群聊、话题、General 或频道私信；同一社群可绑定多个聊天。")
              .font(.footnote).foregroundStyle(.secondary)
            RouterFlow {
              Button("新增目标", systemImage: "plus") { Haptics.tap(); showAdd = true }
                .buttonStyle(.glassProminent)
              Button("测试全部") { Haptics.tap(); testAll() }
                .buttonStyle(.glass)
                .disabled(!config.config.destinations.contains(where: \.enabled))
            }
            .controlSize(.large)
          }
          if config.config.destinations.isEmpty {
            RouterEmpty(title: "暂无目标", systemImage: "paperplane",
                        detail: "将目标频道或群聊的任意一条消息转发给 Bot，即可自动绑定 chat_id。")
          }
          ForEach(config.config.destinations) { d in
            ListRowCard {
              Text(d.name).font(.headline).accessibilityAddTraits(.isHeader)
              RouterFlow {
                StatusPill(title: d.enabled ? "已启用" : "已停用", color: d.enabled ? .green : .gray)
                StatusPill(title: d.kind.label, color: .blue)
              }
              Text(d.routeLabel).font(.subheadline)
              Text("chat_id \(d.chatId)" + (d.threadId.map { " · thread \($0)" } ?? ""))
                .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
              if !d.aliases.isEmpty || !d.keywords.isEmpty {
                Text("线索：" + (d.aliases + d.keywords).joined(separator: "、"))
                  .font(.footnote).foregroundStyle(.secondary)
              }
              Divider()
              RouterFlow {
                Button("编辑") { Haptics.tap(); editing = d }.buttonStyle(.glass)
                Button("测试") { Haptics.tap(); test(d) }.buttonStyle(.glass)
                Button(d.enabled ? "停用" : "启用") { Haptics.tap(); toggle(d) }
                  .buttonStyle(.glass).routerFeedback(d.enabled)
                RouterDelete(title: "删除目标「\(d.name)」及关联规则？") { Haptics.warning(); delete(d) }
              }
              .font(.subheadline.weight(.medium)).controlSize(.large)
            }
          }
        }
        .padding(16)
      }
      .routerBackdrop()
      .navigationTitle("目标")
      .navigationSubtitle("共 \(config.config.destinations.count) 个目标")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button("新增目标", systemImage: "plus") { Haptics.tap(); showAdd = true }
        }
      }
      .sheet(isPresented: $showAdd) { DestinationEditor(destination: nil).presentationBackground(.ultraThinMaterial) }
      .sheet(item: $editing) { DestinationEditor(destination: $0).presentationBackground(.ultraThinMaterial) }
    }
  }

  private func toggle(_ d: Destination) {
    guard let i: Int = config.config.destinations.firstIndex(where: { $0.id == d.id }) else { return }
    config.config.destinations[i].enabled.toggle()
  }

  private func delete(_ d: Destination) {
    config.config.destinations.removeAll { $0.id == d.id }
    config.config.rules.removeAll { $0.destinationId == d.id }
  }

  private func test(_ d: Destination) {
    Task {
      do {
        _ = try await engine.api.sendMessage(token: config.config.botToken, chatId: d.chatId, thread: d.kind, threadId: d.threadId, text: "✅ 精准投递测试 · \(d.routeLabel)")
        Haptics.success()
        engine.logs.add("测试成功: \(d.routeLabel)", level: "ok")
      } catch {
        Haptics.error()
        engine.logs.add("测试失败 \(d.routeLabel): \(error.localizedDescription)", level: "error")
      }
    }
  }

  private func testAll() {
    for d: Destination in config.config.destinations where d.enabled { test(d) }
  }
}

@available(iOS 26.0, *)
struct DestinationEditor: View {
  @EnvironmentObject private var config: ConfigStore
  @Environment(\.dismiss) private var dismiss
  let destination: Destination?
  @State private var draft: Destination = Destination(name: "", chatId: 0)
  @State private var prepared: Bool = false
  @State private var chatText: String = ""
  @State private var aliasesText: String = ""
  @State private var keywordsText: String = ""
  @State private var communityText: String = ""
  @State private var threadText: String = ""

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          GlassCard {
            SectionHeader(title: "聊天与话题", systemImage: "bubble.left.and.bubble.right")
            LabeledField(title: "名称 / 话题名", text: $draft.name, placeholder: "科技资讯")
            LabeledField(title: "chat_id（-100 开头或负数）", text: $chatText,
                         placeholder: "-1001234567890", keyboard: .numbersAndPunctuation)
            LabeledField(title: "聊天标题 / 社群名", text: $draft.chatTitle, placeholder: "我的社群")
            LabeledField(title: "社群 ID（可选）", text: $communityText, keyboard: .numberPad)
            Picker("目标类型", selection: $draft.kind) {
              ForEach(TargetKind.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.menu)
            .routerFeedback(draft.kind)
            if draft.kind == .forumTopic || draft.kind == .directMessages {
              LabeledField(title: draft.kind == .forumTopic ? "message_thread_id" : "direct_messages_topic_id", text: $threadText, keyboard: .numberPad)
            }
            if draft.kind == .forumTopic {
              Text("General 话题请勿传 1：选择「General 话题」类型，发送时会自动省略线程参数。")
                .font(.caption2).foregroundStyle(.orange)
            }
          }
          GlassCard {
            SectionHeader(title: "识别线索", systemImage: "sparkle.magnifyingglass")
            LabeledField(title: "别名（逗号分隔）", text: $aliasesText, placeholder: "科技, Tech, 数码")
            LabeledField(title: "关键词（逗号分隔）", text: $keywordsText, placeholder: "AI, iPhone, 发布")
            LabeledField(title: "备注", text: $draft.note, placeholder: "可选")
            Toggle("启用", isOn: $draft.enabled)
          }
        }
        .padding(16)
      }
      .scrollDismissesKeyboard(.interactively)
      .routerBackdrop()
      .navigationTitle(destination == nil ? "新增目标" : "编辑目标")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar { RouterEditorActions(save: save) }
      .onAppear {
        guard !prepared else { return }
        prepared = true
        if let destination { draft = destination }
        chatText = draft.chatId == 0 ? "" : String(draft.chatId)
        aliasesText = draft.aliases.joined(separator: ", ")
        keywordsText = draft.keywords.joined(separator: ", ")
        communityText = draft.communityId.map(String.init) ?? ""
        threadText = draft.threadId.map(String.init) ?? ""
      }
    }
  }

  private func save() {
    draft.chatId = Int64(chatText.filter { $0.isNumber || $0 == "-" }) ?? 0
    draft.aliases = splitList(aliasesText)
    draft.keywords = splitList(keywordsText)
    draft.communityId = Int64(communityText.filter(\.isNumber))
    draft.threadId = Int64(threadText.filter(\.isNumber))
    var list: [Destination] = config.config.destinations
    if let i: Int = list.firstIndex(where: { $0.id == draft.id }) { list[i] = draft }
    else { list.append(draft) }
    config.config.destinations = list
    config.saveNow()
    Haptics.success()
    dismiss()
  }

  private func splitList(_ text: String) -> [String] {
    text.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }
}
