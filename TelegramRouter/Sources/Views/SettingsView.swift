import SwiftUI
import UIKit
import Combine

@available(iOS 26.0, *)
struct SettingsView: View {
  @EnvironmentObject private var engine: RouterEngine

  var body: some View {
    NavigationStack {
      SettingsContent(engine: engine)
    }
  }
}

private enum SettingsSection: String, CaseIterable, Hashable {
  case credentials = "Bot 凭据"
  case plugins = "外观与插件"
  case recognition = "AI 辅助识别"
  case chat = "对话与群聊"
  case account = "个人账号"
  case delivery = "投递策略"
  case background = "锁屏与后台"
  case transfer = "配置管理"
}

@available(iOS 26.0, *)
private struct SettingsContent: View {
  let engine: RouterEngine
  @EnvironmentObject private var config: ConfigStore
  @State private var edits: FieldEdits = FieldEdits()
  @State private var saveRequests: Int = 0
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var showImport: Bool = false
  // Owner ID 用独立文本状态，避免输入 "," "，" "/" 时被解析成空数组导致输入框被清空
  @State private var ownerText: String = ""
  @State private var showShare: Bool = false
  @State private var exportedURL: URL?

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 16) {
          GlassCard {
            SectionHeader(title: "Bot 凭据", systemImage: "key.fill")
            LabeledField(title: "Bot Token（Keychain 保存）", text: $config.config.botToken, placeholder: "123456:ABC...", secure: true, edits: edits)
            LabeledField(title: "Owner ID（逗号 / 顿号分隔，留空不开放全局管理）", text: Binding(
              get: { ownerText }, set: { value in ownerText = value; commitOwners(value) }
            ), keyboard: .numbersAndPunctuation, edits: edits)
            Toggle("允许 Bot 自身消息触发（谨慎）", isOn: $config.config.allowSelfTrigger)
            Text("请到 @BotFather 关闭隐私模式并把 Bot 设为频道/群管理员；改动隐私模式后需把 Bot 移出群再重新添加。")
              .font(.footnote).foregroundStyle(.secondary)
          }
          .id(SettingsSection.credentials)

          ListRowCard(spacing: 6) {
            SectionHeader(title: "外观与插件", systemImage: "square.grid.2x2")
            SettingsBackgroundLink()
            Divider().padding(.leading, 42)
            if let library: RouterWorkflowLibrary = engine.workflowLibrary {
              RouterLink(title: "群聊工作流", systemImage: "puzzlepiece.extension", detail: "RouterPack v2") {
                RouterWorkflowView(library: library, groups: engine.groupAI.snapshots)
              }
            } else {
              Text("AI 工作流插件库不可用；原数据已保护。请检查运行日志。")
                .font(.caption).foregroundStyle(.orange)
            }
            Divider().padding(.leading, 42)
            RouterLink(title: "福利与频道投递", systemImage: "shippingbox", detail: "RouterPack v1") {
              RouterPackView(controller: engine.routerPack)
            }
          }
          .id(SettingsSection.plugins)

          ListRowCard {
            SectionHeader(title: "AI 辅助识别", systemImage: "sparkles")
            Toggle("启用 OpenAI 兼容模型分类", isOn: $config.config.ai.enabled)
            LabeledField(title: "Base URL", text: $config.config.ai.baseURL, placeholder: "https://api.openai.com/v1", edits: edits)
            LabeledField(title: "模型", text: $config.config.ai.model, placeholder: "gpt-4o-mini", edits: edits)
            LabeledField(title: "API Key（Keychain 保存）", text: $config.config.ai.apiKey, placeholder: "sk-...", secure: true, edits: edits)
            VStack(alignment: .leading, spacing: 4) {
              Text("最低置信度 \(String(format: "%.2f", config.config.ai.minConfidence))").font(.caption.monospacedDigit())
                .routerFeedback(config.config.ai.minConfidence, numeric: true)
              Slider(value: $config.config.ai.minConfidence, in: 0...1, step: 0.05)
                .accessibilityLabel("最低置信度")
            }
            LabeledField(title: "System Prompt", text: $config.config.ai.systemPrompt, edits: edits)
            Text("AI 只在本地规则/关键词都未命中时调用；输出必须是纯 JSON，且 destination_id 必须在目标列表里。")
              .font(.footnote).foregroundStyle(.secondary)
          }
          .id(SettingsSection.recognition)

          ListRowCard {
            SectionHeader(title: "对话与群聊", systemImage: "bubble.left.and.bubble.right")
            Toggle("允许 Bot 内聊天测试（/chat）", isOn: $config.config.ai.chatEnabled)
            Text("聊天提示词已迁到「人格」页，可整段自定义。").font(.footnote).foregroundStyle(.secondary)
            Stepper("聊天最大 token \(config.config.ai.chatMaxTokens)", value: $config.config.ai.chatMaxTokens, in: 128...4000, step: 128)
              .routerFeedback(config.config.ai.chatMaxTokens, numeric: true)
            VStack(spacing: 6) {
              RouterLink(title: "聊天测试", systemImage: "waveform.path.ecg") { ChatTestView() }
              Divider().padding(.leading, 42)
              RouterLink(title: "人格与私聊回复风格", systemImage: "theatermasks") { PersonaEditorView() }
              Divider().padding(.leading, 42)
              RouterLink(title: "群聊 AI、识图与主动消息", systemImage: "person.3") { GroupAISettingsView(service: engine.groupAI) }
            }
          }
          .id(SettingsSection.chat)

          ListRowCard {
            SectionHeader(title: "个人账号（可选）", systemImage: "person.crop.circle")
            Text("Bot 通道始终保留；登录个人账号可突破 20MB 下载 / 50MB 上传与频道权限限制。")
              .font(.footnote).foregroundStyle(.secondary)
            VStack(spacing: 6) {
              RouterLink(title: "个人账号登录与代理", systemImage: "person.crop.circle") { MTProtoSettingsView() }
              Divider().padding(.leading, 42)
              RouterLink(title: "自适应发送节奏", systemImage: "speedometer") { PacingSettingsView() }
            }
          }
          .id(SettingsSection.account)

          ListRowCard {
            SectionHeader(title: "投递策略", systemImage: "paperplane")
            Toggle("模拟模式（不真正发送）", isOn: $config.config.dryRun)
            Toggle("发送前需 /ok 确认", isOn: $config.config.requireConfirm)
            Toggle("低功耗时延长长轮询", isOn: $config.config.lowPowerPolling)
            Stepper("长轮询 timeout \(config.config.pollingTimeout)s", value: $config.config.pollingTimeout, in: 10...50, step: 5)
              .routerFeedback(config.config.pollingTimeout, numeric: true)
            Stepper("相册合并去抖 \(config.config.albumDebounceMs)ms", value: $config.config.albumDebounceMs, in: 200...2000, step: 100)
              .routerFeedback(config.config.albumDebounceMs, numeric: true)
            Text("低电量模式自动降到 30 条/批 + 50s 长轮询；静音音频保活仅在侧载环境可用，App Store 审核会拒绝。")
              .font(.footnote).foregroundStyle(.secondary)
          }
          .id(SettingsSection.delivery)

          ListRowCard {
            SectionHeader(title: "锁屏与后台", systemImage: "lock.fill")
            KeepAliveStatus(service: engine.keepAlive, detailed: true)
            Text("配置与 Keychain 使用 AfterFirstUnlock，锁屏后可继续读；offset 持久化，进程被系统回收后靠 update_id 去重与重放恢复。")
            RouterLink(title: "运行日志（最近 300 条）", systemImage: "list.bullet.rectangle") { LogsView() }
            Text("诚实说明：iOS 无法保证无限期后台运行。来电、其他 App 抢音频、内存压力、重启未解锁、上滑杀掉都会中断长轮询。")
              .font(.footnote).foregroundStyle(.orange)
          }
          .id(SettingsSection.background)

          ListRowCard {
            SectionHeader(title: "配置管理", systemImage: "square.and.arrow.up")
            GlassEffectContainer(spacing: 6) {
              RouterFlow {
                Button("导出（不含密钥）") {
                  Haptics.tap()
                  edits.flush()
                  exportedURL = config.exportConfig()
                  showShare = exportedURL != nil
                }.buttonStyle(.glass)
                Button("导入") { edits.flush(); Haptics.tap(); showImport = true }.buttonStyle(.glass)
                Button("立即保存", action: save).buttonStyle(.glassProminent)
              }
              .controlSize(.large)
            }
          }
          .id(SettingsSection.transfer)
        }
        .routerPageInsets()
      }
      .scrollDismissesKeyboard(.interactively)
      .routerBackdrop()
      .navigationTitle("设置")
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Menu {
            ForEach(SettingsSection.allCases, id: \.self) { section in
              Button(section.rawValue) {
                edits.flush()
                Haptics.tap()
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.26)) {
                  proxy.scrollTo(section, anchor: .top)
                }
              }
            }
          } label: {
            Label("定位设置分区", systemImage: "list.bullet.indent")
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button(action: save) {
            Label("立即保存", systemImage: "checkmark")
              .symbolEffect(.bounce, value: reduceMotion ? 0 : saveRequests)
          }
        }
      }
      .onAppear { syncOwnerText() }
      .onChange(of: config.isLoaded) { _, loaded in if loaded { syncOwnerText() } }
      .sheet(isPresented: $showImport, onDismiss: syncOwnerText) {
        ImportView().presentationBackground(.ultraThinMaterial)
      }
      .sheet(isPresented: $showShare) {
        if let exportedURL {
          ShareSheet(url: exportedURL)
            .presentationBackground(.ultraThinMaterial)
        }
      }
    }
  }

  private func save() {
    edits.flush()
    config.saveNow()
    saveRequests += 1
    Haptics.success()
  }

  // 只在能解析出数字时才写回，输入分隔符不会清空
  private func commitOwners(_ raw: String) {
    let separators: CharacterSet = CharacterSet(charactersIn: ",，、/;； \n")
    let parsed: [Int64] = raw
      .components(separatedBy: separators)
      .compactMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
      .filter { $0 != 0 }
    config.config.ownerIds = Array(Set(parsed)).sorted()
  }

  private func syncOwnerText() {
    let text: String = config.config.ownerIds.map(String.init).joined(separator: ", ")
    if text != ownerText { ownerText = text }
  }
}

