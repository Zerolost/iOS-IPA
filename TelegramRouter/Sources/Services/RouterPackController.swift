import Foundation
#if canImport(Combine)
import Combine
#endif

private extension RouterPackBindings {
  func allowed(in config: RouterConfig) -> Bool {
    let available: Set<Int64> = Set(config.destinations.filter { $0.enabled && $0.kind == .chat }.map(\.chatId))
    return !channels.isEmpty && Set(channels).isSubset(of: available) && (primaryChat.map { available.contains($0) } ?? true)
  }
}

@MainActor private final class RouterPackAccess {
  var bindings: RouterPackBindings?

  func authorize(_ config: RouterConfig, from origin: Int64?, to target: Int64) throws {
    guard !config.dryRun, let bindings, bindings.allowed(in: config),
          bindings.channels.contains(target) || bindings.primaryChat == target,
          origin.map({ bindings.channels.contains($0) }) ?? true else {
      throw RouterPackDeliveryError.rejected("模拟模式、插件暂停或来源及目标已不在授权范围内")
    }
  }
}

struct RouterPackTelegramTransport: RouterPackTransport {
  let api: TelegramAPI
  let tokenProvider: @MainActor @Sendable (_ origin: Int64?, _ target: Int64) throws -> String

  func fetch(_ url: URL, approvedHosts: Set<String>) async throws -> Data {
    try await RouterPackHTTP.fetch(url, approvedHosts: approvedHosts)
  }

  @MainActor private func checkedToken(from origin: Int64? = nil, to target: Int64) throws -> String {
    try Task.checkCancellation()
    let token: String = try tokenProvider(origin, target)
    let bound: String? = KeychainStore.get("routerPack.boundBotToken")
    guard !token.isEmpty, bound == token else {
      throw RouterPackDeliveryError.rejected("Bot 凭据已改变，请重新预览并确认插件绑定")
    }
    return token
  }

  func sendText(_ text: String, to chatId: Int64) async throws -> [Int] {
    let token: String = try await checkedToken(to: chatId)
    do {
      let result: JSONValue = try await api.sendMessage(token: token, chatId: chatId, thread: .chat, threadId: nil, text: text)
      guard result.objectValue?["chat"]?.objectValue?["id"] == .int(chatId),
            case .int(let id)? = result.objectValue?["message_id"], id > 0, let value: Int = Int(exactly: id) else {
        throw RouterPackDeliveryError.ambiguous("Telegram 未返回有效消息回执")
      }
      return [value]
    } catch let error as RouterPackDeliveryError { throw error }
    catch { throw deliveryError(error) }
  }

  func copyMessages(from chatId: Int64, messageIds: [Int], to targetChatId: Int64) async throws -> [Int] {
    let token: String = try await checkedToken(from: chatId, to: targetChatId)
    let ordered: [Int] = messageIds.sorted()
    guard Set(ordered).count == ordered.count, !ordered.isEmpty, ordered.count <= 100, ordered.allSatisfy({ $0 > 0 }), targetChatId != chatId else {
      throw RouterPackDeliveryError.rejected("频道复制来源或相册 ID 无效")
    }
    do {
      let result: JSONValue
      let receipts: [JSONValue]
      if ordered.count == 1 {
        result = try await api.copyMessage(token: token, fromChatId: chatId, messageId: ordered[0], chatId: targetChatId, thread: .chat, threadId: nil)
        receipts = [result]
      } else {
        result = try await api.call("copyMessages", .object([
          "chat_id": .int(targetChatId), "from_chat_id": .int(chatId),
          "message_ids": .array(ordered.map { .int(Int64($0)) })
        ]), token: token)
        receipts = result.arrayValue ?? []
      }
      let ids: [Int] = receipts.compactMap { value in
        guard value.objectValue?["chat"]?.objectValue?["id"] == .int(targetChatId),
              case .int(let id)? = value.objectValue?["message_id"], id > 0 else { return nil }
        return Int(exactly: id)
      }
      guard receipts.count == ordered.count, ids.count == ordered.count, Set(ids).count == ids.count else {
        throw RouterPackDeliveryError.ambiguous("频道或相册仅获部分复制回执，已暂停，不能自动重发")
      }
      return ids
    } catch let error as RouterPackDeliveryError { throw error }
    catch { throw deliveryError(error) }
  }

  private func deliveryError(_ error: Error) -> RouterPackDeliveryError {
    guard let telegram: TGError = error as? TGError else { return .ambiguous("发送结果未知，需人工复核") }
    if telegram.code == 429 { return .retryable(retryAfter: Double(max(1, telegram.retryAfter ?? 5))) }
    if (400...499).contains(telegram.code) { return .rejected("Telegram 拒绝投递：\(telegram.code)") }
    return .ambiguous("未获得明确发送结果，需人工复核")
  }
}

@MainActor
final class RouterPackController: ObservableObject {
  @Published private(set) var snapshot: RouterPackSnapshot?
  @Published private(set) var errorText: String = ""
  @Published private(set) var busy: Bool = false
  private let config: ConfigStore
  private let api: TelegramAPI
  private let logs: LogStore
  private let runtime: RouterPackRuntime?
  private var task: Task<Void, Never>?
  private var lastLoggedError: String = ""

