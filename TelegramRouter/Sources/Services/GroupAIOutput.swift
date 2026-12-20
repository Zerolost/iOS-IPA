import Foundation

protocol GroupAITransport: Sendable {
  func call(_ method: String, _ params: JSONValue, token: String, readTimeout: TimeInterval?) async throws -> JSONValue
}

actor GroupAIOutput {
  private let api: any GroupAITransport
  private let token: String
  private let chatId: Int64
  private let replyId: Int?
  private let threadId: Int?
  private let allowed: @Sendable () async -> Bool
  private var text: String = ""
  private var ids: [Int] = []
  private var sent: [String] = []
  private var lastWrite: Date = .distantPast
  private var sentAt: Date = .distantPast
  private let interval: Double

  init(api: any GroupAITransport, token: String, chatId: Int64, replyId: Int?, threadId: Int?, interval: Double = 1.2, allowed: @escaping @Sendable () async -> Bool) {
    self.api = api
    self.token = token
    self.chatId = chatId
    self.replyId = replyId
    self.threadId = threadId
    self.interval = max(0, interval)
    self.allowed = allowed
  }

  func append(_ delta: String) async throws {
    guard text.utf8.count + delta.utf8.count <= 65536 else { throw GroupAIError.invalid("群聊回复超过安全长度上限") }
    text += delta
    if ids.isEmpty || Date().timeIntervalSince(lastWrite) >= interval { try await flush(final: false) }
  }

  func finish() async throws {
    try await flush(final: true)
  }

  func delivered() -> [(Int, String)] {
    zip(ids, sent).map { (id: Int, text: String) -> (Int, String) in (id, text) }
  }

  private func check() async throws {
    try Task.checkCancellation()
    guard await allowed() else { throw CancellationError() }
  }

  private func flush(final: Bool) async throws {
    try await check()
    let chunks: [String] = GroupAIText.chunks(text)
    for index: Int in chunks.indices {
      let chunk: String = chunks[index]
      guard !chunk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
      if index < sent.count && sent[index] == chunk { continue }
      if !final && index == chunks.count - 1 && index < ids.count && Date().timeIntervalSince(lastWrite) < interval { continue }
      let remaining: Double = interval - Date().timeIntervalSince(lastWrite)
      if remaining > 0 { try await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000)) }
      try await check()
      if index < ids.count {
        let params: JSONValue = .object(["chat_id": .int(chatId), "message_id": .int(Int64(ids[index])), "text": .string(chunk), "link_preview_options": .object(["is_disabled": .bool(true)])])
        _ = try await perform("editMessageText", params)
        sent[index] = chunk
      } else {
        let sendWait: Double = max(interval, 1.0) - Date().timeIntervalSince(sentAt)
        if sendWait > 0 && interval > 0 { try await Task.sleep(nanoseconds: UInt64(sendWait * 1_000_000_000)) }
        try await check()
        var params: [String: JSONValue] = ["chat_id": .int(chatId), "text": .string(chunk), "link_preview_options": .object(["is_disabled": .bool(true)])]
        if let replyId: Int { params["reply_parameters"] = .object(["message_id": .int(Int64(replyId)), "allow_sending_without_reply": .bool(false)]) }
        if let threadId: Int, threadId != 1 { params["message_thread_id"] = .int(Int64(threadId)) }
        let response: JSONValue = try await perform("sendMessage", .object(params))
        guard let id: Int64 = response.objectValue?["message_id"]?.intValue, id > 0, id <= Int64(Int.max),
              response.objectValue?["chat"]?.objectValue?["id"]?.intValue == chatId else {
          throw GroupAIError.invalid("Telegram 未确认本群消息，禁止重复重发")
        }
        ids.append(Int(id))
        sent.append(chunk)
        sentAt = Date()
      }
      lastWrite = Date()
    }
  }

  private func perform(_ method: String, _ params: JSONValue) async throws -> JSONValue {
    var attempts: Int = 0
    while true {
      try await check()
      do {
        return try await api.call(method, params, token: token, readTimeout: nil)
      } catch let error as TGError {
        if method == "editMessageText" && error.code == 400 && error.descriptionText.lowercased().contains("message is not modified") { return .bool(true) }
        guard error.code == 429, attempts < 4 else { throw error }
        attempts += 1
        let wait: Double = Double(max(1, error.retryAfter ?? 5))
        try await Task.sleep(nanoseconds: UInt64(min(wait, 86400) * 1_000_000_000))
      }
    }
  }
}

actor GroupAIResponseStream {
  private var parser: GroupAIDirectiveParser
  private let api: any GroupAITransport
  private let token: String
  private let chatId: Int64
  private let threadId: Int?
  private let allowed: @Sendable () async -> Bool
  private var output: GroupAIOutput?
  private(set) var failure: String?

  init(api: any GroupAITransport, token: String, chatId: Int64, threadId: Int?, messages: [GroupAIEvent], allowed: @escaping @Sendable () async -> Bool) {
    self.api = api
    self.token = token
    self.chatId = chatId
    self.threadId = threadId
    self.allowed = allowed
    self.parser = GroupAIDirectiveParser(chatId: chatId, messages: messages)
  }

  func append(_ delta: String) async {
    guard failure == nil else { return }
    do {
      let body: String = try parser.append(delta)
      if output == nil, let decision: GroupAIDecision = parser.decision {
        switch decision {
        case .ignore: return
        case .say: output = GroupAIOutput(api: api, token: token, chatId: chatId, replyId: nil, threadId: threadId, allowed: allowed)
        case .reply(let id):
          let targetThread: Int? = parser.messages.first(where: { (event: GroupAIEvent) -> Bool in event.chatId == chatId && event.messageId == id })?.threadId
          output = GroupAIOutput(api: api, token: token, chatId: chatId, replyId: id, threadId: targetThread, allowed: allowed)
        }
      }
      if !body.isEmpty { try await output?.append(body) }
    } catch {
      failure = (error as? GroupAIError)?.errorDescription ?? "群聊流式输出失败，已保留已发送部分"
    }
  }

  func finish() async throws -> [(Int, String)] {
    if let failure: String { throw GroupAIError.invalid(failure) }
    try parser.finish()
    try await output?.finish()
    return await output?.delivered() ?? []
  }
}