@available(iOS 26.0, *)
private struct SettingsBackgroundLink: View {
  @EnvironmentObject private var background: BackgroundStore

  var body: some View {
    RouterLink(title: "背景与预览", systemImage: "photo", detail: background.mode.label) { BackgroundSettingsView() }
  }
}

@available(iOS 26.0, *)
struct ImportView: View {
  @EnvironmentObject private var config: ConfigStore
  @Environment(\.dismiss) private var dismiss
  @State private var text: String = ""
  @State private var imported: Bool?

  private var canImport: Bool {
    imported != true && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }

  private var message: String {
    guard let imported else { return "" }
    return imported ? "✅ 已导入" : "❌ JSON 解析失败"
  }

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          GlassCard {
            SectionHeader(title: "导入配置 JSON", systemImage: "square.and.arrow.down")
            TextEditor(text: $text)
              .scrollContentBackground(.hidden)
              .frame(minHeight: 260)
              .font(.caption.monospaced())
              .padding(8)
              .routerInput()
              .accessibilityLabel("配置 JSON")
              .onChange(of: text) { _, _ in imported = nil }
            Text(message).font(.footnote).foregroundStyle(imported == true ? .green : .red)
              .routerFeedback(message)
          }
        }
        .padding(16)
      }
      .scrollDismissesKeyboard(.interactively)
      .routerBackdrop()
      .navigationTitle("导入")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭") { Haptics.tap(); dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button(imported == true ? "已导入" : "导入") {
            guard canImport else { return }
            let ok: Bool = config.importConfig(from: Data(text.utf8))
            imported = ok
            if ok { Haptics.success() } else { Haptics.error() }
          }
          .buttonStyle(.glassProminent)
          .disabled(!canImport)
          .routerFeedback(canImport)
          .routerFeedback(imported)
        }
      }
    }
  }
}

@available(iOS 26.0, *)
struct ShareSheet: UIViewControllerRepresentable {
  let url: URL

  func makeUIViewController(context: Context) -> UIActivityViewController {
    UIActivityViewController(activityItems: [url], applicationActivities: nil)
  }

  func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