  private let access: RouterPackAccess = RouterPackAccess()
  private var generation: UUID = UUID()
  private var disabling: Bool = false
  private var ticking: Bool = false

  init(config: ConfigStore, api: TelegramAPI, logs: LogStore, directory: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("RouterPack", isDirectory: true)) {
    self.config = config
    self.api = api
    self.logs = logs
    let transport: RouterPackTelegramTransport = RouterPackTelegramTransport(api: api) { [weak config, access] origin, target in
      guard let config else { throw RouterPackDeliveryError.rejected("配置不可用") }
      try access.authorize(config.config, from: origin, to: target)
      return config.config.botToken
    }
    do {
      runtime = try RouterPackRuntime(directory: directory, transport: transport)
    } catch {
      runtime = nil
      errorText = "插件状态无法读取，未启动：\(error.localizedDescription)"
    }
    Task { await refresh() }
  }

  func parse(_ data: Data) throws -> RouterPackDocument {
    guard let url: URL = Bundle.main.url(forResource: "routerpack-v1.schema", withExtension: "json", subdirectory: "RouterPack")
      ?? Bundle.main.url(forResource: "routerpack-v1.schema", withExtension: "json") else {
      throw RouterPackNetworkError.malformed("安装包缺少 RouterPack Schema，不能导入")
    }
    return try RouterPackImporter.parse(data, schemaData: Data(contentsOf: url))
  }

  func sample() throws -> Data {
    guard let url: URL = Bundle.main.url(forResource: "ai-welfare.trplugin", withExtension: "json", subdirectory: "RouterPack")
      ?? Bundle.main.url(forResource: "ai-welfare.trplugin", withExtension: "json") else {
      throw RouterPackNetworkError.malformed("未找到福利配置样本")
    }
    return try Data(contentsOf: url)
  }

  func start() {
    guard task == nil else { return }
    task = Task { [weak self] in
      while !Task.isCancelled {
        guard let self else { return }
        do { try await self.tick(now: Date()) }
        catch is CancellationError { break }
        catch {
          let message: String = error.localizedDescription
          self.errorText = message
          if self.lastLoggedError != message {
            self.logs.add("RouterPack 暂停或失败：\(message)", level: "warn")
            self.lastLoggedError = message
          }
        }
        await self.refresh()
        do { try await Task.sleep(for: .seconds(2)) } catch { break }
      }
    }
  }

  func tick(now: Date) async throws {
    guard let runtime, !busy, !disabling, !ticking, !config.config.dryRun, !Task.isCancelled,
          snapshot?.enabled == true, let bindings: RouterPackBindings = snapshot?.bindings else { return }
    guard bindings.allowed(in: config.config), !config.config.botToken.isEmpty,
          KeychainStore.get("routerPack.boundBotToken") == config.config.botToken else {
      throw RouterPackNetworkError.denied("Bot 或目标已更改，自动投递已暂停，请重新核验绑定。")
    }
    ticking = true
    access.bindings = bindings
    defer { access.bindings = nil; ticking = false }
    try await runtime.tick(now: now)
  }

  func stop() {
    access.bindings = nil
    task?.cancel()
    task = nil
  }

  func refresh() async {
    guard let runtime else { return }
    let epoch: UUID = generation
    let latest: RouterPackSnapshot = await runtime.snapshot()
    if epoch == generation { snapshot = latest }
  }

  func ingest(_ message: TGMessage) async throws {
    guard let runtime, !config.config.dryRun else { return }
    guard !busy, !disabling else { throw RouterPackNetworkError.denied("正在修改插件，请稍后重试接收") }
    if snapshot == nil { await refresh() }
    guard !busy, !disabling else { throw RouterPackNetworkError.denied("绑定正在改变") }
    guard let bindings: RouterPackBindings = snapshot?.bindings, snapshot?.enabled == true,
          bindings.channels.contains(message.chat.id), bindings.allowed(in: config.config),
          !config.config.botToken.isEmpty, KeychainStore.get("routerPack.boundBotToken") == config.config.botToken else { return }
    let event: RouterPackChannelEvent = RouterPackChannelEvent(
      chatId: message.chat.id, messageIds: [message.messageId], text: message.contentText,
      mediaGroupId: message.mediaGroupId, receivedAt: Date())
    do {
      try await runtime.ingest(event)
    } catch {
      // 摄取校验失败也要把 runtime 已持久化的错误立刻带到 UI；否则调用方只看到抛错，快照仍像成功。
      await refresh()
      throw error
    }
    await refresh()
  }

