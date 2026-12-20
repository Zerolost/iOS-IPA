import Foundation
import UIKit
import SwiftUI
import Combine

@MainActor
final class LogStore: ObservableObject {
  @Published private(set) var entries: [LogEntry] = []
  private let url: URL
  private let limit: Int
  private var persistTask: Task<Void, Never>?
  private var pendingPersist: Bool = false

  init(limit: Int = 300) {
    self.limit = limit
    let dir: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    url = dir.appendingPathComponent("router-log.json")
    if let data: Data = try? Data(contentsOf: url),
       let saved: [LogEntry] = try? JSONDecoder().decode([LogEntry].self, from: data) {
      entries = saved
    }
  }

  func add(_ text: String, level: String = "info") {
    let entry: LogEntry = LogEntry(level: level, text: String(text.prefix(500)))
    entries.insert(entry, at: 0)
    if entries.count > limit { entries = Array(entries.prefix(limit)) }
    schedulePersist()
  }

  func clear() {
    entries = []
    schedulePersist()
  }

  // 防抖 + 后台编码写盘：之前每条日志都在主线程编码 300 条 JSON，是滚动/轮询卡顿主因
  private func schedulePersist() {
    pendingPersist = true
    guard persistTask == nil else { return }
    persistTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(1.2))
      guard let self else { return }
      self.persistTask = nil
      guard self.pendingPersist else { return }
      self.pendingPersist = false
      let snapshot: [LogEntry] = self.entries
      let target: URL = self.url
      Task.detached(priority: .utility) {
        guard let data: Data = try? JSONEncoder().encode(snapshot) else { return }
        do {
          try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
          try? data.write(to: target, options: .atomic)
        }
      }
    }
  }
}

@MainActor
final class RouterEngine: ObservableObject {
  @Published private(set) var isRunning: Bool = false
  @Published private(set) var lastUpdate: Date?
  @Published private(set) var lastError: String = ""
  @Published private(set) var processedCount: Int = 0
  @Published var pending: [PendingSend] = []

  let configStore: ConfigStore
  let logs: LogStore
  let chat: ChatSession = ChatSession()
  // 话题学习缓存：chatId -> (threadId -> 名称)，Bot 在群里看到过的话题都会记下
  var learnTopics: [Int64: [Int64: String]] = [:]
  // 学到的话题是否直接写入目标表
  var topicAutoBind: Bool = true
  let api: TelegramAPI = TelegramAPI()
  lazy var workflowLibrary: RouterWorkflowLibrary? = {
    do {
      let documents: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      let directory: URL = documents.appendingPathComponent("RouterWorkflows", isDirectory: true)
      let schema: Data = try RouterWorkflowPack.resource("routerpack-v2.schema")
      return try RouterWorkflowLibrary(directory: directory, schemaData: schema)
    } catch {
      logs.add("工作流插件库加载失败；原始文件未覆盖：\(error.localizedDescription)", level: "error")
      return nil
    }
  }()
  lazy var groupAI: GroupAIService = GroupAIService(api: api, logs: logs, workflowLibrary: workflowLibrary)
  lazy var routerPack: RouterPackController = RouterPackController(config: configStore, api: api, logs: logs)
  var botUsername: String = ""
  let classifier: MessageRouter = MessageRouter()
  private var pollTask: Task<Void, Never>?
  private var seen: Set<Int> = []
  private var offset: Int64?
  private var albumBuffer: [String: [TGMessage]] = [:]
  private var albumTasks: [String: Task<Void, Never>] = [:]
  let keepAlive: KeepAliveService = KeepAliveService()
  var bgTask: UIBackgroundTaskIdentifier = .invalid

  // 压缩包 / 介绍配对 / 连载
  lazy var works: WorkStore = WorkStore()
  lazy var archives: ArchiveService = ArchiveService(api: api, configStore: configStore)
  lazy var planner: BundlePlanner = BundlePlanner(configStore: configStore, works: works, archives: archives)
  let watcher: ChannelWatcher = ChannelWatcher()
  // 监听频道的轮询
  var watchTask: Task<Void, Never>?
  var watchSeen: Set<String> = []
  private var watchWatch: Int = 0

  // 等待密码的压缩包：chatId -> (fileId, fileName, destinationId)
  var pendingPassword: [Int64: PendingArchive] = [:]
  // 连载模式：chatId -> 是否处于「等待更新」状态
  var updateModeChats: Set<Int64> = []

  struct PendingArchive {
    let fileId: String
    let fileName: String
    let destinationId: String
  }

