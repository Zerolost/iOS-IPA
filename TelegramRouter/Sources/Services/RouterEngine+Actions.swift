import Foundation
import UIKit

// 聊天模式的会话状态（仅内存）
@MainActor
final class ChatSession: ObservableObject {
  @Published var turns: [AIChat.Turn] = []
  @Published var isChatMode: Bool = false
  @Published var isThinking: Bool = false
  @Published var lastError: String = ""

  func reset() {
    turns = []
    lastError = ""
  }
}

@MainActor
extension RouterEngine {
  func isOwner(_ id: Int64, config: RouterConfig) -> Bool {
    config.ownerIds.contains(id)
  }

  func isVerifiedGroupAdmin(_ msg: TGMessage, config: RouterConfig) async -> Bool {
    guard ["group", "supergroup"].contains(msg.chat.type), let from: TGUser = msg.from, from.isBot != true else { return false }
    if config.ownerIds.contains(from.id) { return true }
    guard msg.senderChat == nil else { return false }
    do {
      let result: JSONValue = try await api.getChatMember(token: config.botToken, chatId: msg.chat.id, userId: from.id)
      let status: String = result.objectValue?["status"]?.stringValue ?? ""
      return status == "creator" || status == "administrator"
    } catch { return false }
  }

  func reply(_ text: String, to msg: TGMessage, config: RouterConfig) async {
    let kind: TargetKind = msg.chat.isForum == true
      ? (msg.messageThreadId.map { _ in TargetKind.forumTopic } ?? .general)
      : .chat
    do {
      _ = try await api.sendMessage(
        token: config.botToken, chatId: msg.chat.id, thread: kind,
        threadId: msg.messageThreadId.map(Int64.init), text: text, replyToMessageId: msg.messageId)
    } catch {
      logs.add("回复失败: \(error.localizedDescription)", level: "error")
    }
  }

  func handleMember(_ m: TGChatMemberUpdated, config: RouterConfig) async {
    let chat: TGChat = m.chat
    guard chat.type != "private" else { return }
    if ["administrator", "member", "restricted", "creator"].contains(m.newStatus) {
      var cfg: RouterConfig = config
      if !cfg.destinations.contains(where: { $0.chatId == chat.id && $0.kind == .chat }) {
        let d: Destination = Destination(
          name: chat.title ?? "聊天 \(chat.id)",
          chatId: chat.id,
          chatTitle: chat.title ?? "",
          kind: .chat,
          aliases: [chat.title ?? ""].filter { !$0.isEmpty },
          keywords: []
        )
        cfg.destinations.append(d)
        configStore.config = cfg
        logs.add("自动绑定: \(d.name) (\(chat.id)) · \(m.newStatus)", level: "ok")
      }
    } else if m.newStatus == "left" || m.newStatus == "kicked" {
      logs.add("Bot 已离开 \(chat.title ?? String(chat.id))，相关目标可能失效", level: "warn")
    }
  }

  // 从目标群/话题内的任意消息学习 topic_id 与名称
  func learnFromChatMessage(_ msg: TGMessage, config: RouterConfig) async {
    let chat: TGChat = msg.chat
    guard chat.isForum == true, let tid: Int = msg.messageThreadId else { return }
    var cfg: RouterConfig = config
    var changed: Bool = false
    let name: String? = msg.forumTopicCreated?.name ?? msg.forumTopicEdited?.name
    if let idx: Int = cfg.destinations.firstIndex(where: { $0.chatId == chat.id && $0.kind == .forumTopic && $0.threadId == Int64(tid) }) {
      if let name, !name.isEmpty, cfg.destinations[idx].name != name {
        cfg.destinations[idx].name = name
        changed = true
      }
    } else {
      // Bot 是管理员时能收到群里所有消息：每个带 thread id 的话题都主动收纳
      learnTopics[chat.id, default: [:]][Int64(tid)] = name ?? (msg.forumTopicCreated?.name ?? "话题 \(tid)")
      if topicAutoBind {
        cfg.destinations.append(Destination(
          name: learnTopics[chat.id]?[Int64(tid)] ?? "话题 \(tid)",
          chatId: chat.id, chatTitle: chat.title ?? "",
          kind: .forumTopic, threadId: Int64(tid),
          aliases: [learnTopics[chat.id]?[Int64(tid)] ?? ""].filter { !$0.isEmpty },
          keywords: []))
        changed = true
        logs.add("自动绑定话题: \(learnTopics[chat.id]?[Int64(tid)] ?? "") #\(tid)", level: "ok")
      } else {
        logs.add("记录话题 #\(tid) \(name ?? "")（未自动绑定）", level: "info")
      }
    }
    if changed { configStore.config = cfg }
  }

