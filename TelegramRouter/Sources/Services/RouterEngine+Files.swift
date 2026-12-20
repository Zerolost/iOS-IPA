import Foundation
import UIKit

// MARK: - 文件 / 压缩包 / 连载更新 流水线

@MainActor
extension RouterEngine {

  /// 私有消息里的文件（文档/压缩包/电子书）
  func incomingFile(_ msg: TGMessage) -> (fileId: String, name: String, size: Int)? {
    if let d: TGDocument = msg.document {
      return (d.fileId, d.fileName ?? "file", d.fileSize ?? 0)
    }
    if let v: TGVideo = msg.video {
      return (v.fileId, v.fileName ?? "video.mp4", 0)
    }
    if let a: TGAudio = msg.audio {
      return (a.fileId, a.fileName ?? "audio", 0)
    }
    return nil
  }

  /// 文件类消息主入口
  func handleFileMessage(msg: TGMessage, config: RouterConfig) async {
    guard let file: (fileId: String, name: String, size: Int) = incomingFile(msg) else { return }

    let isArchive: Bool = ContentCleaner.isArchive(file.name)
    guard let filePlan: FileDeliveryPolicy.Plan = FileDeliveryPolicy.plan(
      fileName: file.name, caption: msg.caption, config: config, classifier: classifier) else {
      await reply("还没有绑定任何目标，先转发一条目标聊天消息或把 Bot 加进群。", to: msg, config: config)
      return
    }
    let dest: Destination = filePlan.destination
    switch filePlan.mode {
    case .dryRun:
      logs.add("[模拟] 文件将投递到 \(dest.routeLabel) · \(filePlan.decision.source) · \(filePlan.decision.reason)", level: "info")
      await reply("[模拟投递] \(dest.routeLabel)\n依据: \(filePlan.decision.source) · \(filePlan.decision.reason)", to: msg, config: config)
      return
    case .requireConfirmation:
      pending.insert(PendingSend(
        fromChatId: msg.chat.id, fromMessageId: msg.messageId,
        fromMessageIds: [msg.messageId],
        preview: String((msg.caption ?? file.name).prefix(80)), destinationId: dest.id,
        reason: "文件 · \(filePlan.decision.reason)"), at: 0)
      await reply("待确认：文件将投递到 \(dest.routeLabel)\n依据: \(filePlan.decision.source) · \(filePlan.decision.reason)\n\n回复 /ok 确认。", to: msg, config: config)
      return
    case .send:
      break
    }

    if isArchive, config.archive.enabled {
      let sizeLimit: Int = 20 * 1024 * 1024
      if file.size > sizeLimit {
        await reply("压缩包 \(file.size / 1024 / 1024)MB 超过 Bot API 下载上限 20MB，请换小一点的包或分卷。", to: msg, config: config)
        return
      }
      await reply("收到压缩包 \(file.name)，正在下载并尝试解压…", to: msg, config: config)
      do {
        let local: URL = try await archives.download(fileId: file.fileId, token: config.botToken, fileName: file.name)
        do {
          let prepared: BundlePlanner.PreparedArchive = try planner.prepareArchive(fileURL: local, fileName: file.name, extraPassword: nil)
          await deliverArchive(prepared, originalName: file.name, msg: msg, destination: dest, config: config)
        } catch let e as ArchiveService.ArchiveError {
          switch e {
          case .needPassword, .wrongPassword:
            pendingPassword[msg.chat.id] = PendingArchive(fileId: file.fileId, fileName: file.name, destinationId: dest.id)
            await reply("""
            这个压缩包有密码 🔒

            请直接把密码发给我（下一条消息即可），我会立刻解开并按「介绍 → 文件」的顺序投递。

            也可以在「设置 → 压缩包」里存成预设密码，以后自动使用。
            """, to: msg, config: config)
            logs.add("压缩包需要密码: \(file.name)", level: "warn")
          default:
            await reply("❌ \(e.message)", to: msg, config: config)
            logs.add("压缩包处理失败: \(e.message)", level: "error")
          }
        }
      } catch {
        await reply("下载失败: \(error.localizedDescription)", to: msg, config: config)
      }
      return
    }

    await deliverPlainFile(file, msg: msg, destination: dest, config: config)
  }

