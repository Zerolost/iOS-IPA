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
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var generation: Task<Void, Never>?
  @State private var modelRequest: Task<Void, Never>?
  private var busy: Bool { generation != nil }
  private var loadingModels: Bool { modelRequest != nil }
  private var canSend: Bool {
    !loadingModels && !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
  @State private var lastMeta: String = ""
  @State private var modelList: [String] = []
  @State private var showModels: Bool = false
  @FocusState private var focused: Bool

  struct Item: Identifiable {
    let id: String = UUID().uuidString
    let role: String
    var text: String
    var meta: String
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
                      .routerFeedback(m.meta)
                  }
                }
                .padding(12)
                .background {
                  RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(m.role == "user"
                          ? Color(red: 0.36, green: 0.60, blue: 1.0).opacity(0.24)
                          : Color.clear)
                }
                .routerSurface(radius: 16)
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
              .routerSurface(radius: 16)
              .transition(.opacity)
            }
          }
          .padding(16)
          .animation(reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.24), value: messages.count)
          .animation(.easeOut(duration: 0.16), value: busy)
        }
        .scrollContentBackground(.hidden)
        .softScrollEdges()
        .onChange(of: messages.count) { _, _ in
          if let last = messages.last {
            withAnimation(reduceMotion ? nil : .snappy) { proxy.scrollTo(last.id, anchor: .bottom) }
          }
        }
      }

      VStack(spacing: 8) {
        if !lastMeta.isEmpty {
          Text(lastMeta).font(.caption.monospaced()).foregroundStyle(.secondary)
            .routerFeedback(lastMeta)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        HStack(spacing: 8) {
          TextField("问点什么测试模型…", text: $input, axis: .vertical)
            .lineLimit(1...4)
            .focused($focused)
            .padding(12)
            .glassEffect(.regular, in: .rect(cornerRadius: 14))
          Button {
            if busy { stopGeneration() } else { send() }
          } label: {
            Image(systemName: busy ? "stop.fill" : "paperplane.fill")
              .font(.body.weight(.semibold))
              .frame(minWidth: 24, minHeight: 24)
          }
          .buttonStyle(.glassProminent)
          .controlSize(.large)
          .disabled(!busy && !canSend)
          .accessibilityLabel(busy ? "停止生成" : "发送消息")
          .routerFeedback(busy)
          .routerFeedback(!busy && !canSend)
        }
      }
      .padding(12)
      .background(.ultraThinMaterial)
      .animation(.easeOut(duration: 0.16), value: lastMeta.isEmpty)
    }
    .navigationTitle("聊天测试")
    .navigationBarTitleDisplayMode(.inline)
    .background { AppBackground() }
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Menu {
          Button("拉取模型列表") { loadModels() }
            .disabled(busy || loadingModels)
          Button("清空对话", role: .destructive) {
            Haptics.warning()
            generation?.cancel()
            generation = nil
            messages = []
            lastMeta = ""
          }
          .disabled(loadingModels || (messages.isEmpty && lastMeta.isEmpty))
        } label: {
          ZStack {
            Image(systemName: "ellipsis.circle").opacity(loadingModels ? 0 : 1)
            if loadingModels { ProgressView().controlSize(.small).transition(.opacity) }
          }
          .animation(.easeOut(duration: 0.16), value: loadingModels)
        }
        .disabled(loadingModels)
        .accessibilityLabel(loadingModels ? "正在拉取模型列表" : "对话操作")
      }
    }
    .onDisappear {
      modelRequest?.cancel()
      modelRequest = nil
      if busy { stopGeneration() }
    }
    .sheet(isPresented: $showModels) {
      NavigationStack {
        List(modelList, id: \.self) { id in
          Button {
            config.config.ai.model = id
            Haptics.success()
            showModels = false
          } label: {
            HStack {
              Text(id)
              Spacer()
              if config.config.ai.model == id { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
          }
          .frame(minHeight: 44)
          .accessibilityAddTraits(config.config.ai.model == id ? .isSelected : [])
        }
        .routerBackdrop()
        .navigationTitle("选择模型")
        .navigationSubtitle("共 \(modelList.count) 个模型")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
          ToolbarItem(placement: .cancellationAction) {
            Button("取消") { showModels = false }
          }
        }
      }
    }
  }

  private func loadModels() {
    guard !busy, !loadingModels else { return }
    Haptics.tap()
    let ai: AIConfig = config.config.ai
    modelRequest = Task {
      let models: [String] = await AIChat.listModels(config: ai)
      guard !Task.isCancelled else { return }
      modelRequest = nil
      guard ai == config.config.ai else { return }
      modelList = models
      showModels = !models.isEmpty
      lastMeta = models.isEmpty ? "未能拉取模型列表" : ""
    }
  }

  private func stopGeneration() {
    generation?.cancel()
    generation = nil
    guard let index = messages.indices.last, messages[index].role == "assistant" else { return }
    if messages[index].text.isEmpty { messages.removeLast() }
    else { messages[index].meta = "已停止" }
    lastMeta = "已停止生成"
  }

  private func send() {
    let text: String = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard canSend, !busy else { return }
    Haptics.tap()
    input = ""
    lastMeta = ""
    messages.append(Item(role: "user", text: text, meta: ""))

    let turns: [AIChat.Turn] = messages.filter { $0.meta != "failed" && $0.meta != "已停止" && !$0.text.isEmpty }
      .map { AIChat.Turn(role: $0.role, content: $0.text) }
    let placeholder: Item = Item(role: "assistant", text: "", meta: "生成中…")
    messages.append(placeholder)
    let buffer: ChatTestStreamBuffer = ChatTestStreamBuffer()
    generation = Task {
      guard !Task.isCancelled else { return }
      let result: AIChat.Outcome = await AIChat.stream(
        config: config.config.ai, system: config.config.ai.effectiveChatPrompt, turns: turns, onDelta: { delta in
          if let value: String = await buffer.append(delta) {
            await MainActor.run {
              guard !Task.isCancelled, let index = messages.indices.last, messages[index].id == placeholder.id else { return }
              messages[index].text = value
            }
          }
        })
      let partial: String = await buffer.value()
      guard !Task.isCancelled, let index = messages.indices.last, messages[index].id == placeholder.id else { return }
      generation = nil
      switch result {
      case .ok(let out):
        Haptics.success()
        messages[index].text = out.text
        messages[index].meta = [out.model, out.usage.isEmpty ? nil : out.usage, String(format: "%.2fs", out.latency)].compactMap { $0 }.joined(separator: " · ")
        lastMeta = String(format: "✅ 流式 %.2fs · %@", out.latency, out.usage.isEmpty ? out.model : out.usage)
        logs.add("App 内流式聊天完成 \(String(format: "%.2fs", out.latency))", level: "ok")
      case .failed(let error):
        Haptics.error()
        messages[index].text = partial.isEmpty ? "❌ \(error)" : partial + "\n\n[连接中断，以上为已收到内容]"
        messages[index].meta = "failed"
        lastMeta = "❌ \(error)"
        logs.add("App 内流式聊天失败：\(error)", level: "error")
      }
    }
  }
}

private actor ChatTestStreamBuffer {
  private var text: String = ""
  private var emitted: Date = .distantPast

  func append(_ delta: String) -> String? {
    text += delta
    guard Date().timeIntervalSince(emitted) >= 0.05 else { return nil }
    emitted = Date()
    return text
  }

  func value() -> String { text }
}