  private static let offsetKey: String = "tg.router.offset"
  private static let seenKey: String = "tg.router.seen"

  /// MTProto 个人账号通道（可空，Bot 通道始终保留）
  var account: MTProtoAccount?
  var sender: MTProtoSender?

  init(configStore: ConfigStore, logs: LogStore, account: MTProtoAccount? = nil) {
    self.configStore = configStore
    self.logs = logs
    self.account = account
    if let account {
      self.sender = MTProtoSender(account: account, configStore: configStore)
    }
    offset = UserDefaults.standard.object(forKey: Self.offsetKey) as? Int64
      ?? (UserDefaults.standard.object(forKey: Self.offsetKey) as? NSNumber)?.int64Value
    seen = Set(UserDefaults.standard.array(forKey: Self.seenKey) as? [Int] ?? [])
  }

  func start() {
    guard !configStore.config.botToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      lastError = "请先填写 Bot Token"
      return
    }
    guard !isRunning else { return }
    isRunning = true
    lastError = ""
    keepAlive.start()
    startWatchLoop()
    groupAI.start(config: { [weak self] in self?.configStore.config ?? .empty })
    routerPack.start()
    logs.add("引擎启动 · 长轮询开始", level: "ok")
    pollTask = Task { [weak self] in await self?.pollLoop() }
    Task { [weak self] in
      guard let self else { return }
      do {
        let me: JSONValue = try await api.getMe(token: configStore.config.botToken)
        botUsername = me.objectValue?["username"]?.stringValue?.lowercased() ?? ""
        try await api.setMyCommands(token: configStore.config.botToken)
        logs.add("Bot 已连接，命令菜单已同步", level: "ok")
      } catch {
        lastError = error.localizedDescription
        logs.add("连接失败: \(error.localizedDescription)", level: "error")
      }
    }
  }

  func stop() {
    isRunning = false
    pollTask?.cancel()
    pollTask = nil
    stopWatchLoop()
    for task: Task<Void, Never> in albumTasks.values { task.cancel() }
    albumTasks.removeAll()
    albumBuffer.removeAll()
    groupAI.stop()
    routerPack.stop()
    keepAlive.stop()
    configStore.saveNow()
    logs.add("引擎已停止", level: "warn")
  }

  var lowPowerMode: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }

  private func pollLoop() async {
    var backoff: Double = 1
    let allowed: [String] = ["message", "edited_message", "channel_post", "edited_channel_post", "my_chat_member", "chat_member"]
    while isRunning, !Task.isCancelled {
      let cfg: RouterConfig = configStore.config
      let timeout: Int = lowPowerMode ? 50 : max(10, min(50, cfg.pollingTimeout))
      let limit: Int = lowPowerMode ? 30 : 100
      do {
        let updates: [TGUpdate] = try await api.getUpdates(
          token: cfg.botToken, offset: offset, limit: limit, timeout: timeout, allowed: allowed)
        backoff = 1
        if !updates.isEmpty {
          // 一批只发布一次，避免每条更新都触发整页重绘
          var handled: Int = 0
          for u: TGUpdate in updates.sorted(by: { $0.updateId < $1.updateId }) {
            guard !seen.contains(u.updateId) else {
              advance(u.updateId)
              continue
            }
            try Task.checkCancellation()
            try await handle(u, config: configStore.config)
            seen.insert(u.updateId)
            advance(u.updateId)
            handled += 1
          }
          lastUpdate = Date()
          if handled > 0 { processedCount += handled }
          persistState()
        }
      } catch is CancellationError {
        break
      } catch let e as TGError {
        if e.code == 429 {
          let wait: Int = max(1, e.retryAfter ?? 5)
          logs.add("限流，等待 \(wait)s", level: "warn")
          try? await Task.sleep(for: .seconds(Double(wait)))
        } else if e.code == 401 || e.code == 404 {
          lastError = e.localizedDescription
          logs.add("Token 无效，已停止轮询: \(e.descriptionText)", level: "error")
          isRunning = false
          break
        } else {
          lastError = e.localizedDescription
          logs.add("轮询错误: \(e.descriptionText) · \(backoff)s 后重试", level: "error")
          try? await Task.sleep(for: .seconds(backoff))
          backoff = min(backoff * 2, 60)
        }
      } catch {
        let message: String = error.localizedDescription
        lastError = message
        logs.add("轮询错误: \(message) · \(backoff)s 后重试", level: "error")
        try? await Task.sleep(for: .seconds(backoff))
        backoff = min(backoff * 2, 60)
      }
    }
    isRunning = false
  }

  private func advance(_ updateId: Int) {
    let next: Int64 = Int64(updateId) + 1
    offset = max(offset ?? 0, next)
  }

  private func persistState() {
    if let offset { UserDefaults.standard.set(offset, forKey: Self.offsetKey) }
    UserDefaults.standard.set(Array(seen.suffix(2000)), forKey: Self.seenKey)
  }

  private func handle(_ update: TGUpdate, config: RouterConfig) async throws {
    if let m: TGChatMemberUpdated = update.myChatMember ?? update.chatMember {
      await handleMember(m, config: config)
      return
    }
    if let post: TGMessage = update.channelPost {
      do {
        try await routerPack.ingest(post)
      } catch let error as RouterPackRuntimeError {
        // 非法频道输入已由 runtime 持久化到快照；隔离这个不可重试更新，避免同一 Telegram offset 无限退避。
        if case .invalid = error {
          let message: String = error.localizedDescription
          lastError = message
          logs.add("频道更新已隔离（未投递，update_id 可继续确认）: \(message)", level: "error")
          return
        }
        throw error
      }
      return
    }
    guard update.editedChannelPost == nil,
          let msg: TGMessage = update.message ?? update.editedMessage else { return }

    if msg.chat.type != "private" {
      guard ["group", "supergroup"].contains(msg.chat.type) else { return }
      await learnFromChatMessage(msg, config: config)
      guard msg.from?.isBot != true else { return }
      let commandText: String = msg.contentText.trimmingCharacters(in: .whitespacesAndNewlines)
      if commandText.hasPrefix("/") {
        await handleCommand(commandText, msg: msg, config: config)
      } else if update.editedMessage == nil {
        try await groupAI.receive(msg, config: config)
      }
      return
    }

    guard let from: TGUser = msg.from, isOwner(from.id, config: config) else {
      if let text: String = msg.text, text.hasPrefix("/start") {
        await reply("全局私聊管理仅限已配置的 Owner。你的用户 ID：\(msg.from?.id ?? 0)。\n群内使用请由管理员发送 /band 绑定。", to: msg, config: config)
      }
      return
    }

    if let text: String = msg.text, text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/") {
      await handleCommand(text, msg: msg, config: config)
      return
    }
    // 等待密码：下一条文本即作为压缩包密码
    if let pending: PendingArchive = pendingPassword[msg.chat.id] {
      pendingPassword[msg.chat.id] = nil
      if let text: String = msg.text, !text.hasPrefix("/") {
        await handleArchiveWithPassword(pending, password: text.trimmingCharacters(in: .whitespacesAndNewlines), msg: msg, config: config)
        return
      }
      if !msg.hasMedia {
        await reply("已取消：未提供密码，压缩包未处理。", to: msg, config: config)
      }
    }
    if let origin: TGOrigin = msg.forwardOrigin {
      await handleForwardBinding(origin, msg: msg, config: config)
      return
    }

    // 聊天测试模式：只对话，不投递
    if chat.isChatMode, let text: String = msg.text, !text.isEmpty {
      await chatReply(text: text, msg: msg, config: config)
      return
    }
    if chat.isChatMode, msg.hasMedia {
      await chatReply(text: msg.caption ?? "[用户发送了媒体，聊天模式只处理文字]", msg: msg, config: config)
      return
    }

    // 有文件：走压缩包/电子书流水线（介绍在前，文件在后）
    if incomingFile(msg) != nil {
      await handleFileMessage(msg: msg, config: config)
      return
    }

    // 纯文字：可能是作品介绍，先缓冲等文件
    if let text: String = msg.text, !text.isEmpty {
      await bufferIntro(text: text, msg: msg, config: config)
      // 私聊里既是「介绍」也是「聊天」：人格开启时直接当对话回
      if config.ai.enabled && config.ai.personaEnabled {
        await personaReply(text: text, msg: msg, config: config)
      }
    }

    // 相册去抖后合并投递
    if let gid: String = msg.mediaGroupId {
      albumBuffer[gid, default: []].append(msg)
      albumTasks[gid]?.cancel()
      let debounce: Int = config.albumDebounceMs
      albumTasks[gid] = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(debounce))
        guard let self, !Task.isCancelled else { return }
        let items: [TGMessage] = albumBuffer.removeValue(forKey: gid) ?? []
        albumTasks.removeValue(forKey: gid)
        guard let first: TGMessage = items.first else { return }
        await self.route(items: items, primary: first, config: config)
      }
      return
    }
    await route(items: [msg], primary: msg, config: config)
  }
}