  func handleArchiveWithPassword(_ pending: PendingArchive, password: String, msg: TGMessage, config: RouterConfig) async {
    guard let dest: Destination = config.destinations.first(where: { $0.id == pending.destinationId })
      ?? config.destinations.first(where: \.enabled) else { return }
    await reply("收到密码，正在解压…", to: msg, config: config)
    do {
      let local: URL = try await archives.download(fileId: pending.fileId, token: config.botToken, fileName: pending.fileName)
      let prepared: BundlePlanner.PreparedArchive = try planner.prepareArchive(fileURL: local, fileName: pending.fileName, extraPassword: password)
      if !config.archive.presetPasswords.contains(password) {
        var cfg: RouterConfig = config
        cfg.archive.presetPasswords.append(password)
        configStore.config = cfg
        logs.add("已记住压缩包密码（预设）", level: "ok")
      }
      await deliverArchive(prepared, originalName: pending.fileName, msg: msg, destination: dest, config: config)
    } catch let e as ArchiveService.ArchiveError {
      await reply("❌ \(e.message)", to: msg, config: config)
      logs.add("密码解压失败: \(e.message)", level: "error")
    } catch {
      await reply("❌ \(error.localizedDescription)", to: msg, config: config)
    }
  }

  // 解压成功：介绍在前 → 文件在后
  func deliverArchive(_ prepared: BundlePlanner.PreparedArchive, originalName: String, msg: TGMessage, destination dest: Destination, config: RouterConfig) async {
    let archiveBase: String = (originalName as NSString).deletingPathExtension
    let intro: BundlePlanner.PendingIntro? = planner.takeIntro(chatId: msg.chat.id)
    let plan: BundlePlanner.Plan = planner.plan(
      workTitle: intro?.title ?? archiveBase, volume: "", fileName: archiveBase, intro: intro)

    var introMessageId: Int = 0
    let header: String = buildHeader(plan: plan, extra: "📦 \(originalName) · \(prepared.files.count) 个文件\(prepared.password != nil ? " · 已解密" : "")")
    if !header.isEmpty {
      introMessageId = await sendIntro(header, destination: dest, config: config, msg: msg)
    }

    do {
      let baseName: String = plan.title.isEmpty ? archiveBase : plan.title
      let bundleFile: DeliveryBundle.BundleFile = try planner.repackIfNeeded(prepared.files, baseName: baseName)
      try await upload(file: bundleFile, caption: plan.volume, destination: dest, config: config, msg: msg)
      planner.remember(title: plan.title, volume: plan.volume, destinationId: dest.id, chatId: dest.chatId,
                       introMessageId: introMessageId > 0 ? introMessageId : nil)
      await personaConfirmFile(name: bundleFile.name, destination: dest, msg: msg, config: config)
      logs.add("压缩包投递完成 \(prepared.files.count) 文件 · 密码\(prepared.password == nil ? "无" : "有")", level: "ok")
    } catch {
      await reply("❌ 打包/发送失败: \(error.localizedDescription)", to: msg, config: config)
    }
  }

  /// 双通道选择：个人账号可用则优先（能力更强），失败回落 Bot
  func shouldUseMTProto(_ config: RouterConfig) -> Bool {
    config.mtproto.enabled && (sender?.available ?? false)
  }

