import SwiftUI

@available(iOS 26.0, *)
struct GroupAISettingsView: View {
  @ObservedObject var service: GroupAIService

  var body: some View {
    ScrollView {
      LazyVStack(spacing: 16) {
        GlassCard {
          SectionHeader(title: "群聊 AI", systemImage: "person.3.sequence.fill")
          Text("管理员在群里发送 /band 完成绑定，群成员就能用 /ask。/ai on 后，AI 观察 Bot 实际收到的新消息，自行选择回复对象或不回复。")
            .font(.caption).foregroundStyle(.secondary)
          Text("共享上下文会发送给当前配置的模型供应商。请先向群员说明；不读取入群前历史、不跨群读取、不向陌生人私聊。")
            .font(.caption).foregroundStyle(.orange)
          Text("模型请求始终使用 SSE；群里按节流编辑消息逐步展示。强杀、系统挂起或断网会中断处理。")
            .font(.caption2).foregroundStyle(.secondary)
          if !service.lastError.isEmpty { Text(service.lastError).font(.caption).foregroundStyle(.orange).textSelection(.enabled).routerFeedback(service.lastError) }
        }
        if service.snapshots.isEmpty {
          RouterEmpty(title: "还没有绑定群聊", systemImage: "bubble.left.and.bubble.right",
                      detail: "把 Bot 设为管理员或关闭隐私模式，再由群管理员发 /band。后台处理只在路由引擎实际运行时进行。")
        }
        ForEach(service.snapshots) { snapshot in
          GroupAIChatSettingsCard(service: service, chatId: snapshot.chatId)
        }
      }.padding(16)
    }
    .scrollDismissesKeyboard(.interactively)
    .routerBackdrop()
    .navigationTitle("群聊 AI")
    .navigationBarTitleDisplayMode(.inline)
    .navigationSubtitle("已绑定 \(service.snapshots.count) 个群聊")
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        RouterLink(title: "运行日志", systemImage: "list.bullet.rectangle", iconOnly: true) { LogsView() }
      }
    }
  }
}

@available(iOS 26.0, *)
private struct GroupAIChatSettingsCard: View {
  @ObservedObject var service: GroupAIService
  let chatId: Int64
  @State private var settings: GroupAISettings = GroupAISettings()
  @State private var loaded: Bool = false
  @State private var status: String = ""

  private var snapshot: GroupAISnapshot? { service.snapshots.first { $0.chatId == chatId } }

  var body: some View {
    ListRowCard {
      SectionHeader(title: snapshot?.title ?? String(chatId), systemImage: "bubble.left.and.text.bubble.right")
      Text(String(chatId)).font(.caption2.monospaced()).foregroundStyle(.secondary)
      Toggle("共享上下文与自由回复", isOn: $settings.enabled)
      Toggle("允许空闲时主动发言", isOn: $settings.proactive)
      Text("主动发言仍由 AI 判断是否有必要，不保证每次发送；仅在本群内，受间隔与冷却限制。")
        .font(.caption2).foregroundStyle(.secondary)
      LabeledField(title: "本群模型（留空继承设置）", text: $settings.model)
      Picker("图片输入能力", selection: $settings.vision) {
        Text("自动识别常见模型").tag(AIVisionOverride.automatic)
        Text("确认模型支持识图").tag(AIVisionOverride.enabled)
        Text("仅文字").tag(AIVisionOverride.disabled)
      }
      .routerFeedback(settings.vision)
      Text("自动模式依据模型名估计，不是供应商能力声明。自定义视觉模型请明确选择支持；图片下载后缩小为内嵌数据，不向模型传 Bot Token。")
        .font(.caption2).foregroundStyle(.secondary)
      Stepper("上下文上限 \(settings.contextTokenLimit) tokens", value: $settings.contextTokenLimit, in: 4096...372000, step: 4096)
        .routerFeedback(settings.contextTokenLimit, numeric: true)
      Stepper("主动检查至少间隔 \(Int(settings.idleSeconds / 60)) 分钟", value: $settings.idleSeconds, in: 300...86400, step: 300)
        .routerFeedback(settings.idleSeconds, numeric: true)
      Stepper("发言冷却 \(Int(settings.cooldownSeconds / 60)) 分钟", value: $settings.cooldownSeconds, in: 60...86400, step: 60)
        .routerFeedback(settings.cooldownSeconds, numeric: true)
      Divider()
      if let snapshot {
        Text("活动上下文 \(snapshot.messageCount) 条 · 预算估计 \(snapshot.estimatedTokens)/\(snapshot.inputBudget)")
          .font(.caption2.monospaced()).foregroundStyle(.secondary)
          .routerFeedback(snapshot.estimatedTokens, numeric: true)
          .routerFeedback(snapshot.messageCount, numeric: true)
        Text("实际预算还会保守受模型窗口与输出预留限制，超预算先摘要；原始记录留在本机，不以静默截断冒充完整上下文。")
          .font(.caption2).foregroundStyle(.secondary)
        if !snapshot.summary.isEmpty {
          DisclosureGroup("当前上下文摘要") { Text(snapshot.summary).font(.caption).textSelection(.enabled) }
        }
        if !snapshot.lastError.isEmpty { Text(snapshot.lastError).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
      }
      Button("保存本群设置") {
        do {
          try service.updateSettings(settings, for: chatId)
          status = "已保存；不发送测试消息。"
          Haptics.success()
        } catch { status = error.localizedDescription; Haptics.error() }
      }
      .buttonStyle(.glassProminent).controlSize(.large)
      .disabled(!loaded).routerFeedback(loaded)
      if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary).routerFeedback(status) }
    }
    .onChange(of: settings) { _, _ in status = "" }
    .onAppear {
      guard !loaded else { return }
      if let value: GroupAISettings = service.settings(for: chatId) { settings = value; loaded = true }
    }
  }
}
