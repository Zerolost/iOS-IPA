import Foundation

enum AIVisionOverride: String, Codable, CaseIterable, Sendable {
  case automatic
  case enabled
  case disabled
}

struct GroupAISettings: Codable, Hashable, Sendable {
  var enabled: Bool = true
  var proactive: Bool = false
  var model: String = ""
  var contextTokenLimit: Int = 372000
  var vision: AIVisionOverride = .automatic
  var idleSeconds: Double = 1800
  var cooldownSeconds: Double = 600

  init() {}

  mutating func normalize() {
    contextTokenLimit = max(4096, min(372000, contextTokenLimit))
    idleSeconds = idleSeconds.isFinite ? max(300, min(86400, idleSeconds)) : 1800
    cooldownSeconds = cooldownSeconds.isFinite ? max(60, min(86400, cooldownSeconds)) : 600
    model = String(model.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
  }
}

enum GroupAIModelPolicy {
  static func supportsVision(model: String, override: AIVisionOverride = .automatic) -> Bool {
    switch override {
    case .enabled: return true
    case .disabled: return false
    case .automatic:
      let name: String = model.lowercased()
      return ["gpt-4o", "gpt-4.1", "gpt-4.5", "gpt-5", "o3", "o4-mini", "claude-3", "claude-sonnet-4", "claude-opus-4", "gemini", "pixtral", "qwen2.5-vl", "qwen3-vl", "llava", "vision"].contains { (part: String) -> Bool in name.contains(part) }
    }
  }

  static func contextWindow(model: String) -> Int {
    let name: String = model.lowercased()
    if name.contains("gpt-4.1") || name.contains("gemini") { return 1_000_000 }
    if name.contains("gpt-5") { return 400_000 }
    if name.contains("claude") || name.contains("o3") || name.contains("o4-mini") { return 200_000 }
    if name.contains("gpt-4o") || name.contains("gpt-4-turbo") || name.contains("deepseek") || name.contains("qwen3") { return 128_000 }
    if name.contains("gpt-3.5") { return 16_384 }
    if name.contains("gpt-4-32k") { return 32_768 }
    if name == "gpt-4" { return 8_192 }
    return 16_384
  }

  static func inputBudget(config: AIConfig, settings: GroupAISettings) -> Int {
    let window: Int = min(372000, max(4096, settings.contextTokenLimit), contextWindow(model: config.model))
    let output: Int = max(64, min(16384, config.chatMaxTokens))
    return max(1024, window - min(output, window / 2) - 2048)
  }

  static func estimateTokens(_ text: String) -> Int {
    text.utf8.count + 32
  }
}

struct GroupAIEvent: Codable, Hashable, Sendable {
  let chatId: Int64
  let messageId: Int
  let timestamp: Date
  let receivedAt: Date
  let senderId: Int64?
  let senderName: String
  let username: String?
  let isBot: Bool
  let text: String
  let replyToMessageId: Int?
  let replyToSenderId: Int64?
  let replyToSenderName: String?
  let replyToText: String?
  let threadId: Int?
  let photoFileId: String?
  let photoBytes: Int?

  var contextText: String {
    let encoder: JSONEncoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    return (try? encoder.encode(self)).flatMap { (data: Data) -> String? in String(data: data, encoding: .utf8) } ?? ""
  }
}

struct GroupAIRecord: Codable, Sendable {
  var chatId: Int64
  var title: String
  var bound: Bool = true
  var settings: GroupAISettings = GroupAISettings()
  var summary: String = ""
  var summaryThroughMessageId: Int?
  var messages: [GroupAIEvent] = []
  var observedMessageIds: Set<Int> = []
  var lastMessageAt: Date?
  var lastReplyAt: Date?
  var lastIdleAttemptAt: Date?
  var lastError: String = ""

  var estimatedTokens: Int {
    GroupAIModelPolicy.estimateTokens(summary) + messages.reduce(0) { (total: Int, event: GroupAIEvent) -> Int in
      total + GroupAIModelPolicy.estimateTokens(event.contextText) + (event.photoFileId == nil ? 0 : 1536)
    }
  }

  mutating func append(_ event: GroupAIEvent) throws -> Bool {
    guard event.chatId == chatId else { throw GroupAIError.invalid("拒绝跨群上下文") }
    guard !observedMessageIds.contains(event.messageId) else { return false }
    observedMessageIds.insert(event.messageId)
    messages.append(event)
    lastMessageAt = event.receivedAt
    return true
  }

