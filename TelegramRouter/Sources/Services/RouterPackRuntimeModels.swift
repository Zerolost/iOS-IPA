import Foundation

struct RouterPackBindings: Codable, Hashable, Sendable {
  var primaryChat: Int64?
  var channels: [Int64]

  init(primaryChat: Int64? = nil, channels: [Int64] = []) {
    self.primaryChat = primaryChat
    self.channels = channels
  }
}

struct RouterPackChannelEvent: Codable, Sendable {
  let chatId: Int64
  let messageIds: [Int]
  let text: String
  let mediaGroupId: String?
  let receivedAt: Date

  init(chatId: Int64, messageIds: [Int], text: String = "", mediaGroupId: String? = nil, receivedAt: Date = Date()) {
    self.chatId = chatId
    self.messageIds = messageIds
    self.text = text
    self.mediaGroupId = mediaGroupId
    self.receivedAt = receivedAt
  }
}

protocol RouterPackTransport: Sendable {
  func fetch(_ url: URL, approvedHosts: Set<String>) async throws -> Data
  func sendText(_ text: String, to chatId: Int64) async throws -> [Int]
  func copyMessages(from chatId: Int64, messageIds: [Int], to targetChatId: Int64) async throws -> [Int]
}

enum RouterPackDeliveryError: Error, Sendable {
  case retryable(retryAfter: TimeInterval?)
  case rejected(String)
  case ambiguous(String)
}

enum RouterPackRuntimeError: LocalizedError {
  case invalid(String)
  case overflow
  case storage(String)

  var errorDescription: String? {
    switch self {
    case .invalid(let message): return message
    case .overflow: return "RouterPack 待投递已达上限，摄取已暂停；未丢弃任何事件。"
    case .storage(let message): return "RouterPack 持久化失败：\(message)"
    }
  }
}

enum RouterPackReviewDecision: Sendable {
  case acknowledge(messageIds: [Int])
  case discard
}

struct RouterPackInputSnapshot: Codable, Sendable {
  let id: String
  let messageIds: [Int]
  let error: String
}

struct RouterPackSnapshot: Codable, Sendable {
  let document: RouterPackDocument?
  let bindings: RouterPackBindings?
  let enabled: Bool
  let pendingCount: Int
  let pausedCount: Int
  let lastError: String
  let calendarDegraded: Bool
  let ingestionPaused: Bool
  let deliveries: [RouterPackDeliverySnapshot]
  let reviewInputs: [RouterPackInputSnapshot]
}

struct RouterPackDeliverySnapshot: Codable, Sendable {
  let id: String
  let eventIds: [String]
  let targetChatId: Int64
  let part: Int
  let status: String
  let attempts: Int
  let acknowledgementIds: [Int]
  let retryAt: Date?
  let error: String
}

struct RouterPackCard: Codable, Hashable, Sendable {
  let id: String
  let source: String
  let title: String
  let url: String
  let tags: [String]
}

struct RouterPackMessagePlan: Codable, Hashable, Sendable {
  let cardTemplate: String
  let titleLimit: Int
  let messageLimit: Int
  let continuation: String
  let headers: [String: String]
}

enum RouterPackPartPayload: Codable, Sendable {
  case text(String)
  case copy(chatId: Int64, messageIds: [Int])
}

enum RouterPackPartStatus: String, Codable, Sendable {
  case ready
  case inFlight
  case acknowledged
  case discarded
  case failed
  case review
}

struct RouterPackPart: Codable, Sendable {
  let id: String
  let target: Int64
  let index: Int
  let payload: RouterPackPartPayload
  var status: RouterPackPartStatus = .ready
  var attempts: Int = 0
  var acknowledgementIds: [Int] = []
  var retryAt: Date? = nil
  var error: String = ""
}

struct RouterPackBatch: Codable, Sendable {
  let id: String
  let eventIds: [String]
  var parts: [RouterPackPart]
}

struct RouterPackInput: Codable, Sendable {
  let id: String
  let sourceId: String
  let receivedAt: Date
  let targets: [Int64]
  let card: RouterPackCard?
  let messagePlan: RouterPackMessagePlan?
  let originChat: Int64?
  var messageIds: [Int]
  var quietDay: String?
  var albumReadyAt: Date? = nil
  var batchId: String? = nil
  var settled: Bool = false
  var error: String = ""
}

struct RouterPackYearCalendar: Codable, Sendable {
  let fetchedAt: Date
  let days: [String: Bool]
}

struct RouterPackStoredPack: Codable, Sendable {
  var document: RouterPackDocument
  var bindings: RouterPackBindings
  var approvedHosts: Set<String>
  var enabled: Bool
  var enabledSince: Date
  var seen: [String: [String]] = [:]
  var baselines: Set<String> = []
  var inputs: [String: RouterPackInput] = [:]
  var batches: [RouterPackBatch] = []
  var outgoing: [String: Set<Int>] = [:]
  var pollSlots: [String: String] = [:]
  var calendars: [String: RouterPackYearCalendar] = [:]
  var calendarAttempt: Date? = nil
  var calendarDegraded: Bool = true
  var overflowed: Bool = false
  var lastError: String = ""

  var pendingCount: Int { inputs.values.filter { !$0.settled }.count }
}

struct RouterPackStoredRuntime: Codable, Sendable {
  var formatVersion: Int = 1
  var activeId: String? = nil
  var packs: [String: RouterPackStoredPack] = [:]
}