  func handleForwardBinding(_ origin: TGOrigin, msg: TGMessage, config: RouterConfig) async {
    let chat: TGChat? = origin.chat ?? origin.senderChat
    guard let chat, chat.type != "private" else {
      await reply("无法从这条转发消息识别目标（来源被隐藏或不是频道/群）。请把目标聊天里任意一条消息转发给我，或把我加进目标群/频道设为管理员。", to: msg, config: config)
      return
    }
    var cfg: RouterConfig = config
    let title: String = chat.title ?? chat.username ?? "聊天 \(chat.id)"
    if let idx: Int = cfg.destinations.firstIndex(where: { $0.chatId == chat.id && $0.kind == .chat }) {
      cfg.destinations[idx].chatTitle = title
      if !cfg.destinations[idx].aliases.contains(title) { cfg.destinations[idx].aliases.append(title) }
    } else {
      cfg.destinations.append(Destination(
        name: title, chatId: chat.id, chatTitle: title, kind: .chat,
        aliases: [title], keywords: []))
    }
    configStore.config = cfg
    configStore.saveNow()
    await reply("已绑定目标：\(title)\nchat_id: `\(chat.id)`\n类型: \(chat.type)\n\n现在给我发内容即可精准投递；多话题群请在话题内发 /bind 绑定话题。", to: msg, config: config)
    logs.add("转发绑定: \(title) (\(chat.id))", level: "ok")
  }

