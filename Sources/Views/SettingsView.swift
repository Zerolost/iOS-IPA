import SwiftUI
import UIKit
import Combine

@available(iOS 26.0, *)
struct SettingsView: View {
  @EnvironmentObject private var config: ConfigStore
  @EnvironmentObject private var engine: RouterEngine
  @EnvironmentObject private var account: MTProtoAccount
  @State private var showImport: Bool = false
  // Owner ID 用独立文本状态，避免输入 "," "，" "/" 时被解析成空数组导致输入框被清空
  @State private var ownerText: String = ""
  @State private var showShare: Bool = false
  @State private var exportedURL: URL?

  var body: some View {
    NavigationStack {
      ScrollView {
        LazyVStack(spacing: 18) {
          GlassCard {
            SectionHeader(title: "Bot 凭据", systemImage: "key.fill")
            LabeledField(title: "Bot Token（Keychain 保存）", text: $config.config.botToken, placeholder: "123456:ABC...", secure: true)
            LabeledField(title: "Owner ID（逗号 / 顿号分隔，留空=不限制）", text: $ownerText, keyboard: .numbersAndPunctuation)
              .onChange(of: ownerText) { _, value in
                commitOwners(value)
              }
            Toggle("允许 Bot 自身消息触发（谨慎）", isOn: $config.config.allowSelfTrigger)
            Text("请到 @BotFather 关闭隐私模式并把 Bot 设为频道/群管理员；改动隐私模式后需把 Bot 移出群再重新添加。")
              .font(.caption2).foregroundStyle(.secondary)
          }

          ListRowCard {
            SectionHeader(title: "AI 辅助识别", systemImage: "sparkles")
            Toggle("启用 OpenAI 兼容模型分类", isOn: $config.config.ai.enabled)
            LabeledField(title: "Base URL", text: $config.config.ai.baseURL, placeholder: "https://api.openai.com/v1")
            LabeledField(title: "模型", text: $config.config.ai.model, placeholder: "gpt-4o-mini")
            LabeledField(title: "API Key（Keychain 保存）", text: $config.config.ai.apiKey, placeholder: "sk-...", secure: true)
            HStack {
              Text("最低置信度 \(String(format: "%.2f", config.config.ai.minConfidence))").font(.caption)
              Slider(value: $config.config.ai.minConfidence, in: 0...1, step: 0.05)
            }
            LabeledField(title: "System Prompt", text: $config.config.ai.systemPrompt)
            Text("AI 只在本地规则/关键词都未命中时调用；输出必须是纯 JSON，且 destination_id 必须在目标列表里。")
              .font(.caption2).foregroundStyle(.secondary)
            Divider()
            Toggle("允许 Bot 内聊天测试（/chat）", isOn: $config.config.ai.chatEnabled)
            Text("聊天提示词已迁到「人格」页，可整段自定义。").font(.caption2).foregroundStyle(.secondary)
            Stepper("聊天最大 token \(config.config.ai.chatMaxTokens)", value: $config.config.ai.chatMaxTokens, in: 128...4000, step: 128)
            NavigationLink("在这里聊天测试模型", destination: ChatTestView())
            NavigationLink("人格设置（私聊回复风格）", destination: PersonaEditorView())

            Divider()
            SectionHeader(title: "个人账号（可选）", systemImage: "person.crop.circle")
            Text("Bot 通道始终保留；登录个人账号可突破 20MB 下载 / 50MB 上传与频道权限限制。")
              .font(.caption2).foregroundStyle(.secondary)
            NavigationLink("个人账号登录与代理", destination: MTProtoSettingsView())
            NavigationLink("自适应发送节奏（独家）", destination: PacingSettingsView())
            NavigationLink("背景（内置 / 纯色 / 自定义图片）", destination: BackgroundSettingsView())
          }

          ListRowCard {
            SectionHeader(title: "投递策略", systemImage: "paperplane")
            Toggle("模拟模式（不真正发送）", isOn: $config.config.dryRun)
            Toggle("发送前需 /ok 确认", isOn: $config.config.requireConfirm)
            Toggle("低功耗时延长长轮询", isOn: $config.config.lowPowerPolling)
            Stepper("长轮询 timeout \(config.config.pollingTimeout)s", value: $config.config.pollingTimeout, in: 10...50, step: 5)
            Stepper("相册合并去抖 \(config.config.albumDebounceMs)ms", value: $config.config.albumDebounceMs, in: 200...2000, step: 100)
            Text("低电量模式自动降到 30 条/批 + 50s 长轮询；静音音频保活仅在侧载环境可用，App Store 审核会拒绝。")
              .font(.caption2).foregroundStyle(.secondary)
          }

          ListRowCard {
            SectionHeader(title: "锁屏与后台", systemImage: "lock.fill")
            HStack(spacing: 8) {
              StatusPill(title: engine.keepAlive.isActive ? "音频保活中" : "未保活", color: engine.keepAlive.isActive ? .green : .gray)
              StatusPill(title: engine.keepAlive.protectedDataAvailable ? "数据可读" : "锁定", color: engine.keepAlive.protectedDataAvailable ? .blue : .orange)
              StatusPill(title: engine.keepAlive.lowPowerMode ? "低电量" : "正常", color: engine.keepAlive.lowPowerMode ? .orange : .green)
            }
            Text("配置与 Keychain 使用 AfterFirstUnlock，锁屏后可继续读；offset 持久化，进程被系统回收后靠 update_id 去重与重放恢复。")
            NavigationLink("运行日志（最近 300 条）", destination: LogsView())
              .font(.caption2).foregroundStyle(.secondary)
            Text("诚实说明：iOS 无法保证无限期后台运行。来电、其他 App 抢音频、内存压力、重启未解锁、上滑杀掉都会中断长轮询。")
              .font(.caption2).foregroundStyle(.orange)
          }

          ListRowCard {
            SectionHeader(title: "配置管理", systemImage: "square.and.arrow.up")
            HStack(spacing: 10) {
              Button("导出（不含密钥）") {
                Haptics.tap()
                exportedURL = config.exportConfig()
                showShare = exportedURL != nil
              }.buttonStyle(.glass)
              Button("导入") { Haptics.tap(); showImport = true }.buttonStyle(.glass)
              Button("立即保存") { Haptics.success(); config.saveNow() }.buttonStyle(.glassProminent)
            }
          }
        }
        .padding(16)
      }
      .scrollContentBackground(.hidden)
      .softScrollEdges()
      .background(alignment: .top) { AppBackground() }
      .navigationTitle("设置")
      .onAppear { syncOwnerText() }
      .sheet(isPresented: $showImport) { ImportView().presentationBackground(.ultraThinMaterial) }
      .sheet(isPresented: $showShare) {
        if let exportedURL {
          ShareSheet(url: exportedURL)
            .presentationBackground(.ultraThinMaterial)
        }
      }
    }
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
struct ImportView: View {
  @EnvironmentObject private var config: ConfigStore
  @Environment(\.dismiss) private var dismiss
  @State private var text: String = ""
  @State private var message: String = ""

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 16) {
          GlassCard {
            SectionHeader(title: "导入配置 JSON", systemImage: "square.and.arrow.down")
            TextEditor(text: $text)
              .frame(minHeight: 260)
              .font(.caption.monospaced())
              .padding(8)
              .glassEffect(.regular, in: .rect(cornerRadius: 12))
            Text(message).font(.caption).foregroundStyle(message.hasPrefix("✅") ? .green : .red)
            Button("导入") {
              let ok: Bool = config.importConfig(from: Data(text.utf8))
              message = ok ? "✅ 已导入" : "❌ JSON 解析失败"
              if ok { Haptics.success() } else { Haptics.error() }
            }
            .buttonStyle(.glassProminent)
          }
        }
        .padding(16)
      }
      .scrollContentBackground(.hidden)
      .softScrollEdges()
      .background(alignment: .top) { AppBackground() }
      .navigationTitle("导入")
      .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("关闭") { Haptics.tap(); dismiss() } } }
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