  func deliverPlainFile(_ file: (fileId: String, name: String, size: Int), msg: TGMessage, destination dest: Destination, config: RouterConfig) async {
    let intro: BundlePlanner.PendingIntro? = planner.takeIntro(chatId: msg.chat.id)
    let plan: BundlePlanner.Plan = planner.plan(workTitle: intro?.title ?? "", volume: "", fileName: file.name, intro: intro)

    var introMessageId: Int = 0
    let header: String = buildHeader(plan: plan, extra: nil)

    do {
      // 介绍只在这里选择一个通道发送一次；此前入口先发 Bot，随后又按通道再发一遍。
      if !header.isEmpty {
        if shouldUseMTProto(config), let sender {
          try await sender.sendText(header, to: dest)
        } else {
          introMessageId = await sendIntro(header, destination: dest, config: config, msg: msg)
        }
      }

      _ = try await api.sendByFileId(
        token: config.botToken, method: "sendDocument", field: "document", fileId: file.fileId,
        chatId: dest.chatId, thread: dest.kind, threadId: dest.threadId, caption: plan.volume)
      planner.remember(title: plan.title, volume: plan.volume, destinationId: dest.id, chatId: dest.chatId,
                       introMessageId: introMessageId > 0 ? introMessageId : nil)
      await personaConfirmFile(name: file.name, destination: dest, msg: msg, config: config)
      logs.add("文件投递: \(file.name) → \(dest.routeLabel)", level: "ok")
    } catch {
      await reply("❌ 发送失败: \(error.localizedDescription)", to: msg, config: config)
      logs.add("文件发送失败: \(error.localizedDescription)", level: "error")
    }
  }

  func buildHeader(plan: BundlePlanner.Plan, extra: String?) -> String {
    var parts: [String] = []
    if plan.isUpdate {
      parts.append(plan.introText.isEmpty ? "📚 \(plan.title) 已更新" : plan.introText)
    } else if !plan.introText.isEmpty {
      parts.append(plan.introText)
    }
    if let extra { parts.append(extra) }
    return parts.joined(separator: "\n\n")
  }

  func sendIntro(_ text: String, destination dest: Destination, config: RouterConfig, msg: TGMessage) async -> Int {
    let cleaned: ContentCleaner.CleanResult = ContentCleaner.clean(text, filter: config.filters)
    var body: String = cleaned.text
    if body.isEmpty { return 0 }
    if body.count > 4000 { body = String(body.prefix(4000)) + "\n…（已截断）" }
    do {
      let r: JSONValue = try await api.sendMessage(
        token: config.botToken, chatId: dest.chatId, thread: dest.kind, threadId: dest.threadId, text: body)
      return Int(r.objectValue?["message_id"]?.intValue ?? 0)
    } catch {
      logs.add("介绍发送失败: \(error.localizedDescription)", level: "error")
      return 0
    }
  }

  func upload(file: DeliveryBundle.BundleFile, caption: String?, destination dest: Destination, config: RouterConfig, msg: TGMessage) async throws {
    let limit: Int = 50 * 1024 * 1024
    let size: Int = file.size > 0 ? file.size : ((try? file.path.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
    guard size <= limit else {
      throw ArchiveService.ArchiveError.tooLarge("文件 \(size / 1024 / 1024)MB 超过 Bot API 上传上限 50MB")
    }
    _ = try await api.sendDocumentFile(
      token: config.botToken, fileURL: file.path, fileName: file.name,
      chatId: dest.chatId, thread: dest.kind, threadId: dest.threadId,
      caption: (caption?.isEmpty ?? true) ? nil : caption)
  }

  /// 纯文字介绍：缓冲等待后续文件
  func bufferIntro(text: String, msg: TGMessage, config: RouterConfig) async {
    guard config.archive.pairIntroWithFiles else { return }
    guard text.count >= 40 else { return }
    let cleaned: ContentCleaner.CleanResult = ContentCleaner.clean(text, filter: config.filters)
    guard !cleaned.isPromo, !cleaned.text.isEmpty else { return }

    let firstLine: String = cleaned.text.components(separatedBy: .newlines).first ?? ""
    let title: String = ContentCleaner.parseFileName(firstLine).workTitle
    planner.holdIntro(text: cleaned.text, title: title, destinationId: nil, msg: msg)
    if !(config.ai.enabled && config.ai.personaEnabled) {
      await reply("已记下介绍「\(title.prefix(20))」，把文件发给我，我会按「介绍 → 文件」一起投递。（\(config.archive.introWaitSeconds) 秒内有效）", to: msg, config: config)
    }
  }
}