  mutating func applySummary(_ value: String, replacing ids: [Int], maximumTokens: Int) throws {
    guard !ids.isEmpty, Array(messages.prefix(ids.count).map(\.messageId)) == ids,
          !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          GroupAIModelPolicy.estimateTokens(value) <= maximumTokens else {
      throw GroupAIError.invalid("摘要无效或上下文已改变；原始消息仍保留")
    }
    summary = value
    summaryThroughMessageId = ids.last
    messages.removeFirst(ids.count)
  }
}

struct GroupAISnapshot: Identifiable, Sendable {
  var id: Int64 { chatId }
  let chatId: Int64
  let title: String
  let enabled: Bool
  let proactive: Bool
  let model: String
  let messageCount: Int
  let summary: String
  let estimatedTokens: Int
  let inputBudget: Int
  let lastMessageAt: Date?
  let lastReplyAt: Date?
  let lastError: String
}

enum GroupAIError: Error, LocalizedError, Sendable {
  case invalid(String)
  var errorDescription: String? {
    switch self { case .invalid(let text): return text }
  }
}

enum GroupAIPermission {
  static func canManage(userId: Int64?, ownerIds: [Int64], verifiedStatus: String?) -> Bool {
    guard let userId: Int64 else { return false }
    return ownerIds.contains(userId) || verifiedStatus == "administrator" || verifiedStatus == "creator"
  }
}

enum GroupAIDecision: Equatable, Sendable {
  case ignore
  case say
  case reply(Int)

  static func parse(_ text: String, chatId: Int64, messages: [GroupAIEvent]) throws -> GroupAIDecision {
    guard text.utf8.count <= 2048, let data: Data = text.data(using: .utf8),
          let object: [String: JSONValue] = try JSONDecoder().decode(JSONValue.self, from: data).objectValue,
          Set(object.keys).isSubset(of: ["action", "message_id", "user_id"]),
          case .string(let action) = object["action"] else { throw GroupAIError.invalid("AI 决策格式无效") }
    switch action {
    case "ignore":
      guard object.count == 1 else { throw GroupAIError.invalid("忽略决策不能指定目标") }
      return .ignore
    case "say":
      guard object.count == 1 else { throw GroupAIError.invalid("独立发言不能指定目标") }
      return .say
    case "reply":
      guard case .int(let id) = object["message_id"], id > 0, id <= Int64(Int.max),
            let event: GroupAIEvent = messages.first(where: { (event: GroupAIEvent) -> Bool in event.chatId == chatId && event.messageId == Int(id) }) else {
        throw GroupAIError.invalid("回复目标不在本群实际上下文中")
      }
      if let user: JSONValue = object["user_id"] {
        guard case .int(let userId) = user, event.senderId == userId else { throw GroupAIError.invalid("回复用户与实际消息不符") }
      }
      return .reply(Int(id))
    default: throw GroupAIError.invalid("不支持的群聊动作")
    }
  }
}

struct GroupAIDirectiveParser {
  private var header: String = ""
  private(set) var decision: GroupAIDecision?
  let chatId: Int64
  let messages: [GroupAIEvent]

  init(chatId: Int64, messages: [GroupAIEvent]) {
    self.chatId = chatId
    self.messages = messages
  }

  mutating func append(_ delta: String) throws -> String {
    if decision != nil { return delta }
    header += delta
    if let newline: String.Index = header.firstIndex(of: "\n") {
      let first: String = String(header[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
      decision = try GroupAIDecision.parse(first, chatId: chatId, messages: messages)
      let remainder: String = String(header[header.index(after: newline)...])
      header = ""
      return remainder
    }
    guard header.utf8.count <= 2048 else { throw GroupAIError.invalid("AI 未先输出有效决策") }
    return ""
  }

  mutating func finish() throws {
    if decision == nil { decision = try GroupAIDecision.parse(header.trimmingCharacters(in: .whitespacesAndNewlines), chatId: chatId, messages: messages) }
  }
}

enum GroupAIText {
  static func chunks(_ text: String, limit: Int = 4096) -> [String] {
    let maximum: Int = max(2, limit)
    var output: [String] = []
    var current: String = ""
    var count: Int = 0
    for character: Character in text {
      let piece: String = String(character)
      let length: Int = piece.utf16.count
      if length > maximum {
        if !current.isEmpty { output.append(current); current = ""; count = 0 }
        for scalar: Unicode.Scalar in piece.unicodeScalars {
          let value: String = String(scalar)
          if count + value.utf16.count > maximum { output.append(current); current = ""; count = 0 }
          current += value
          count += value.utf16.count
        }
      } else {
        if count + length > maximum { output.append(current); current = ""; count = 0 }
        current += piece
        count += length
      }
    }
    if !current.isEmpty { output.append(current) }
    return output
  }
}
