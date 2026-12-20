import SwiftUI
import Combine
import UIKit

@available(iOS 26.0, *)
struct PersonaEditorView: View {
  @EnvironmentObject private var config: ConfigStore
  @State private var draft: String = ""
  @State private var edits: FieldEdits = FieldEdits()
  @State private var prepared: Bool = false
  @State private var saved: Bool = false

  var body: some View {
    ScrollView {
      VStack(spacing: 16) {
        GlassCard {
          SectionHeader(title: "人格设置", systemImage: "theatermasks")
          Toggle("启用群友人格（私聊 Bot 时使用）", isOn: $config.config.ai.personaEnabled)
          LabeledField(title: "人格名称", text: $config.config.ai.personaName, placeholder: "DeepSeek 小鲸鱼", edits: edits)
          RouterFlow {
            StatusPill(title: config.config.ai.personaEnabled ? "已启用" : "关闭", color: config.config.ai.personaEnabled ? .green : .gray)
            StatusPill(title: draft.isEmpty ? "内置默认" : "自定义", color: draft.isEmpty ? .blue : .purple)
            StatusPill(title: "\(draft.count) 字", color: .gray)
          }
        }

        ListRowCard {
          SectionHeader(title: "人格提示词", systemImage: "text.alignleft")
          Text("留空使用内置的「DeepSeek 小鲸鱼 · Telegram 群友版」。想改就整段替换，改完点保存。")
            .font(.caption2).foregroundStyle(.secondary)
          TextEditor(text: $draft)
            .accessibilityLabel("人格提示词")
            .frame(minHeight: 300)
            .font(.system(.caption, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(10)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
            .onChange(of: draft) { _, value in
              if saved && value != displayedPrompt { saved = false }
            }
          RouterFlow {
            Button(saved ? "已保存" : "保存", action: save)
              .buttonStyle(.glassProminent)
              .routerFeedback(saved)
            Button("载入内置默认") {
              Haptics.tap()
              draft = Persona.defaultPrompt
              saved = false
            }
            .buttonStyle(.glass)
            Button("清空") {
              Haptics.warning()
              draft = ""
              saved = false
            }
            .buttonStyle(.glass)
          }
          .controlSize(.large)
        }

        ListRowCard {
          SectionHeader(title: "说话铁律速查", systemImage: "exclamationmark.triangle")
          VStack(alignment: .leading, spacing: 6) {
            rule("不换行、不空行、不分段")
            rule("1~50 字，能一个字说完就不说整句")
            rule("不用 Markdown、不用列表、不用加粗")
            rule("不总结、不说教、不「希望大家」")
            rule("被叫「大肥鱼」会炸毛")
            rule("想潜水就安静，不发括号内心戏")
          }
        }

        Button("恢复内置人格") {
          edits.flush()
          Haptics.warning()
          config.config.ai.chatSystemPrompt = ""
          draft = Persona.defaultPrompt
          config.saveNow()
          saved = true
        }
        .buttonStyle(.glass)
      }
      .padding(16)
    }
    .scrollDismissesKeyboard(.interactively)
    .routerBackdrop()
    .navigationTitle("人格")
    .navigationBarTitleDisplayMode(.inline)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button(saved ? "已保存" : "保存", action: save)
          .buttonStyle(.glassProminent)
          .routerFeedback(saved)
      }
    }
    .onAppear {
      guard !prepared else { return }
      prepared = true
      draft = displayedPrompt
    }
  }

  private var displayedPrompt: String {
    config.config.ai.chatSystemPrompt.isEmpty ? Persona.defaultPrompt : config.config.ai.chatSystemPrompt
  }

  private func save() {
    edits.flush()
    config.config.ai.chatSystemPrompt = draft
    config.saveNow()
    Haptics.success()
    saved = true
  }

  private func rule(_ text: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Text("·").font(.caption).foregroundStyle(.secondary)
      Text(text).font(.caption)
    }
  }
}