  func handleCommand(_ raw: String, msg: TGMessage, config: RouterConfig) async {
    let parts: [Substring] = raw.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
    let addressed: [Substring] = (parts.first ?? "").lowercased().split(separator: "@", maxSplits: 1)
    let cmd: String = addressed.first.map(String.init) ?? ""
    let arg: String = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
    if addressed.count == 2 {
      if botUsername.isEmpty, let me: JSONValue = try? await api.getMe(token: config.botToken) {
        botUsername = me.objectValue?["username"]?.stringValue?.lowercased() ?? ""
      }
      guard !botUsername.isEmpty, addressed[1] == botUsername else { return }
    }
    if msg.chat.type != "private" {
      if await groupAI.handleCommand(raw, message: msg, config: config) { return }
      if cmd == "/start" || cmd == "/help" {
        await reply("群管理员用 /band 绑定本群后，所有成员可用 /ask 提问。/ai on 开启共享上下文与自由回复，/ai off 停用。主动消息默认关闭，由管理员用 /proactive on 开启。群聊管理不会开放全局设置或跨群投递。", to: msg, config: config)
        return
      }
      let groupOnly: Set<String> = ["/bind", "/bindall", "/topics"]
      let explicitOwner: Bool = msg.from.map { config.ownerIds.contains($0.id) } ?? false
      if !explicitOwner {
        guard groupOnly.contains(cmd), await isVerifiedGroupAdmin(msg, config: config) else {
          await reply("这个管理命令仅限 Bot Owner；本群管理员可管理当前群的绑定和 AI。", to: msg, config: config)
          return
        }
      }
    }

    switch cmd {
    case "/start", "/help":
      let owner: String = config.ownerIds.isEmpty ? "未配置（全局管理未开放）" : config.ownerIds.map(String.init).joined(separator: ", ")
      await reply("""
      喜鹊路由 · Telegram 精准转发

      使用方式：
      1. 把目标频道/群聊里任意一条消息转发给我 → 自动绑定
      2. 或把我加进目标群/频道并设为管理员 → 自动绑定
      3. 多话题群：在对应话题里发 /bind 名称 → 绑定该话题
      4. 直接给我发内容 → 自动识别并精准投递

      命令：
      /bind 名称  — 绑定当前聊天/话题
      /bindall    — 一键绑定本群已知的全部话题
      /learn on|off — 群内话题是否自动收录
      /topics 名1, 名2 — 批量创建/对齐话题并绑定
      /topics sync — 用个人账号同步真实话题名（Bot API 做不到）
      /chat       — 进入 AI 聊天测试模式
      /reset      — 清空上下文与记忆
      /compact    — 立即压缩上下文（372k 自动触发）
      /memory     — 查看上下文与分层记忆
      /remember 内容 — 写入长时记忆
      /forget 词  — 清理中/短时记忆
      /targets    — 列出全部目标
      /test 名称  — 测试精准投递到指定目标
      /status     — 运行状态
      /ok         — 确认最近一条待发消息

      Owner: \(owner)
      目标数: \(config.destinations.filter(\.enabled).count)
      """, to: msg, config: config)

    case "/bind":
      await bindCurrent(msg: msg, arg: arg, config: config)

    case "/targets":
      let list: String = config.destinations.isEmpty ? "（暂无目标）" : config.destinations.enumerated().map { i, d in
        "\(i + 1). \(d.enabled ? "✅" : "⏸") \(d.routeLabel)\n   \(d.displayKind) · id=\(d.id.prefix(8))"
      }.joined(separator: "\n")
      await reply("目标列表：\n\n\(list)", to: msg, config: config)

    case "/test":
      let d: Destination? = config.destinations.first(where: { $0.name.localizedCaseInsensitiveContains(arg) || $0.aliases.contains(where: { $0.localizedCaseInsensitiveContains(arg) }) })
        ?? config.destinations.first(where: \.enabled)
      guard let d else { await reply("还没有任何目标，先绑定一个。", to: msg, config: config); return }
      do {
        _ = try await api.sendMessage(token: config.botToken, chatId: d.chatId, thread: d.kind, threadId: d.threadId, text: "✅ 精准投递测试 · \(d.routeLabel)")
        await reply("已发送到：\(d.routeLabel)", to: msg, config: config)
        logs.add("测试投递成功: \(d.routeLabel)", level: "ok")
      } catch {
        await reply("投递失败: \(error.localizedDescription)\n\n检查：bot 是否为频道管理员 / topic_id 是否正确 / General 不要传 1。", to: msg, config: config)
        logs.add("测试投递失败: \(error.localizedDescription)", level: "error")
      }

    case "/status":
      let power: String = lowPowerMode ? "低电量模式（长轮询 50s）" : "正常"
      await reply("""
      运行状态: \(isRunning ? "✅ 运行中" : "⏸ 已停止")
      处理更新: \(processedCount)
      最近更新: \(lastUpdate?.formatted() ?? "无")
      最近错误: \(lastError.isEmpty ? "无" : lastError)
      电源: \(power)
      目标: \(config.destinations.filter(\.enabled).count) / \(config.destinations.count)
      规则: \(config.rules.filter(\.enabled).count)
      AI: \(config.ai.enabled ? "已启用 \(config.ai.model)" : "未启用")
      待确认: \(pending.count)
      """, to: msg, config: config)

    case "/ok":
      guard let item: PendingSend = pending.first else {
        await reply("没有待确认的消息。", to: msg, config: config); return
      }
      guard let d: Destination = configStore.config.destinations.first(where: { $0.id == item.destinationId }) else {
        await reply("确认目标已删除；待发项保留，未自动重发。", to: msg, config: config)
        return
      }
      let sourceIds: [Int] = item.fromMessageIds.isEmpty ? [item.fromMessageId] : Array(Set(item.fromMessageIds)).sorted()
      do {
        let result: JSONValue
        if sourceIds.count == 1 {
          result = try await api.copyMessage(token: config.botToken, fromChatId: item.fromChatId, messageId: sourceIds[0], chatId: d.chatId, thread: d.kind, threadId: d.threadId)
        } else {
          result = try await api.copyMessages(token: config.botToken, fromChatId: item.fromChatId, messageIds: sourceIds, chatId: d.chatId, thread: d.kind, threadId: d.threadId)
        }
        let acknowledged: [Int] = try DeliveryReceiptValidator.messageIDs(from: result, expectedCount: sourceIds.count)
        pending.removeAll { $0.id == item.id }
        await reply("✅ 已确认完整投递到 \(d.routeLabel)（\(acknowledged.count) 条）", to: msg, config: config)
        logs.add("确认投递: \(d.routeLabel) · \(acknowledged.count) 条", level: "ok")
      } catch {
        await reply("未确认完整回执：\(error.localizedDescription)\n待发项已保留，未自动重发。", to: msg, config: config)
        logs.add("确认投递需人工核对: \(error.localizedDescription)", level: "warn")
      }


    case "/chat":
      await toggleChat(arg: arg, msg: msg, config: config)

    case "/bindall":
      await bindAllTopics(msg: msg, config: config)

    case "/topics":
      if arg.lowercased() == "sync" || arg == "同步" {
        await syncTopics(msg: msg, config: config)
      } else {
        await createTopicsFromList(arg: arg, msg: msg, config: config)
      }

    case "/learn", "/autobind":
      await setLearn(arg, msg: msg, config: config)

    case "/update", "/更新":
      await toggleUpdate(arg: arg, msg: msg, config: config)

    case "/watch", "/监听":
      await handleWatch(arg: arg, msg: msg, config: config)

    case "/unwatch":
      await unwatch(arg: arg, msg: msg, config: config)

    case "/reset":
      ChatMemoryStore.shared.clear(chatId: msg.chat.id)
      chat.reset()
      await reply("上下文与分层记忆已清空。", to: msg, config: config)

    case "/compact":
      let report: CompactReport = await ChatMemoryStore.shared.compact(chatId: msg.chat.id)
      await reply("""
      压缩完成
      移除 \(report.removedTurns) 条，保留 \(report.keptTurns) 条
      长时 \(report.long) · 中时 \(report.mid)
      token \(report.beforeTokens) → \(report.afterTokens)
      """, to: msg, config: config)

    case "/memory":
      let s: MemoryStats = ChatMemoryStore.shared.stats(chatId: msg.chat.id)
      await reply("""
      上下文 \(s.turns) 条 · \(s.tokens) tokens
      长时记忆 \(s.long) · 中时 \(s.mid) · 短时 \(s.short)
      自动压缩阈值 \(ChatMemoryStore.compactThreshold) tokens
      """, to: msg, config: config)

    case "/forget":
      guard !arg.isEmpty else {
        await reply("用法：/forget 关键词（只清中/短记忆，长时不删）", to: msg, config: config)
        return
      }
      let n: Int = ChatMemoryStore.shared.forget(chatId: msg.chat.id, keyword: arg)
      await reply("已清理 \(n) 条中/短时记忆。", to: msg, config: config)

    case "/remember":
      guard !arg.isEmpty else {
        await reply("用法：/remember 要永久记住的内容", to: msg, config: config)
        return
      }
      ChatMemoryStore.shared.remember(chatId: msg.chat.id, text: arg)
      await reply("已写入长时记忆（不参与压缩丢弃）。", to: msg, config: config)

    case "/works":
      let list: String = works.works.isEmpty ? "（暂无作品档案）" : works.works.map { w in
        "· \(w.title)\(w.lastVolume.isEmpty ? "" : " · \(w.lastVolume)") · \(w.fileCount) 个文件"
      }.joined(separator: "\n")
      await reply("作品档案 \(works.works.count) 部：\n\(list)", to: msg, config: config)

    default:
      break
    }
  }

