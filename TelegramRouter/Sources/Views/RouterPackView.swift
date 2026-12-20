import SwiftUI
import UniformTypeIdentifiers
import UIKit

@available(iOS 26.0, *)
struct RouterPackView: View {
  @ObservedObject var controller: RouterPackController
  @EnvironmentObject private var config: ConfigStore
  @State private var text: String = ""
  @State private var validatedText: String = ""
  @State private var document: RouterPackDocument?
  @State private var channels: Set<Int64> = []
  @State private var primary: String = ""
  @State private var activate: Bool = false
  @State private var picker: Bool = false
  @State private var confirm: Bool = false
  @State private var status: String = ""
  @State private var applying: Bool = false
  @State private var acknowledgementText: [String: String] = [:]
  @State private var reviewAction: RouterPackReviewAction?
  @State private var reviewPackId: String = ""
  @State private var reviewMessage: String = ""
  @State private var reviewDiscard: Bool = false
  @State private var reviewStatus: String = ""

  private var targets: [Destination] {
    var seen: Set<Int64> = []
    return config.config.destinations.filter { $0.enabled && $0.kind == .chat && seen.insert($0.chatId).inserted }
  }

  private var selectedBindings: RouterPackBindings {
    RouterPackBindings(primaryChat: targets.first(where: { $0.id == primary })?.chatId, channels: channels.sorted())
  }

  private var bindingConsentSummary: String {
    let channelSummary: String = channels.sorted().map { chatId in
      let name: String = targets.first(where: { $0.chatId == chatId })?.name ?? "未命名"
      return "\(name) (\(chatId))"
    }.joined(separator: ", ")
    let primarySummary: String = selectedBindings.primaryChat.map { chatId in
      let name: String = targets.first(where: { $0.chatId == chatId })?.name ?? "未命名"
      return "\(name) (\(chatId))"
    } ?? "不绑定，保留 Surge 原发布者"
    let changed: Bool = controller.snapshot?.document?.id == document?.id
      && controller.snapshot?.bindings.map { $0 != selectedBindings } == true
    let preserved: String = changed && (controller.snapshot?.pendingCount ?? 0) > 0
      ? "\n重新绑定不会改写待投递分片的旧目标；旧目标须重新核验或人工处理，不会自动转发到新目标。"
      : ""
    return "明确授权的频道：\(channelSummary)\n旧主目标：\(primarySummary)\(preserved)"
  }

  private var approvedHosts: Set<String> {
    Set(document?.root["sources"]?.arrayValue?.compactMap { item in
      guard let raw: String = item.objectValue?["url"]?.stringValue else { return nil }
      return URL(string: raw)?.host?.lowercased()
    } ?? [])
  }

