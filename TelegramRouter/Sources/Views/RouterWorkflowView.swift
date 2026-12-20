import SwiftUI
import UniformTypeIdentifiers

@available(iOS 26.0, *)
struct RouterWorkflowView: View {
  private enum ApprovalIntent: Equatable {
    case save
    case enable
    case pause
  }

  @EnvironmentObject private var config: ConfigStore
  @State private var installs: [RouterWorkflowInstall] = []
  @State private var selectedChats: [String: Set<Int64>] = [:]
  @State private var status: String = ""
  @State private var importingFile: Bool = false
  @State private var showingApproval: Bool = false
  @State private var pendingID: String = ""
  @State private var pendingIntent: ApprovalIntent = .save
  @State private var pendingSelection: Set<Int64> = []

  let library: RouterWorkflowLibrary
  let groups: [GroupAISnapshot]

  init(library: RouterWorkflowLibrary, groups: [GroupAISnapshot]) {
    self.library = library
    self.groups = groups
  }

  private var availableChatIds: Set<Int64> { Set(groups.map(\.chatId)) }

  private var providerHost: String {
    URL(string: config.config.ai.baseURL)?.host ?? "当前配置的模型服务商"
  }

  var body: some View {
    ScrollView {
      LazyVStack(spacing: 16) {
        GlassCard {
          SectionHeader(title: "群聊工作流 · v2", systemImage: "puzzlepiece.extension.fill")
          Text("只在本机保存原始 JSON、群授权和预算；导入不会执行插件或联网。每次导入均停用并撤销群授权。")
            .font(.caption).foregroundStyle(.secondary)
          Text("启用后，运行时仍须核验本群绑定状态。插件触发时可把所选群的消息上下文或图片发送给下方展示的模型服务商；请先告知群成员。")
            .font(.caption).foregroundStyle(.orange)
          Button("导入 JSON", systemImage: "square.and.arrow.down") { Haptics.tap(); importingFile = true }
            .buttonStyle(.glassProminent).controlSize(.large)
          if !status.isEmpty {
            Text(status).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
              .routerFeedback(status)
          }
        }

        if installs.isEmpty {
          RouterEmpty(title: "尚无已安装插件", systemImage: "puzzlepiece.extension",
                      detail: "导入 JSON 或添加内置样例。导入后默认停用。")
        }
        ForEach(installs) { install in
          pluginCard(install)
        }

        ListRowCard {
          SectionHeader(title: "内置样例", systemImage: "square.grid.2x2")
          Text("样例也会作为停用插件导入；需要逐群审阅并明确授权后才能启用。")
            .font(.caption).foregroundStyle(.secondary)
          ForEach(Self.samples, id: \.resource) { sample in
            Button {
              importSample(sample)
            } label: {
              VStack(alignment: .leading, spacing: 4) {
                Label(sample.title, systemImage: "doc.badge.plus").font(.body.weight(.medium))
                Text(sample.detail).font(.caption).foregroundStyle(.secondary)
              }
              .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
              .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
          }
        }
      }
      .padding(16)
    }
    .scrollDismissesKeyboard(.interactively)
    .routerBackdrop()
    .navigationTitle("工作流插件")
    .navigationBarTitleDisplayMode(.inline)
    .navigationSubtitle("已安装 \(installs.count) 个插件")
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("导入 JSON", systemImage: "square.and.arrow.down") { Haptics.tap(); importingFile = true }
      }
    }
    .onAppear { refreshSnapshot() }
    .onChange(of: groups.map(\.chatId)) { _, _ in refreshSnapshot() }
    .fileImporter(isPresented: $importingFile, allowedContentTypes: [.json], allowsMultipleSelection: false) { result in
      importFile(result)
    }
    .confirmationDialog(confirmationTitle, isPresented: $showingApproval, titleVisibility: .visible) {
      Button(confirmationActionTitle) { applyPendingApproval() }
      Button("取消", role: .cancel) { Haptics.tap() }
    } message: {
      Text(confirmationMessage)
    }
  }

  private func pluginCard(_ install: RouterWorkflowInstall) -> some View {
    ListRowCard {
      SectionHeader(title: install.pack.name, systemImage: "puzzlepiece.extension")
      RouterFlow {
        StatusPill(title: install.enabled ? "已授权并启用" : "停用", color: install.enabled ? .green : .gray)
        Text("\(install.id) · v\(install.pack.version)").font(.caption2.monospaced()).foregroundStyle(.secondary)
      }
      if let description: String = install.pack.description {
        Text(description).font(.caption).foregroundStyle(.secondary)
      }
      Divider()
      Text("能力").font(.subheadline.weight(.semibold))
      ForEach(install.pack.requires.sorted(), id: \.self) { capability in
        Label(Self.capabilityName(capability), systemImage: "checkmark.shield")
          .font(.caption.monospaced())
      }
      Text("限额：每群每天最多 \(install.pack.limits.dailyRuns) 次 · 冷却 \(install.pack.limits.cooldownSeconds) 秒 · 时区 \(install.pack.timezone)")
        .font(.caption).foregroundStyle(.secondary)
      if let quiet: RouterWorkflowPack.Limits.Hours = install.pack.limits.quietHours {
        Text("静默时段：\(quiet.from)–\(quiet.to)").font(.caption).foregroundStyle(.secondary)
      }

      ForEach(install.pack.workflows) { flow in
        VStack(alignment: .leading, spacing: 5) {
          Text("\(flow.name) · \(flow.id)").font(.subheadline.weight(.semibold))
          Text(Self.triggerDescription(flow)).font(.caption).foregroundStyle(.secondary)
          Text("受众：\(flow.audience == "admins" ? "管理员" : "群成员") · 输出：\(flow.output == "say" ? "群内主动发言" : "回复") · 上下文：\(Self.contextName(flow.context.scope))，最近 \(flow.context.recent) 条\(flow.context.summary ? "，含摘要" : "")\(flow.context.images > 0 ? "，图片 \(flow.context.images) 张" : "")")
            .font(.caption2).foregroundStyle(.secondary)
          ForEach(Array(flow.steps.enumerated()), id: \.offset) { _, step in
            Text("步骤：\(step.kind)\(step.task.map { " · \($0)" } ?? "")\(step.instruction.map { " · \($0)" } ?? step.template.map { " · \($0)" } ?? "")")
              .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.thinMaterial, in: .rect(cornerRadius: 12))
      }

      Divider()
      Text("仅可授权当前已绑定的群聊").font(.subheadline.weight(.semibold))
      let count: Int = selectedChats[install.id, default: []].count
      Text("已选择 \(count) / \(groups.count) 个群聊").font(.footnote.monospacedDigit())
        .routerFeedback(count, numeric: true)
      if groups.isEmpty {
        Text("没有可选群聊。请先在群聊 AI 中绑定群；当前插件不能授权或启用。")
          .font(.caption).foregroundStyle(.orange)
      }
      ForEach(groups) { group in
        let selected: Bool = selectedChats[install.id, default: []].contains(group.chatId)
        Button {
          Haptics.tap()
          toggle(group.chatId, for: install.id)
        } label: {
          HStack(spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
              .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
              Text(group.title).foregroundStyle(.primary)
              Text("\(group.chatId) · \(group.model.isEmpty ? "群聊 AI 当前模型" : group.model)")
                .font(.caption2.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
          }
          .frame(minHeight: 44)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .routerFeedback(selected)
      }

      RouterFlow {
        Button("保存授权并保持停用") { requestApproval(install, intent: .save) }
          .buttonStyle(.glass)
        Button("确认授权并启用") { requestApproval(install, intent: .enable) }
          .buttonStyle(.glassProminent)
          .disabled(count == 0 || groups.isEmpty)
          .routerFeedback(count == 0)
      }
      .controlSize(.large)
      if install.enabled {
        Button("暂停此插件") { requestApproval(install, intent: .pause) }
          .buttonStyle(.glass)
      }
      ShareLink(item: RouterWorkflowExport(data: install.data, filename: "\(install.id).trplugin.json"), preview: SharePreview("\(install.pack.name) · 停用原始 JSON")) {
        Label("分享原始 JSON（文件本身为停用配置）", systemImage: "square.and.arrow.up")
      }
      .buttonStyle(.glass)
    }
  }

  private func refreshSnapshot() {
    installs = library.installs
    for install: RouterWorkflowInstall in installs {
      let prior: Set<Int64> = selectedChats[install.id] ?? install.chatIds
      selectedChats[install.id] = prior.intersection(availableChatIds)
    }
  }

  private func toggle(_ chatId: Int64, for id: String) {
    var selected: Set<Int64> = selectedChats[id] ?? []
    if selected.contains(chatId) { selected.remove(chatId) } else { selected.insert(chatId) }
    selectedChats[id] = selected.intersection(availableChatIds)
  }

  private func importSample(_ sample: Sample) {
    do {
      let data: Data = try RouterWorkflowPack.resource(sample.resource)
      try importData(data)
      Haptics.success()
    } catch {
      status = error.localizedDescription
      Haptics.error()
    }
  }

  private func importFile(_ result: Result<[URL], Error>) {
    do {
      let urls: [URL] = try result.get()
      guard let url: URL = urls.first else { throw RouterWorkflowLibraryError.invalid("未选择 JSON 文件。") }
      let access: Bool = url.startAccessingSecurityScopedResource()
      defer { if access { url.stopAccessingSecurityScopedResource() } }
      let handle: FileHandle = try FileHandle(forReadingFrom: url)
      defer { try? handle.close() }
      let maximum: Int = 256 * 1024
      let data: Data = try handle.read(upToCount: maximum + 1) ?? Data()
      guard data.count <= maximum else { throw RouterWorkflowLibraryError.invalid("文件超过 256 KiB 安全上限，未导入。") }
      try importData(data)
      Haptics.success()
    } catch {
      status = error.localizedDescription
      Haptics.error()
    }
  }

  private func importData(_ data: Data) throws {
    let id: String = try library.importPack(data)
    selectedChats[id] = []
    refreshSnapshot()
    status = "已本机保存并严格校验；插件已停用，群授权已清空。"
  }

  private func requestApproval(_ install: RouterWorkflowInstall, intent: ApprovalIntent) {
    let selected: Set<Int64> = selectedChats[install.id, default: []].intersection(availableChatIds)
    guard intent != .enable || !selected.isEmpty else {
      status = "至少勾选一个当前已绑定群，才能启用。"
      Haptics.error()
      return
    }
    guard intent != .enable || !groups.isEmpty else {
      status = "没有当前已绑定群，不能启用。"
      Haptics.error()
      return
    }
    pendingID = install.id
    pendingIntent = intent
    pendingSelection = intent == .pause ? install.chatIds : selected
    showingApproval = true
    Haptics.tap()
  }

  private func applyPendingApproval() {
    do {
      let enabled: Bool = pendingIntent == .enable
      try library.setApproval(id: pendingID, chatIds: pendingSelection, enabled: enabled)
      refreshSnapshot()
      status = enabled ? "已保存授权并启用；运行时仍会核验本群绑定。" : "已保存授权；插件保持停用。"
      if pendingIntent == .pause { status = "插件已暂停；已保留已选择的群授权。" }
      Haptics.success()
    } catch {
      status = error.localizedDescription
      Haptics.error()
    }
  }

  private var confirmationTitle: String {
    switch pendingIntent {
    case .save: return "保存此插件的群聊授权？"
    case .enable: return "确认向所选群启用此插件？"
    case .pause: return "暂停此插件？"
    }
  }

  private var confirmationActionTitle: String {
    switch pendingIntent {
    case .save: return "保存授权，保持停用"
    case .enable: return "确认授权并启用"
    case .pause: return "暂停插件"
    }
  }

  private var confirmationMessage: String {
    guard let install: RouterWorkflowInstall = installs.first(where: { $0.id == pendingID }) else {
      return "找不到插件；未作任何更改。"
    }
    let chatIds: Set<Int64> = pendingSelection
    let destinations: String = groups.filter { chatIds.contains($0.chatId) }
      .map { "\($0.title) (\($0.chatId))" }
      .joined(separator: "、")
    let models: String = groups.filter { chatIds.contains($0.chatId) }
      .map { $0.model.isEmpty ? "群聊 AI 当前模型" : $0.model }
      .uniqued()
      .joined(separator: "、")
    let capabilities: String = install.pack.requires.sorted().map(Self.capabilityName).joined(separator: "、")
    let flows: String = install.pack.workflows.map { "\($0.name)：\(Self.contextName($0.context.scope))上下文" }.joined(separator: "；")
    let action: String = pendingIntent == .pause ? "仅暂停插件，不会清除已保存的群授权。" : pendingIntent == .save ? "保存后保持停用；不会运行或联网。" : "启用只允许以下已勾选群；运行时仍须检查本群绑定状态。"
    let requiresProactive: Bool = install.pack.workflows.contains { (flow: RouterWorkflow) in flow.trigger.scheduled }
    let proactiveNotice: String = requiresProactive ? "\n需在每个已授权群由管理员单独执行 /proactive on，才能运行主动/定时流程。" : ""
    let policyNotice: String = install.pack.workflows.compactMap { (flow: RouterWorkflow) -> String? in
      guard let policy: RouterWorkflow.Context.Policy = flow.context.policy else { return nil }
      let identityNotice: String = policy.identities == "anonymous" ? "身份以群内临时代号替代" : "向模型提供可见身份"
      let quoteNotice: String = policy.quotes == "omit" ? "省略引用消息" : "仅附带已选上下文中的引用"
      return "上下文策略：仅取最近 \(policy.maxAgeSeconds) 秒消息，\(policy.includeBots ? "包含" : "排除")机器人，\(identityNotice)，\(quoteNotice)，每次模型输入预算为 \(policy.inputTokens) 估算 token。匿名模式不是 PII 检测；自由文本和图片中的身份不会自动脱敏。"
    }.joined(separator: "\n")
    let policySummary: String = policyNotice.isEmpty ? "" : "\n" + policyNotice
    return "插件：\(install.pack.name)\n能力：\(capabilities)\n群：\(destinations.isEmpty ? "无" : destinations)\n模型服务商：\(providerHost)\n有效模型：\(models.isEmpty ? "无" : models)\n用途：\(flows)。触发后，按插件配置把对应群的消息上下文或图片交给此服务商处理。\(proactiveNotice)\(policySummary)\n\(action)"
  }

  private static let samples: [Sample] = [
    Sample(resource: "group-notice.trplugin", title: "本地小工具", detail: "固定文本，无模型"),
    Sample(resource: "group-faq.trplugin", title: "群内问答", detail: "内置知识与模型"),
    Sample(resource: "group-digest.trplugin", title: "群聊简报", detail: "每日配额与静默时段"),
    Sample(resource: "group-copilot.trplugin", title: "群聊助手", detail: "翻译、视觉与摘要")
  ]

  private static func capabilityName(_ capability: String) -> String {
    let names: [String: String] = [
      "group.events.v1": "读取群新消息事件",
      "group.reply.v1": "回复触发消息",
      "group.say.v1": "在群内主动发言",
      "ai.stream.v1": "调用模型生成内容",
      "ai.gate.v1": "调用模型判断是否回复",
      "ai.vision.v1": "向模型发送图片以识图",
      "ai.result.json.v1": "结构化 JSON 结果通过校验后才发布或继续",
      "context.policy.v1": "过滤消息年龄、Bot、身份、引用与输入预算",
      "memory.recent.v1": "使用所授权群的近期上下文",
      "memory.summary.v1": "使用所授权群的上下文摘要",
      "knowledge.inline.v1": "检索插件内嵌知识",
      "timing.proactive.v1": "使用插件主动定时功能"
    ]
    return names[capability] ?? capability
  }

  private static func contextName(_ scope: String) -> String {
    switch scope {
    case "current": return "当前消息"
    case "thread": return "当前话题"
    case "group": return "群聊"
    default: return scope
    }
  }

  private static func triggerDescription(_ flow: RouterWorkflow) -> String {
    let trigger: RouterWorkflow.Trigger = flow.trigger
    if let command: String = trigger.name { return "触发：/\(command)" }
    if let at: String = trigger.at { return "触发：每日 \(at)" }
    switch trigger.kind {
    case "message": return "触发：群消息"
    case "photo": return "触发：图片"
    case "reply": return "触发：回复"
    case "idle": return "触发：空闲时"
    default: return "触发：\(trigger.kind)"
    }
  }
}

private struct Sample {
  let resource: String
  let title: String
  let detail: String
}

private struct RouterWorkflowExport: Transferable {
  let data: Data
  let filename: String

  static var transferRepresentation: some TransferRepresentation {
    FileRepresentation(exportedContentType: .json) { (export: RouterWorkflowExport) throws -> SentTransferredFile in
      let url: URL = FileManager.default.temporaryDirectory.appendingPathComponent(export.filename)
      try export.data.write(to: url, options: .atomic)
      return SentTransferredFile(url)
    }
  }
}

private extension Array where Element == String {
  func uniqued() -> [String] {
    var seen: Set<String> = []
    return filter { seen.insert($0).inserted }
  }
}
