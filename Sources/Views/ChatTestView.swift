import SwiftUI
import Combine
import UIKit

// 应用内聊天测试：不进 Telegram，直接验证模型可用性与延迟
@available(iOS 26.0, *)
struct ChatTestView: View {
  @EnvironmentObject private var config: ConfigStore
  @EnvironmentObject private var logs: LogStore
  @State private var input: String = ""
  @State private var messages: [Item] = []
  @State private var busy: Bool = false
  @State private var lastMeta: String = ""
  @State private var modelList: [String] = []
  @State private var showModels: Bool = false
  @FocusState private var focused: Bool

  struct Item: Identifiable {
    let id: String = UUID().uuidString
    let role: String
    let text: String
    let meta: String
  }

  var body: some View {
    VStack(spacing: 0) {
      ScrollViewReader { proxy in
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            if messages.isEmpty {
              GlassCard {
                SectionHeader(title: "模型可用性测试", systemImage: "waveform.path.ecg")
                Text("端点：\(config.config.ai.baseURL)").font(.caption2).foregroundStyle(.secondary)
                Text("模型：\(config.config.ai.model)").font(.caption2).foregroundStyle(.secondary)
                Text("这里发的消息只用于对话测试，不会转发到任何目标。")
                  .font(.caption2).foregroundStyle(.secondary)
              }
            }
            ForEach(messages) { m in
              HStack {
                if m.role == "user" { Spacer(minLength: 40) }
                VStack(alignment: m.role == "user" ? .trailing : .leading, spacing: 4) {
                  Text(m.text)
                    .font(.callout)
                    .textSelection(.enabled)
                  if !m.meta.isEmpty {
                    Text(m.meta).font(.caption2).foregroundStyle(.secondary)
                  }
                }
                .padding(12)
                .background {
                  RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(m.role == "user"
                          ? Color(red: 0.36, green: 0.60, blue: 1.0).opacity(0.24)
                          : Color.white.opacity(0.06))
                }
                if m.role != "user" { Spacer(minLength: 40) }
              }
              .id(m.id)
            }
            if busy {
              HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("思考中…").font(.caption).foregroundStyle(.secondary)
              }
              .padding(12)
            }
          }
          .padding(16)
        }
        .scrollContentBackground(.hidden)
      .softScrollEdges()
      .background(alignment: .top) { AppBackground() }
        .onChange(of: messages.count) { _, _ in
          if let last = messages.last { withAnimation(.snappy) { proxy.scrollTo(last.id, anchor: .bottom) } }
        }
      }

      VStack(spacing: 8) {
        if !lastMeta.isEmpty {
          Text(lastMeta).font(.caption2.monospaced()).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        HStack(spacing: 8) {
          TextField("问点什么测试模型…", text: $input, axis: .vertical)
            .lineLimit(1...4)
            .focused($focused)
            .padding(12)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
          Button {
            send()
          } label: {
            Image(systemName: "paperplane.fill").font(.system(size: 16, weight: .semibold))
          }
          .buttonStyle(.glassProminent)
          .disabled(busy || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
      }
      .padding(12)
      .background(.ultraThinMaterial)
    }
    .navigationTitle("聊天测试")
    .scrollContentBackground(.hidden)
      .softScrollEdges()
      .background(alignment: .top) { AppBackground() }
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Button("拉取模型列表") {
            Haptics.tap()
            Task {
              modelList = await AIChat.listModels(config: config.config.ai)
              showModels = !modelList.isEmpty
              if modelList.isEmpty { lastMeta = "未能拉取模型列表" }
            }
          }
          Button("清空对话") {
            Haptics.warning()
            messages = []
            lastMeta = ""
          }
        } label: {
          Image(systemName: "ellipsis.circle")
        }
      }
    }
    .sheet(isPresented: $showModels) {
      NavigationStack {
        List(modelList, id: \.self) { id in
          Button(id) {
            config.config.ai.model = id
            Haptics.success()
            showModels = false
          }
        }
        .navigationTitle("选择模型（\(modelList.count)）")
      }
    }
  }

  private func send() {
    let text: String = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty, !busy else { return }
    Haptics.tap()
    input = ""
    messages.append(Item(role: "user", text: text, meta: ""))
    busy = true

    Task {
      var turns: [AIChat.Turn] = messages
        .filter { $0.meta != "failed" }
        .map { AIChat.Turn(role: $0.role, content: $0.text) }
      if turns.count > 20 { turns = Array(turns.suffix(20)) }
      let result: AIChat.Outcome = await AIChat.send(
        config: config.config.ai, system: config.config.ai.effectiveChatPrompt, turns: turns)
      busy = false
      switch result {
      case .ok(let out):
        Haptics.success()
        messages.append(Item(role: "assistant", text: out.text, meta: [
          out.model,
          out.usage.isEmpty ? nil : out.usage,
          String(format: "%.2fs", out.latency)
        ].compactMap { $0 }.joined(separator: " · ")))
        lastMeta = String(format: "✅ %.2fs · %@", out.latency, out.usage.isEmpty ? out.model : out.usage)
        logs.add("App 内聊天成功 \(String(format: "%.2fs", out.latency))", level: "ok")
      case .failed(let err):
        Haptics.error()
        messages.append(Item(role: "assistant", text: "❌ \(err)", meta: "failed"))
        lastMeta = "❌ \(err)"
        logs.add("App 内聊天失败: \(err)", level: "error")
      }
    }
  }
}