  // MARK: - 聊天测试模式

  func toggleChat(arg: String, msg: TGMessage, config: RouterConfig) async {
    let sub: String = arg.lowercased()
    if sub == "off" || sub == "exit" || sub == "退出" {
      chat.isChatMode = false
      chat.reset()
      await reply("已退出聊天模式，恢复正常转发。", to: msg, config: config)
      return
    }
    if sub == "reset" || sub == "清空" {
      chat.reset()
      await reply("对话已清空。继续发消息即可。", to: msg, config: config)
      return
    }
    guard config.ai.enabled else {
      await reply("聊天模式需要先在「设置 → AI 辅助识别」里启用并填好 Base URL / 模型 / API Key。", to: msg, config: config)
      return
    }
    if !config.ai.chatEnabled {
      await reply("聊天模式已在设置里关闭。", to: msg, config: config)
      return
    }
    if sub == "status" || sub == "状态" {
      await reply("聊天模式: \(chat.isChatMode ? "开启" : "关闭")\n模型: \(config.ai.model)\n轮次: \(chat.turns.count)\n端点: \(config.ai.baseURL)", to: msg, config: config)
      return
    }
    chat.isChatMode = true
    chat.reset()
    await reply("""
    💬 已进入聊天模式
    模型: \(config.ai.model)
    直接发消息即可对话；本模式**不会**投递到任何目标，仅用于测试模型可行性。

    /chat reset 清空对话 · /chat off 退出
    """, to: msg, config: config)
    logs.add("进入聊天模式", level: "ok")
  }

  // 人格对话：按行拆成多条消息依次发送（鲸鲸的核心特征）
  func personaReply(text: String, msg: TGMessage, config: RouterConfig) async {
    await chatReply(text: text, msg: msg, config: config)
  }

  // 依次发多条，模拟打字节奏；第一条挂回复
  func sendBubbles(_ lines: [String], to msg: TGMessage, config: RouterConfig) async {
    guard !lines.isEmpty else { return }
    for (i, line) in lines.enumerated() {
      _ = try? await api.sendMessage(
        token: config.botToken, chatId: msg.chat.id, thread: .chat, threadId: nil,
        text: line, replyToMessageId: i == 0 ? msg.messageId : nil)
      if i < lines.count - 1 {
        let delay: Double = Double.random(in: 0.55...1.05)
        try? await Task.sleep(for: .seconds(delay))
      }
    }
  }

  // 文件投递完成的人格化回报（对齐样例的三段式）
  func personaConfirmFile(name: String, destination: Destination, msg: TGMessage, config: RouterConfig) async {
    guard config.ai.enabled, config.ai.personaEnabled else {
      await reply("✅ 已投递到 \(destination.routeLabel)", to: msg, config: config)
      return
    }
    let short: String = String(name.prefix(24))
    let lines: [String] = [
      "咕…这个\(short)应该放在……",
      "找到啦！",
      "已经为你放好了，主人"
    ]
    await sendBubbles(lines, to: msg, config: config)
  }