  func apply(_ document: RouterPackDocument, bindings: RouterPackBindings, activate: Bool, approvedHosts: Set<String>) async throws {
    guard !busy, !disabling, let runtime else { throw RouterPackNetworkError.denied("插件运行时不可用或正在应用") }
    busy = true
    defer { busy = false }
    let token: String = config.config.botToken
    let epoch: UUID = generation
    func validate() throws {
      try Task.checkCancellation()
      guard epoch == generation, !token.isEmpty, config.config.botToken == token,
            bindings.allowed(in: config.config), !activate || !config.config.dryRun else {
        throw RouterPackNetworkError.denied("已暂停、模拟模式下启用或绑定有变，请重新核对 Bot 与目标。")
      }
    }
    try validate()
    _ = try RouterPackRuntimeConfiguration(document: document, bindings: bindings, approvedHosts: approvedHosts)
    let me: JSONValue = try await api.getMe(token: token)
    try validate()
    guard case .int(let botId)? = me.objectValue?["id"], botId > 0, me.objectValue?["is_bot"] == .bool(true),
          token.hasPrefix("\(botId):") else { throw RouterPackNetworkError.denied("无法核实 Bot 身份") }
    let previous: String = KeychainStore.get("routerPack.boundBotToken") ?? ""
    let installed: RouterPackSnapshot = await runtime.snapshot()
    try validate()
    guard installed.document == nil || previous.hasPrefix("\(botId):") else {
      throw RouterPackNetworkError.denied("原 Bot 身份不匹配，不能由其他 Bot 接管历史队列。")
    }
    var chats: Set<Int64> = Set(bindings.channels)
    if let primary: Int64 = bindings.primaryChat { chats.insert(primary) }
    for channel: Int64 in chats.sorted() {
      let chat: JSONValue = try await api.getChat(token: token, chatId: channel)
      try validate()
      guard chat.objectValue?["id"] == .int(channel), case .string(let type)? = chat.objectValue?["type"] else {
        throw RouterPackNetworkError.denied("目标身份核验失败")
      }
      if type != "channel" {
        guard !bindings.channels.contains(channel), ["private", "group", "supergroup"].contains(type) else {
          throw RouterPackNetworkError.denied("福利频道集合只接受实际 Telegram 频道")
        }
        continue
      }
      let member: JSONValue = try await api.getChatMember(token: token, chatId: channel, userId: botId)
      try validate()
      let role: JSONValue? = member.objectValue?["status"]
      guard member.objectValue?["user"]?.objectValue?["id"] == .int(botId),
            role == .string("creator") || role == .string("administrator") && member.objectValue?["can_post_messages"] == .bool(true) else {
        throw RouterPackNetworkError.denied("Bot 必须是所选频道管理员并具有发布消息权限")
      }
    }
    guard !ticking else { throw RouterPackNetworkError.denied("投递尚未结束，请稍后重试。") }
    if previous != token { KeychainStore.set(token, account: "routerPack.boundBotToken") }
    do {
      guard KeychainStore.get("routerPack.boundBotToken") == token else {
        throw RouterPackNetworkError.denied("无法安全保存插件 Bot 绑定，原配置未更改")
      }
      try await runtime.install(document, bindings: bindings, activate: activate, approvedHosts: approvedHosts)
    } catch {
      if previous != token { KeychainStore.set(previous, account: "routerPack.boundBotToken") }
      throw error
    }
    do { try validate() } catch {
      await disable()
      throw error
    }
    errorText = ""
    lastLoggedError = ""
    await refresh()
    logs.add("RouterPack \(document.id) \(activate ? "已启用" : "已保存，保持停用")，未发送测试消息", level: "ok")
  }

  func review(packId: String, action: RouterPackReviewAction) async throws {
    guard !busy, !disabling, let runtime else { throw RouterPackNetworkError.denied("插件忙，请稍后重试。") }
    busy = true
    defer { busy = false }
    let current: RouterPackSnapshot = await runtime.snapshot()
    guard current.document?.id == packId else { throw RouterPackNetworkError.denied("插件已切换，请重新核对。") }
    switch action {
    case .input(let input):
      guard current.reviewInputs.contains(where: { $0.id == input.id && $0.messageIds == input.messageIds }) else {
        throw RouterPackNetworkError.denied("输入已改变，请重新核对。")
      }
      try await runtime.discardInput(input.id)
    case .part(let part, let decision):
      try await runtime.resolveDelivery(part.id, decision: decision)
    }
    await refresh()
  }

  func disable() async {
    guard !disabling else { return }
    disabling = true
    generation = UUID()
    access.bindings = nil
    defer { disabling = false }
    do {
      try await runtime?.disable()
      errorText = ""
    } catch { errorText = error.localizedDescription }
    await refresh()
  }
}

enum RouterPackReviewAction {
  case input(RouterPackInputSnapshot)
  case part(RouterPackDeliverySnapshot, RouterPackReviewDecision)

  static func parseIds(_ text: String) -> [Int]? {
    let fields: [String] = text.replacingOccurrences(of: "，", with: ",").components(separatedBy: ",")
    guard fields.count <= 100 else { return nil }
    let ids: [Int] = fields.compactMap { field in
      let value: String = field.trimmingCharacters(in: .whitespacesAndNewlines)
      guard value.utf8.allSatisfy({ (48...57).contains($0) }), let id: Int = Int(value), id > 0 else { return nil }
      return id
    }
    return ids.count == fields.count && Set(ids).count == ids.count ? ids : nil
  }
}
