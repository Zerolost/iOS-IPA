import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

actor TelegramAPI {
  private let session: URLSession
  private let decoder: JSONDecoder = JSONDecoder()
  private let encoder: JSONEncoder = JSONEncoder()

  init(session injected: URLSession? = nil) {
    let cfg: URLSessionConfiguration = .default
    #if !os(Linux)
    cfg.waitsForConnectivity = true
    #endif
    cfg.timeoutIntervalForRequest = 75
    cfg.timeoutIntervalForResource = 120
    cfg.allowsCellularAccess = true
    cfg.httpMaximumConnectionsPerHost = 2
    cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
    cfg.urlCache = nil
    session = injected ?? URLSession(configuration: cfg)
  }

  struct Envelope: Decodable {
    let ok: Bool
    let result: JSONValue?
    let errorCode: Int?
    let descriptionText: String?
    let parameters: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
      case ok, result
      case errorCode = "error_code"
      case descriptionText = "description"
      case parameters
    }
  }

  // 所有参数用 JSON body，可选字段一律不传 null
  func call(_ method: String, _ params: JSONValue, token: String, readTimeout: TimeInterval? = nil) async throws -> JSONValue {
    guard !token.isEmpty,
          let url: URL = URL(string: "https://api.telegram.org/bot\(token)/\(method)") else {
      throw TGError(code: -1, descriptionText: "Bot Token 未配置", retryAfter: nil, migrateToChatId: nil)
    }
    var req: URLRequest = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try encoder.encode(params)
    if let readTimeout { req.timeoutInterval = readTimeout }

    let data: Data
    do {
      (data, _) = try await session.data(for: req)
    } catch {
      throw TGError(code: -100, descriptionText: "网络错误: \(error.localizedDescription)", retryAfter: nil, migrateToChatId: nil)
    }

    guard let env: Envelope = try? decoder.decode(Envelope.self, from: data) else {
      let raw: String = String(data: data.prefix(400), encoding: .utf8) ?? ""
      throw TGError(code: -2, descriptionText: "响应无法解析: \(raw)", retryAfter: nil, migrateToChatId: nil)
    }
    guard env.ok else {
      let p: [String: JSONValue]? = env.parameters
      throw TGError(
        code: env.errorCode ?? -3,
        descriptionText: env.descriptionText ?? "未知错误",
        retryAfter: p?["retry_after"]?.intValue.map(Int.init),
        migrateToChatId: p?["migrate_to_chat_id"]?.intValue
      )
    }
    return env.result ?? .null
  }

  func getUpdates(token: String, offset: Int64?, limit: Int, timeout: Int, allowed: [String]) async throws -> [TGUpdate] {
    let params: JSONValue = .obj([
      ("offset", offset.map { .int($0) }),
      ("limit", .int(Int64(limit))),
      ("timeout", .int(Int64(timeout))),
      ("allowed_updates", .array(allowed.map { .string($0) }))
    ])
    let result: JSONValue = try await call("getUpdates", params, token: token, readTimeout: Double(timeout) + 20)
    guard let arr: [JSONValue] = result.arrayValue else {
      throw TGError(code: -2, descriptionText: "getUpdates 响应的 result 不是数组，未确认任何更新。", retryAfter: nil, migrateToChatId: nil)
    }
    var updates: [TGUpdate] = []
    updates.reserveCapacity(arr.count)
    for (index, value) in arr.enumerated() {
      do {
        let data: Data = try encoder.encode(value)
        updates.append(try decoder.decode(TGUpdate.self, from: data))
      } catch {
        throw TGError(
          code: -2,
          descriptionText: "getUpdates 第 \(index + 1) 条更新无法解码，未确认该批次：\(error.localizedDescription)",
          retryAfter: nil,
          migrateToChatId: nil
        )
      }
    }
    return updates
  }

  func sendMessage(token: String, chatId: Int64, thread: TargetKind, threadId: Int64?, text: String, disableNotification: Bool = false, replyToMessageId: Int? = nil) async throws -> JSONValue {
    var extra: [(String, JSONValue?)] = [
      ("text", .string(String(text.prefix(4096)))),
      ("disable_notification", .bool(disableNotification)),
      ("link_preview_options", .object(["is_disabled": .bool(true)]))
    ]
    if let replyToMessageId { extra.append(("reply_parameters", .object(["message_id": .int(Int64(replyToMessageId)), "allow_sending_without_reply": .bool(true)]))) }
    return try await call("sendMessage", sendParams(chatId: chatId, thread: thread, threadId: threadId, extra: extra), token: token)
  }

  func copyMessage(token: String, fromChatId: Int64, messageId: Int, chatId: Int64, thread: TargetKind, threadId: Int64?, caption: String? = nil) async throws -> JSONValue {
    var extra: [(String, JSONValue?)] = [
      ("from_chat_id", .int(fromChatId)),
      ("message_id", .int(Int64(messageId)))
    ]
    if let caption { extra.append(("caption", .string(String(caption.prefix(1024))))) }
    return try await call("copyMessage", sendParams(chatId: chatId, thread: thread, threadId: threadId, extra: extra), token: token)
  }

  func copyMessages(token: String, fromChatId: Int64, messageIds: [Int], chatId: Int64, thread: TargetKind, threadId: Int64?) async throws -> JSONValue {
    let ordered: [Int] = messageIds.sorted()
    guard !ordered.isEmpty, ordered.count <= 100, ordered.allSatisfy({ $0 > 0 }), Set(ordered).count == ordered.count, fromChatId != chatId else {
      throw TGError(code: -4, descriptionText: "相册来源或消息 ID 无效", retryAfter: nil, migrateToChatId: nil)
    }
    return try await call("copyMessages", sendParams(chatId: chatId, thread: thread, threadId: threadId, extra: [
      ("from_chat_id", .int(fromChatId)),
      ("message_ids", .array(ordered.map { .int(Int64($0)) }))
    ]), token: token)
  }

  func sendByFileId(token: String, method: String, field: String, fileId: String, chatId: Int64, thread: TargetKind, threadId: Int64?, caption: String?) async throws -> JSONValue {
    var extra: [(String, JSONValue?)] = [(field, .string(fileId))]
    if let caption { extra.append(("caption", .string(String(caption.prefix(1024))))) }
    return try await call(method, sendParams(chatId: chatId, thread: thread, threadId: threadId, extra: extra), token: token)
  }

  func sendAlbum(token: String, items: [TGMessage], caption: String?, chatId: Int64, thread: TargetKind, threadId: Int64?) async throws -> JSONValue {
    var media: [JSONValue] = []
    for (i, m) in items.enumerated() {
      guard let fileId: String = m.photo?.last?.fileId ?? m.video?.fileId else { continue }
      let type: String = m.photo != nil ? "photo" : "video"
      var entry: [String: JSONValue] = ["type": .string(type), "media": .string(fileId)]
      if i == 0, let caption { entry["caption"] = .string(String(caption.prefix(1024))) }
      media.append(.object(entry))
    }
    guard (2...10).contains(media.count) else {
      throw TGError(code: -4, descriptionText: "相册条目数不合法", retryAfter: nil, migrateToChatId: nil)
    }
    return try await call("sendMediaGroup", sendParams(chatId: chatId, thread: thread, threadId: threadId, extra: [
      ("media", .array(media)),
      ("disable_notification", .bool(false))
    ]), token: token)
  }

  func deleteMessage(token: String, chatId: Int64, messageId: Int) async throws {
    _ = try await call("deleteMessage", .obj([
      ("chat_id", .int(chatId)),
      ("message_id", .int(Int64(messageId)))
    ]), token: token)
  }

  func getChat(token: String, chatId: Int64) async throws -> JSONValue {
    try await call("getChat", .obj([("chat_id", .int(chatId))]), token: token)
  }

  func getFile(token: String, fileId: String) async throws -> JSONValue {
    try await call("getFile", .obj([("file_id", .string(fileId))]), token: token)
  }

  // multipart 上传文档（Bot API 单文件上限 50MB）
  func sendDocumentFile(token: String, fileURL: URL, fileName: String, chatId: Int64, thread: TargetKind, threadId: Int64?, caption: String?) async throws -> JSONValue {
    guard let url: URL = URL(string: "https://api.telegram.org/bot\(token)/sendDocument") else {
      throw TGError(code: -1, descriptionText: "Token 无效", retryAfter: nil, migrateToChatId: nil)
    }
    let boundary: String = "Boundary-\(UUID().uuidString)"
    var body: Data = Data()
    func field(_ name: String, _ value: String) {
      body.append("--\(boundary)\r\n".data(using: .utf8)!)
      body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
      body.append("\(value)\r\n".data(using: .utf8)!)
    }
    field("chat_id", String(chatId))
    switch thread {
    case .forumTopic:
      if let threadId, threadId != 1 { field("message_thread_id", String(threadId)) }
    case .directMessages:
      if let threadId { field("direct_messages_topic_id", String(threadId)) }
    case .chat, .general:
      break
    }
    if let caption { field("caption", String(caption.prefix(1024))) }

    body.append("--\(boundary)\r\n".data(using: .utf8)!)
    body.append("Content-Disposition: form-data; name=\"document\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
    body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
    let fileData: Data = (try? Data(contentsOf: fileURL)) ?? Data()
    body.append(fileData)
    body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

    var req: URLRequest = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    req.httpBody = body
    req.timeoutInterval = 180

    let data: Data
    do {
      (data, _) = try await session.data(for: req)
    } catch {
      throw TGError(code: -100, descriptionText: "上传失败: \(error.localizedDescription)", retryAfter: nil, migrateToChatId: nil)
    }
    guard let env: Envelope = try? decoder.decode(Envelope.self, from: data) else {
      throw TGError(code: -2, descriptionText: "响应无法解析", retryAfter: nil, migrateToChatId: nil)
    }
    guard env.ok else {
      throw TGError(code: env.errorCode ?? -3, descriptionText: env.descriptionText ?? "未知错误", retryAfter: env.parameters?["retry_after"]?.intValue.map(Int.init), migrateToChatId: nil)
    }
    return env.result ?? .null
  }

  // 话题无法枚举：只能主动建。已存在的同名话题会返回类似 "topic already exists" 的错误
  func createForumTopic(token: String, chatId: Int64, name: String) async throws -> JSONValue {
    try await call("createForumTopic", .obj([
      ("chat_id", .int(chatId)),
      ("name", .string(String(name.prefix(128))))
    ]), token: token)
  }

  func getChatMember(token: String, chatId: Int64, userId: Int64) async throws -> JSONValue {
    try await call("getChatMember", .obj([
      ("chat_id", .int(chatId)),
      ("user_id", .int(userId))
    ]), token: token)
  }

  func getMe(token: String) async throws -> JSONValue {
    try await call("getMe", .object([:]), token: token)
  }

  func setMyCommands(token: String) async throws {
    let commands: [JSONValue] = [
      .object(["command": .string("start"), "description": .string("开始 / 查看帮助")]),
      .object(["command": .string("help"), "description": .string("命令列表")]),
      .object(["command": .string("band"), "description": .string("管理员绑定本群，开放群成员 AI")]),
      .object(["command": .string("unband"), "description": .string("管理员解绑本群 AI")]),
      .object(["command": .string("ai"), "description": .string("本群 AI 状态 / 管理员开关")]),
      .object(["command": .string("ask"), "description": .string("群成员向 AI 提问")]),
      .object(["command": .string("proactive"), "description": .string("管理员设置空闲主动发言")]),
      .object(["command": .string("say"), "description": .string("管理员要求 Bot 在本群发言")]),
      .object(["command": .string("compact"), "description": .string("管理员压缩本群共享上下文")]),
      .object(["command": .string("memory"), "description": .string("查看本群上下文和摘要")]),
      .object(["command": .string("plugins"), "description": .string("查看本群已启用工作流")]),
      .object(["command": .string("bind"), "description": .string("绑定当前聊天/话题")]),
      .object(["command": .string("targets"), "description": .string("列出所有目标")]),
      .object(["command": .string("test"), "description": .string("测试精准投递")]),
      .object(["command": .string("status"), "description": .string("运行状态")]),
      .object(["command": .string("ok"), "description": .string("确认待发消息")]),
      .object(["command": .string("chat"), "description": .string("AI 聊天测试（进入对话模式）")]),
      .object(["command": .string("bindall"), "description": .string("自动绑定本群全部话题")]),
      .object(["command": .string("topics"), "description": .string("按名称自动创建/对齐话题")]),
      .object(["command": .string("learn"), "description": .string("开关话题自动收录")]),
      .object(["command": .string("update"), "description": .string("连载更新模式")]),
      .object(["command": .string("watch"), "description": .string("监听频道（无需加入）")]),
      .object(["command": .string("unwatch"), "description": .string("停止监听频道")]),
      .object(["command": .string("works"), "description": .string("查看作品档案")])
    ]
    _ = try await call("setMyCommands", .obj([("commands", .array(commands))]), token: token)
  }

  private func sendParams(chatId: Int64, thread: TargetKind, threadId: Int64?, extra: [(String, JSONValue?)]) -> JSONValue {
    var pairs: [(String, JSONValue?)] = [("chat_id", .int(chatId))]
    switch thread {
    case .forumTopic:
      if let threadId, threadId != 1 { pairs.append(("message_thread_id", .int(threadId))) }
    case .general, .chat:
      break // General 必须完全省略，传 1 会被拒绝
    case .directMessages:
      if let threadId { pairs.append(("direct_messages_topic_id", .int(threadId))) }
    }
    pairs.append(contentsOf: extra)
    return .obj(pairs)
  }
}