  // 人格不允许 Markdown
  func stripMarkdown(_ s: String) -> String {
    var t: String = s
    t = t.replacingOccurrences(of: #"```[\s\S]*?```"#, with: "", options: .regularExpression)
    t = t.replacingOccurrences(of: #"^#{1,6}\s*"#, with: "", options: [.regularExpression])
    t = t.replacingOccurrences(of: #"^\s*[-*+]\s+"#, with: "", options: [.regularExpression])
    t = t.replacingOccurrences(of: #"\*\*(.+?)\*\*"#, with: "$1", options: .regularExpression)
    t = t.replacingOccurrences(of: #"\*(.+?)\*"#, with: "$1", options: .regularExpression)
    t = t.replacingOccurrences(of: #"`(.+?)`"#, with: "$1", options: .regularExpression)
    t = t.replacingOccurrences(of: #"^\s*>\s?"#, with: "", options: [.regularExpression])
    return t.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  func chatReply(text: String, msg: TGMessage, config: RouterConfig) async {
    chat.isThinking = true
    defer { chat.isThinking = false }
    let chatId: Int64 = msg.chat.id
    let memory: ChatMemoryStore = ChatMemoryStore.shared
    let trimmed: String = String(text.prefix(8000))
    memory.append(chatId: chatId, role: "user", content: trimmed)
    let settings: GroupAISettings = GroupAISettings()
    let budget: Int = GroupAIModelPolicy.inputBudget(config: config.ai, settings: settings)
    if memory.needsCompact(chatId: chatId, threshold: budget) {
      let report: CompactReport = await memory.compact(chatId: chatId)
      logs.add("私聊上下文压缩：\(report.beforeTokens)→\(report.afterTokens)", level: "ok")
    }
    let recalled: [MemoryItem] = memory.recall(chatId: chatId, query: trimmed, limit: 6)
    var system: String = config.ai.effectiveChatPrompt
    if !recalled.isEmpty {
      system += "\n\n[记忆索引]\n" + recalled.map { "- (\($0.tier.label)期) \($0.text)" }.joined(separator: "\n")
    }
    var turns: [AIChat.Turn] = memory.turns(chatId: chatId, limit: Int.max)
    if let photo: TGPhotoSize = msg.photo?.last, GroupAIModelPolicy.supportsVision(model: config.ai.model) {
      do {
        if let image: String = try await GroupAIImage.dataURL(api: api, token: config.botToken, fileId: photo.fileId, declaredBytes: photo.fileSize), !turns.isEmpty {
          turns[turns.count - 1] = AIChat.Turn(role: "user", content: trimmed.isEmpty ? "请查看这张图片" : trimmed, images: [image])
        }
      } catch { logs.add("图片未能读取，保留文字上下文", level: "warn") }
    }
    chat.turns = Array(turns.suffix(40))
    let sink: PrivateAIStreamingSink = PrivateAIStreamingSink(api: api, token: config.botToken, message: msg, allowed: { [weak self] in
      await MainActor.run { self?.isRunning == true && self?.configStore.config.botToken == config.botToken }
    })
    let result: AIChat.Outcome = await AIChat.stream(config: config.ai, system: system, turns: turns, onDelta: { delta in await sink.append(delta) })
    guard !Task.isCancelled, isRunning else { return }
    switch result {
    case .ok(let out):
      do {
        try await sink.finish()
        memory.append(chatId: chatId, role: "assistant", content: out.text)
        chat.turns.append(AIChat.Turn(role: "assistant", content: out.text))
        chat.lastError = ""
        logs.add("流式聊天完成 · \(out.model) · \(String(format: "%.1fs", out.latency))", level: "ok")
      } catch {
        chat.lastError = "流式发送中断，已发送部分保留"
        logs.add(chat.lastError, level: "error")
      }
    case .failed(let error):
      chat.lastError = error
      logs.add("流式聊天失败：\(error)", level: "error")
      await reply("模型流式回复中断；已收到的部分会保留，不自动重新发送。", to: msg, config: config)
    }
  }

  // MARK: - 话题批量绑定

  // 一键把 Bot 在本群看到过的所有话题一次性写入目标表
  func bindAllTopics(msg: TGMessage, config: RouterConfig) async {
    let chatInfo: TGChat = msg.chat
    guard chatInfo.type != "private" else {
      await reply("请在目标话题群里发送这个命令（Bot 需要是管理员才能看到全部话题消息）。", to: msg, config: config)
      return
    }
    var cfg: RouterConfig = config
    let title: String = chatInfo.title ?? "群 \(chatInfo.id)"
    var added: Int = 0

    // General
    if chatInfo.isForum == true,
       !cfg.destinations.contains(where: { $0.chatId == chatInfo.id && $0.kind == .general }) {
      cfg.destinations.append(Destination(
        name: "General", chatId: chatInfo.id, chatTitle: title, kind: .general,
        aliases: ["General", "综合"], keywords: []))
      added += 1
    }

    // 本次消息可直接确定的话题
    if let tid: Int = msg.messageThreadId {
      learnTopics[chatInfo.id, default: [:]][Int64(tid)] = msg.forumTopicCreated?.name ?? learnTopics[chatInfo.id]?[Int64(tid)] ?? "话题 \(tid)"
    }

    // 缓存里学到的全部话题
    let known: [Int64: String] = learnTopics[chatInfo.id] ?? [:]
    for (tid, name) in known.sorted(by: { $0.key < $1.key }) {
      guard !cfg.destinations.contains(where: { $0.chatId == chatInfo.id && $0.threadId == tid }) else { continue }
      cfg.destinations.append(Destination(
        name: name, chatId: chatInfo.id, chatTitle: title, kind: .forumTopic,
        threadId: tid, aliases: [name], keywords: []))
      added += 1
    }

    configStore.config = cfg
    configStore.saveNow()
    let total: Int = cfg.destinations.filter { $0.chatId == chatInfo.id }.count

    if added == 0 && known.isEmpty && chatInfo.isForum == true {
      await reply("""
      目前只看到了当前这一个话题，Bot API 没有「列出全部话题」的接口，已有话题必须被 Bot 见过才能拿到 id。

      三条可行路径（任选）：
      1) 保持 Bot 管理员 + /learn on（默认开启）：群里每个话题有人发言，Bot 都会自动录入
      2) 在每个话题里各发一条消息，然后发 /bindall → 一次性全部绑定
      3) /topics 科技, 数码, 财经 → 按名称批量创建并直接绑定
      """, to: msg, config: config)
      return
    }

    await reply("""
    已绑定本群话题：新增 \(added) 个，当前共 \(total) 个目标
    记录中：\(known.count) 个话题

    /learn on|off 控制是否自动收录新话题
    """, to: msg, config: config)
    logs.add("批量绑定话题: \(title) +\(added) / 已知 \(known.count)", level: "ok")
  }

  // 开关：群内看到的话题是否自动录入目标表
  func setLearn(_ arg: String, msg: TGMessage, config: RouterConfig) async {
    let v: String = arg.lowercased()
    if v == "on" || v == "开" {
      topicAutoBind = true
    } else if v == "off" || v == "关" {
      topicAutoBind = false
    }
    let chatInfo: TGChat = msg.chat
    let known: Int = learnTopics[chatInfo.id]?.count ?? 0
    await reply("""
    话题自动收录: \(topicAutoBind ? "开启" : "关闭")
    本群已记录话题: \(known) 个
    \(topicAutoBind ? "群里任意话题有消息时会自动加入目标表。" : "只记录不绑定，发 /bindall 再统一写入。")
    """, to: msg, config: config)
  }


  // 按名称清单自动创建/对齐话题并绑定（Bot API 无枚举话题接口，只能主动建）
  func createTopicsFromList(arg: String, msg: TGMessage, config: RouterConfig) async {
    let chatInfo: TGChat = msg.chat
    guard chatInfo.type != "private" else {
      await reply("请在目标话题群里发送这个命令。", to: msg, config: config)
      return
    }
    let names: [String] = arg
      .split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "\n" })
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    guard !names.isEmpty else {
      await reply("用法：/topics 科技, 数码, 财经\n（每个名称会创建或复用同名话题并自动绑定）", to: msg, config: config)
      return
    }
    guard names.count <= 30 else {
      await reply("一次最多 30 个话题。", to: msg, config: config)
      return
    }

    await reply("开始处理 \(names.count) 个话题…", to: msg, config: config)
    var cfg: RouterConfig = config
    let title: String = chatInfo.title ?? "话题群 \(chatInfo.id)"
    var ok: Int = 0
    var reused: Int = 0
    var failed: [String] = []

    for name: String in names {
      // 已绑定的同名话题直接跳过
      if cfg.destinations.contains(where: { $0.chatId == chatInfo.id && $0.kind == .forumTopic && $0.name == name }) {
        reused += 1
        continue
      }
      do {
        let result: JSONValue = try await api.createForumTopic(token: config.botToken, chatId: chatInfo.id, name: name)
        guard let tid: Int64 = result.objectValue?["message_thread_id"]?.intValue else {
          failed.append("\(name): 未返回 topic id")
          continue
        }
        cfg.destinations.append(Destination(
          name: name, chatId: chatInfo.id, chatTitle: title, kind: .forumTopic,
          threadId: tid, aliases: [name], keywords: [name]))
        ok += 1
      } catch let e as TGError {
        // 话题已存在：无法拿到 id，提示在话题内发 /bind
        if e.descriptionText.lowercased().contains("already") || e.descriptionText.lowercased().contains("exist") {
          failed.append("\(name): 话题已存在，请在该话题内发 /bind \(name)")
        } else {
          failed.append("\(name): \(e.descriptionText)")
        }
      } catch {
        failed.append("\(name): \(error.localizedDescription)")
      }
      configStore.config = cfg
    }

    configStore.config = cfg
    configStore.saveNow()
    var lines: [String] = ["✅ 新建并绑定 \(ok) 个话题"]
    if reused > 0 { lines.append("已绑定跳过 \(reused) 个") }
    if !failed.isEmpty { lines.append("需处理：\n" + failed.prefix(10).joined(separator: "\n")) }
    lines.append("当前群共 \(cfg.destinations.filter { $0.chatId == chatInfo.id }.count) 个话题目标")
    await reply(lines.joined(separator: "\n"), to: msg, config: config)
    logs.add("批量建话题: 新建 \(ok) / 复用 \(reused) / 失败 \(failed.count)", level: ok > 0 ? "ok" : "warn")
  }


  func bindCurrent(msg: TGMessage, arg: String, config: RouterConfig) async {
    let chat: TGChat = msg.chat
    guard chat.type != "private" else {
      await reply("请把目标频道/群里的一条消息转发给我，或把我加进目标群/频道设为管理员。私聊无法用 /bind 绑定外部目标。", to: msg, config: config)
      return
    }
    let isTopic: Bool = chat.isForum == true && msg.messageThreadId != nil
    var name: String = arg
    if name.isEmpty, isTopic, let tid: Int = msg.messageThreadId {
      if let cached: String = learnTopics[chat.id]?[Int64(tid)], !cached.isEmpty {
        name = cached
      } else if let account, account.isReady {
        let list: [(id: Int64, name: String)] = await account.forumTopics(chatId: chat.id)
        if let hit = list.first(where: { $0.id == Int64(tid) }) { name = hit.name }
      }
    }
    if name.isEmpty { name = chat.title ?? "聊天 \(chat.id)" }
    let kind: TargetKind = isTopic ? .forumTopic : (msg.isTopicMessage == true ? .general : .chat)
    var cfg: RouterConfig = config
    let d: Destination = Destination(
      name: name, chatId: chat.id, chatTitle: chat.title ?? "", kind: kind,
      threadId: isTopic ? Int64(msg.messageThreadId!) : nil,
      aliases: [name], keywords: [])
    cfg.destinations.removeAll { $0.chatId == chat.id && $0.kind == kind && $0.threadId == d.threadId }
    cfg.destinations.append(d)
    configStore.config = cfg
    configStore.saveNow()
    await reply("已绑定：\(d.routeLabel)\nchat_id: `\(chat.id)`\n\(kind == .forumTopic ? "message_thread_id: `\(d.threadId ?? 0)`" : kind == .general ? "General 话题（发送时省略 thread id）" : "普通聊天")", to: msg, config: config)
    logs.add("手动绑定: \(d.routeLabel)", level: "ok")
  }

  // 用个人账号（TDLib）拉真实话题名；Bot API 无此能力
  func syncTopics(msg: TGMessage, config: RouterConfig) async {
    guard msg.chat.isForum == true else {
      await reply("当前聊天不是论坛群。", to: msg, config: config)
      return
    }
    guard let account, account.isReady else {
      await reply("""
      需要先在「设置 → 个人账号」登录（TDLib）。
      Bot API 不提供话题列表，只有个人账号能读取话题名称。
      """, to: msg, config: config)
      return
    }
    let list: [(id: Int64, name: String)] = await account.forumTopics(chatId: msg.chat.id)
    guard !list.isEmpty else {
      await reply("没有取到话题（可能需要账号是该群成员，或群没有话题）。", to: msg, config: config)
      return
    }
    var cfg: RouterConfig = config
    var added: Int = 0
    var renamed: Int = 0
    for item in list {
      if let idx: Int = cfg.destinations.firstIndex(where: {
        $0.chatId == msg.chat.id && $0.kind == .forumTopic && $0.threadId == item.id
      }) {
        if cfg.destinations[idx].name != item.name {
          cfg.destinations[idx].name = item.name
          cfg.destinations[idx].aliases = Array(Set(cfg.destinations[idx].aliases + [item.name]))
          renamed += 1
        }
      } else {
        cfg.destinations.append(Destination(
          name: item.name, chatId: msg.chat.id, chatTitle: msg.chat.title ?? "",
          kind: .forumTopic, threadId: item.id, aliases: [item.name], keywords: []))
        added += 1
      }
      learnTopics[msg.chat.id, default: [:]][item.id] = item.name
    }
    configStore.config = cfg
    configStore.saveNow()
    let preview: String = list.prefix(20).map { "· \($0.name)  #\($0.id)" }.joined(separator: "\n")
    await reply("""
    已同步话题：新增 \(added)，改名 \(renamed)，共 \(list.count)
    \(preview)
    """, to: msg, config: config)
    logs.add("同步话题: 新增 \(added) 改名 \(renamed)", level: "ok")
  }

  // 核心：识别 → 选目标 → 精准投递
  func route(items: [TGMessage], primary: TGMessage, config: RouterConfig) async {
    let text: String = primary.contentText
    guard !text.isEmpty || primary.hasMedia else { return }
    let enabled: [Destination] = config.destinations.filter(\.enabled)
    guard !enabled.isEmpty else {
      await reply("还没有绑定任何目标。转发一条目标聊天的消息给我，或把我加进群/频道。", to: primary, config: config)
      return
    }

    let local: MessageRouter.Match? = classifier.localMatch(text: text, destinations: enabled, rules: config.rules)
    var decision: RouteDecision? = local.map { RouteDecision(destinationId: $0.destination.id, confidence: min(0.99, 0.6 + $0.score / 1000), reason: $0.reason, source: $0.source) }

    if decision == nil, config.ai.enabled {
      let ai: RouteDecision? = await AIClassifier.classify(text: text, config: config.ai, candidates: classifier.candidates(enabled))
      if let ai, ai.confidence >= config.ai.minConfidence { decision = ai }
      else if let ai { logs.add("AI 置信度不足 (\(String(format: "%.2f", ai.confidence)))：\(ai.reason)", level: "warn") }
    }
    let final: RouteDecision = decision ?? RouteDecision(
      destinationId: classifier.fallback(enabled)?.id,
      confidence: 0.3, reason: "未命中，使用默认目标", source: "兜底")

    guard let id: String = final.destinationId, let d: Destination = enabled.first(where: { $0.id == id }) else {
      logs.add("无可用目标，跳过一条消息", level: "warn")
      await reply("⚠️ 无法判定目标，且没有配置默认目标。消息未投递。", to: primary, config: config)
      return
    }

    if config.dryRun {
      logs.add("[模拟] 将投递到 \(d.routeLabel) · \(final.source) · \(final.reason)", level: "info")
      await reply("[模拟投递] \(d.routeLabel)\n依据: \(final.source) · \(final.reason)", to: primary, config: config)
      return
    }
    if config.requireConfirm {
      pending.insert(PendingSend(
        fromChatId: primary.chat.id, fromMessageId: primary.messageId,
        fromMessageIds: Array(Set(items.map(\.messageId))).sorted(),
        preview: String(text.prefix(80)), destinationId: d.id, reason: final.reason), at: 0)
      await reply("待确认：将投递到 \(d.routeLabel)\n依据: \(final.source) · \(final.reason)\n\n回复 /ok 确认。", to: primary, config: config)
      return
    }
    await deliver(items: items, primary: primary, destination: d, decision: final, config: config)
  }

  func deliver(items: [TGMessage], primary: TGMessage, destination d: Destination, decision: RouteDecision, config: RouterConfig) async {
    beginBackgroundExpiration()
    defer { endBackgroundExpiration() }
    do {
      if items.count > 1, items.allSatisfy({ $0.photo != nil || $0.video != nil }) {
        _ = try await api.sendAlbum(token: config.botToken, items: items, caption: primary.caption, chatId: d.chatId, thread: d.kind, threadId: d.threadId)
      } else {
        _ = try await api.copyMessage(token: config.botToken, fromChatId: primary.chat.id, messageId: primary.messageId, chatId: d.chatId, thread: d.kind, threadId: d.threadId)
      }
      logs.add("✅ \(d.routeLabel) · \(decision.source) · \(decision.reason)", level: "ok")
      await reply("✅ 已投递到 \(d.routeLabel)\n依据: \(decision.source) · \(decision.reason)", to: primary, config: config)
    } catch let e as TGError {
      // 源聊天开启保护内容或 copy 不支持时，改用 file_id 重发
      if let fallback: Bool = await resendByFileId(primary, destination: d, config: config), fallback {
        logs.add("✅ \(d.routeLabel) · copy 失败后重发成功", level: "ok")
        return
      }
      if let migrated: Int64 = e.migrateToChatId {
        var cfg: RouterConfig = config
        for i: Int in cfg.destinations.indices where cfg.destinations[i].chatId == d.chatId {
          cfg.destinations[i].chatId = migrated
        }
        configStore.config = cfg
        logs.add("群已升级为超群，chat_id 更新为 \(migrated)", level: "warn")
      }
      logs.add("❌ 投递失败 \(d.routeLabel): \(e.descriptionText)", level: "error")
      await reply("❌ 投递失败: \(e.descriptionText)", to: primary, config: config)
    } catch {
      logs.add("❌ 投递失败 \(d.routeLabel): \(error.localizedDescription)", level: "error")
      await reply("❌ 投递失败: \(error.localizedDescription)", to: primary, config: config)
    }
  }

  func resendByFileId(_ m: TGMessage, destination d: Destination, config: RouterConfig) async -> Bool? {
    let pair: (String, String)? = {
      if let id: String = m.photo?.last?.fileId { return ("sendPhoto", id) }
      if let id: String = m.document?.fileId { return ("sendDocument", id) }
      if let id: String = m.video?.fileId { return ("sendVideo", id) }
      if let id: String = m.audio?.fileId { return ("sendAudio", id) }
      if let id: String = m.voice?.fileId { return ("sendVoice", id) }
      if let id: String = m.animation?.fileId { return ("sendAnimation", id) }
      if let id: String = m.sticker?.fileId { return ("sendSticker", id) }
      return nil
    }()
    guard let (method, fileId): (String, String) = pair else { return nil }
    let field: String = method.replacingOccurrences(of: "send", with: "").lowercased()
    do {
      _ = try await api.sendByFileId(token: config.botToken, method: method, field: field, fileId: fileId, chatId: d.chatId, thread: d.kind, threadId: d.threadId, caption: m.caption)
      return true
    } catch { return false }
  }

  func beginBackgroundExpiration() {
    guard bgTask == .invalid else { return }
    bgTask = UIApplication.shared.beginBackgroundTask(withName: "tg.deliver") { [weak self] in
      Task { @MainActor in self?.endBackgroundExpiration() }
    }
  }

  func endBackgroundExpiration() {
    guard bgTask != .invalid else { return }
    UIApplication.shared.endBackgroundTask(bgTask)
    bgTask = .invalid
  }
}