  var body: some View {
    ScrollView {
      LazyVStack(spacing: 16) {
        GlassCard {
          SectionHeader(title: "福利与频道投递 · v1", systemImage: "shippingbox.fill")
          Text("纯 JSON 配置，不执行脚本。导入不自动发消息、不修改 webhook，已有投递状态会保留。")
            .font(.caption).foregroundStyle(.secondary)
          if let snapshot: RouterPackSnapshot = controller.snapshot {
            RouterFlow {
              StatusPill(title: snapshot.enabled ? "已启用" : "停用", color: snapshot.enabled ? .green : .gray)
              StatusPill(title: "待投递 \(snapshot.pendingCount)", color: .blue)
              StatusPill(title: "需复核 \(snapshot.pausedCount)", color: snapshot.pausedCount > 0 ? .orange : .gray)
            }
            if let installed: RouterPackDocument = snapshot.document {
              Text("\(installed.id) · v\(installed.version)").font(.caption.monospaced())
            }
            if snapshot.calendarDegraded { Text("节假日日历暂不可用，已降级按周一至周五判断。").font(.caption).foregroundStyle(.orange) }
            if !snapshot.lastError.isEmpty { Text(snapshot.lastError).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
            if snapshot.enabled {
              Button("暂停插件，不清空队列") { Haptics.warning(); Task { await controller.disable() } }
                .buttonStyle(.glass)
            }
          }
          if !controller.errorText.isEmpty {
            Text(controller.errorText).font(.footnote).foregroundStyle(.orange).textSelection(.enabled)
              .routerFeedback(controller.errorText)
          } else if controller.snapshot?.document == nil && !controller.busy {
            Label("尚未应用配置，请选择文件或载入样本。", systemImage: "tray")
              .font(.footnote).foregroundStyle(.secondary)
          }
        }

        if let snapshot: RouterPackSnapshot = controller.snapshot,
           !snapshot.reviewInputs.isEmpty || !(snapshot.deliveries.filter { ["review", "failed"].contains($0.status) }).isEmpty {
          manualReview(snapshot)
        }

        ListRowCard {
          SectionHeader(title: "导入与严格校验", systemImage: "square.and.arrow.down")
          RouterFlow {
            Button("选择配置文件") { Haptics.tap(); picker = true }.buttonStyle(.glass)
            Button("载入福利样本") {
              do {
                text = String(decoding: try controller.sample(), as: UTF8.self)
                preview()
              } catch { status = error.localizedDescription; Haptics.error() }
            }.buttonStyle(.glass)
          }
          .controlSize(.large)
          TextEditor(text: $text)
            .scrollContentBackground(.hidden)
            .accessibilityLabel("插件 JSON 配置")
            .font(.caption.monospaced())
            .frame(minHeight: 180)
            .padding(8)
            .background(.thinMaterial, in: .rect(cornerRadius: 12))
            .onChange(of: text) { _, value in if value != validatedText { document = nil } }
          Button("校验并预览", systemImage: "checkmark.shield") { preview() }
            .buttonStyle(.glassProminent).controlSize(.large)
            .disabled(text.isEmpty).routerFeedback(text.isEmpty)
          if !status.isEmpty {
            Text(status).font(.footnote).foregroundStyle(document == nil ? Color.orange : Color.secondary)
              .textSelection(.enabled).routerFeedback(status)
          }
        }

        if let document: RouterPackDocument = document {
          ListRowCard {
            SectionHeader(title: "应用前预览", systemImage: "checkmark.shield")
            Text("\(document.id) · v\(document.version)").font(.headline)
            ForEach(document.requiredCapabilities, id: \.self) { capability in
              Label(capability, systemImage: "checkmark.circle").font(.caption2.monospaced())
            }
            ForEach(approvedHosts.sorted(), id: \.self) { host in Text("批准的网页来源：\(host)").font(.caption) }
            Text("网页首次只建立基线；绑定频道的新帖原生复制并保留相册。中国工作日 00:00–06:00 静默、06:30 期望汇总；系统挂起时不保证准点，恢复后补发。")
              .font(.caption).foregroundStyle(.secondary)
            Text("Bot 使用设置中的现有凭据。只会读取或发布到以下明确选择的频道；不会扫描并加入全部频道。")
              .font(.caption).foregroundStyle(.secondary)
            if targets.isEmpty { Text("还没有可选目标，请先把 Bot 加入目标频道并设为可发帖的管理员。").font(.caption).foregroundStyle(.orange) }
            Divider()
            Text("已选 \(channels.count) 个频道").font(.subheadline.weight(.semibold).monospacedDigit())
              .routerFeedback(channels.count, numeric: true)
            ForEach(targets) { target in
              let selected: Bool = channels.contains(target.chatId)
              Button {
                Haptics.tap()
                if channels.contains(target.chatId) { channels.remove(target.chatId) } else { channels.insert(target.chatId) }
              } label: {
                HStack {
                  Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                  VStack(alignment: .leading, spacing: 3) {
                    Text(target.name)
                    Text(String(target.chatId)).font(.caption.monospaced()).foregroundStyle(.secondary)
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
            Picker("旧主目标（建议不接管）", selection: $primary) {
              Text("不绑定，保留 Surge 原发布者").tag("")
              ForEach(targets) { target in Text(target.name).tag(target.id) }
            }
            .routerFeedback(primary)
            if !primary.isEmpty {
              Text("接管旧目标前必须先停用 Surge 对该目标的 TG 发布，否则跨 App 没有共享去重，会重复发送。")
                .font(.caption).foregroundStyle(.orange)
            }
            Toggle("应用后启用", isOn: $activate)
            Text("默认停用。启用后会按配置自主发送；首次核验频道身份和发帖权限，不发送测试消息。")
              .font(.caption2).foregroundStyle(.secondary)
            if config.config.dryRun {
              Text("当前处于模拟模式；允许保存停用配置，但不能启用或投递。")
                .font(.caption).foregroundStyle(.orange)
            }
            Button(applying ? "核验中…" : "核验绑定并应用") { confirm = true }
              .buttonStyle(.glassProminent)
              .controlSize(.large)
              .disabled(channels.isEmpty || applying || controller.busy || activate && config.config.dryRun)
              .routerFeedback(applying)
              .routerFeedback(channels.isEmpty)
          }
        }
      }.padding(16)
    }
    .scrollDismissesKeyboard(.interactively)
    .routerBackdrop()
    .navigationTitle("配置插件")
    .navigationBarTitleDisplayMode(.inline)
    .navigationSubtitle("RouterPack v1")
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button("选择配置文件", systemImage: "folder") { Haptics.tap(); picker = true }
      }
    }
    .task {
      await controller.refresh()
      if let bindings: RouterPackBindings = controller.snapshot?.bindings {
        channels = Set(bindings.channels)
        primary = targets.first(where: { $0.chatId == bindings.primaryChat })?.id ?? ""
      }
    }
    .sheet(isPresented: $picker) {
      RouterPackFilePicker { data in
        do {
          let parsed: RouterPackDocument = try controller.parse(data)
          text = String(decoding: data, as: UTF8.self)
          validatedText = text
          document = parsed
          status = "校验通过，请核对来源与目标。"
          Haptics.success()
        } catch { status = error.localizedDescription; document = nil; Haptics.error() }
      } onFailure: { error in status = error; Haptics.error() }
    }
    .confirmationDialog(reviewAction == nil ? "应用这份配置？" : "确认人工复核？", isPresented: $confirm, titleVisibility: .visible) {
      if reviewAction == nil {
        Button(activate ? "核验后启用并允许配置内自动投递" : "核验后保存，保持停用") { apply() }
      } else {
        Button(reviewDiscard ? "确认放弃" : "记录核对后的消息 ID", role: reviewDiscard ? .destructive : nil) { resolveReview() }
          .disabled(controller.busy)
      }
      Button("取消", role: .cancel) { reviewAction = nil }
    } message: {
      if reviewAction == nil {
        Text("来源：\(approvedHosts.sorted().joined(separator: ", "))\n\(bindingConsentSummary)")
      } else {
        Text(reviewMessage)
      }
    }
  }

  @ViewBuilder
  private func manualReview(_ snapshot: RouterPackSnapshot) -> some View {
    ListRowCard {
      SectionHeader(title: "人工复核 · 不自动重发", systemImage: "exclamationmark.bubble")
      Text("只有核对 Telegram 实际频道记录后，才输入该目标本分片的完整消息 ID 并确认回执。不能确认的分片可明确放弃；这两种操作都不会重新发送。孤立输入只能逐条放弃。")
        .font(.caption).foregroundStyle(.secondary)
      if !reviewStatus.isEmpty {
        Text(reviewStatus).font(.footnote).foregroundStyle(.orange).textSelection(.enabled).routerFeedback(reviewStatus)
      }
      ForEach(snapshot.reviewInputs, id: \.id) { input in
        VStack(alignment: .leading, spacing: 8) {
          Text("未能安全组装的输入").font(.subheadline.weight(.semibold))
          Text("事件：\(input.id)").font(.caption.monospaced()).textSelection(.enabled)
          Text("频道消息 ID：\(input.messageIds.map(String.init).joined(separator: ", "))")
            .font(.caption.monospaced()).textSelection(.enabled)
          Text(input.error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
          Button("核对后放弃此输入") {
            prepareReview(packId: snapshot.document?.id ?? "", action: .input(input), title: "确认永久放弃此异常输入？", details: "不会自动重试，也不代表 Telegram 已投递。")
          }
          .buttonStyle(.glass)
          .disabled(controller.busy || snapshot.document == nil)
        }
        .padding(.vertical, 6)
      }
      ForEach(snapshot.deliveries.filter { ["review", "failed"].contains($0.status) }, id: \.id) { delivery in
        VStack(alignment: .leading, spacing: 8) {
          Text("目标 \(delivery.targetChatId) · 分片 \(delivery.part + 1) · \(delivery.status == "review" ? "结果未知" : "明确失败")")
            .font(.subheadline.weight(.semibold))
          Text("事件：\(delivery.eventIds.joined(separator: ", ")) · 尝试 \(delivery.attempts)")
            .font(.caption.monospaced()).textSelection(.enabled)
          if !delivery.error.isEmpty {
            Text(delivery.error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
          }
          TextField("本分片 Telegram 消息 ID，用逗号分隔", text: Binding(
            get: { acknowledgementText[delivery.id] ?? "" },
            set: { acknowledgementText[delivery.id] = $0 }
          ))
          .font(.caption.monospaced())
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .padding(.horizontal, 10)
          .frame(minHeight: 44)
          .background(Color.primary.opacity(0.06), in: .rect(cornerRadius: 12))
          RouterFlow {
            Button("确认已投递并记录回执") {
              guard let ids: [Int] = RouterPackReviewAction.parseIds(acknowledgementText[delivery.id] ?? "") else {
                reviewStatus = "请填写唯一、正整数形式的 Telegram 消息 ID，并用逗号分隔。"
                Haptics.error()
                return
              }
              prepareReview(packId: snapshot.document?.id ?? "", action: .part(delivery, .acknowledge(messageIds: ids)), title: "确认这是 Telegram 的完整回执？", details: "目标 \(delivery.targetChatId)，消息 ID：\(ids.map(String.init).joined(separator: ", "))。此操作登记人工核对结果，不会发送消息。")
            }
            .buttonStyle(.glassProminent)
            .disabled(controller.busy || snapshot.document == nil || RouterPackReviewAction.parseIds(acknowledgementText[delivery.id] ?? "") == nil)
            Button("放弃此分片") {
              prepareReview(packId: snapshot.document?.id ?? "", action: .part(delivery, .discard), title: "确认放弃此投递分片？", details: "不会自动重试，也不代表 Telegram 已投递。")
            }
            .buttonStyle(.glass)
            .disabled(controller.busy || snapshot.document == nil)
          }
        }
        .padding(.vertical, 6)
      }
    }
  }

  private func prepareReview(packId: String, action: RouterPackReviewAction, title: String, details: String) {
    guard !packId.isEmpty, !controller.busy else { return }
    reviewPackId = packId
    reviewAction = action
    reviewDiscard = title.contains("放弃")
    reviewMessage = details
    reviewStatus = ""
    confirm = true
  }

  private func resolveReview() {
    guard let action: RouterPackReviewAction = reviewAction else { return }
    let packId: String = reviewPackId
    confirm = false
    Task {
      do {
        try await controller.review(packId: packId, action: action)
        reviewAction = nil
        reviewStatus = "复核已保存；运行时仍不会自动重发。"
        Haptics.success()
      } catch {
        reviewAction = nil
        reviewStatus = error.localizedDescription
        Haptics.error()
        await controller.refresh()
      }
    }
  }

  private func preview() {
    do {
      document = try controller.parse(Data(text.utf8))
      validatedText = text
      status = "严格字段与语义校验通过；尚未应用。"
      Haptics.success()
    } catch { document = nil; status = error.localizedDescription; Haptics.error() }
  }

  private func apply() {
    guard let document else { return }
    let bindings: RouterPackBindings = selectedBindings
    let approved: Set<String> = approvedHosts
    let shouldActivate: Bool = activate
    applying = true
    Task {
      defer { applying = false }
      do {
        try await controller.apply(document, bindings: bindings, activate: shouldActivate, approvedHosts: approved)
        status = shouldActivate ? "已应用并启用。" : "已保存，保持停用。"
        Haptics.success()
      } catch { status = error.localizedDescription; Haptics.error() }
    }
  }
}

@available(iOS 26.0, *)
private struct RouterPackFilePicker: UIViewControllerRepresentable {
  let onImport: (Data) -> Void
  let onFailure: (String) -> Void
  @Environment(\.dismiss) private var dismiss

  func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

  func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
    let picker: UIDocumentPickerViewController = UIDocumentPickerViewController(forOpeningContentTypes: [.json, .data], asCopy: true)
    picker.delegate = context.coordinator
    picker.allowsMultipleSelection = false
    return picker
  }

  func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

  final class Coordinator: NSObject, UIDocumentPickerDelegate {
    let parent: RouterPackFilePicker
    init(parent: RouterPackFilePicker) { self.parent = parent }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
      defer { parent.dismiss() }
      guard let url: URL = urls.first else { return }
      let access: Bool = url.startAccessingSecurityScopedResource()
      defer { if access { url.stopAccessingSecurityScopedResource() } }
      do {
        let file: FileHandle = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data: Data = try file.read(upToCount: 256 * 1024 + 1) ?? Data()
        guard data.count <= 256 * 1024 else { throw RouterPackNetworkError.denied("配置超过 256 KiB 限制") }
        parent.onImport(data)
      } catch { parent.onFailure(error.localizedDescription) }
    }
  }
}
