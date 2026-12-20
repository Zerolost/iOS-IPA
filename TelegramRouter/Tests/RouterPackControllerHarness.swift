#if os(Linux)
import Foundation

protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> { var wrappedValue: Value }

@MainActor final class ConfigStore: ObservableObject {
  var config: RouterConfig = .empty
}

@MainActor final class LogStore {
  func add(_ text: String, level: String = "info") {}
}

@MainActor enum KeychainStore {
  static var values: [String: String] = [:]
  static func get(_ account: String) -> String? { values[account] }
  static func set(_ value: String, account: String) { values[account] = value }
}

enum RouterPackNetworkError: Error {
  case denied(String)
  case malformed(String)
}

enum RouterPackHTTP {
  static func fetch(_ url: URL, approvedHosts: Set<String>) async throws -> Data {
    throw RouterPackNetworkError.denied("offline")
  }
}

struct TGMessage: Sendable {
  struct Chat: Sendable { let id: Int64 }
  let chat: Chat
  let messageId: Int
  let contentText: String = "offline"
  var mediaGroupId: String? = nil
}

struct TGError: Error, Sendable {
  let code: Int
  let retryAfter: Int?
}

actor TelegramAPI {
  private var gate: CheckedContinuation<Void, Never>?
  private var hold: Bool = false
  private var response: JSONValue = .null
  private var me: JSONValue = .int(1)
  private(set) var sent: [Int64] = []
  func setResponse(_ response: JSONValue) { self.response = response }
  func setBot(_ id: JSONValue) { me = id }
  func pause() { hold = true }
  func waitChecking() async { while gate == nil { await Task.yield() } }
  func release() { hold = false; gate?.resume(); gate = nil }
  func getMe(token: String) async throws -> JSONValue {
    if hold { await withCheckedContinuation { gate = $0 } }
    return .object(["id": me, "is_bot": .bool(true)])
  }
  func getChat(token: String, chatId: Int64) async throws -> JSONValue {
    .object(["id": .int(chatId), "type": .string(chatId > 0 ? "private" : "channel")])
  }
  func getChatMember(token: String, chatId: Int64, userId: Int64) async throws -> JSONValue {
    .object(["status": .string("administrator"), "can_post_messages": .bool(true), "user": .object(["id": .int(userId)])])
  }
  func sendMessage(token: String, chatId: Int64, thread: TargetKind, threadId: Int64?, text: String) async throws -> JSONValue {
    sent.append(chatId)
    return response
  }
  func copyMessage(token: String, fromChatId: Int64, messageId: Int, chatId: Int64, thread: TargetKind, threadId: Int64?) async throws -> JSONValue {
    sent.append(chatId)
    return response
  }
  func call(_ method: String, _ params: JSONValue, token: String) async throws -> JSONValue {
    sent.append(-2)
    return response
  }
}

@main @MainActor struct ControllerHarness {
  static func main() async throws {
    let config: ConfigStore = ConfigStore()
    config.config.botToken = "1:" + UUID().uuidString
    config.config.destinations = [-1, -2, -3, 4].map { Destination(name: String($0), chatId: $0) }
    let api: TelegramAPI = TelegramAPI()
    KeychainStore.set(config.config.botToken, account: "routerPack.boundBotToken")
    let transport: RouterPackTelegramTransport = RouterPackTelegramTransport(api: api, tokenProvider: { _, _ in config.config.botToken })
    var failures: Int = 0
    for (name, id) in [("fractional", JSONValue.double(1.5)), ("string", .string("1")), ("zero", .int(0))] {
      await api.setResponse(.object(["message_id": id, "chat": .object(["id": .int(-2)])]))
      do {
        _ = try await transport.sendText("offline", to: -2)
        failures += 1
        print("FAIL accepted \(name) ACK")
      } catch RouterPackDeliveryError.ambiguous { print("PASS rejected \(name) ACK") }
    }
    await api.setResponse(.object(["message_id": .int(1), "chat": .object(["id": .int(-3)])]))
    do {
      _ = try await transport.sendText("offline", to: -2)
      failures += 1
      print("FAIL accepted wrong-chat ACK")
    } catch RouterPackDeliveryError.ambiguous { print("PASS rejected wrong-chat ACK") }
    let huge: Int64 = 9007199254740993
    await api.setResponse(.object(["message_id": .double(Double(huge)), "chat": .object(["id": .int(-2)])]))
    do {
      _ = try await transport.sendText("offline", to: -2)
      failures += 1
      print("FAIL accepted rounded ACK")
    } catch RouterPackDeliveryError.ambiguous { print("PASS rejected rounded ACK") }
    if failures > 0 { exit(1) }
    print("PASS strict Telegram ACK verification")
    guard RouterPackReviewAction.parseIds("101，102") == [101, 102],
          RouterPackReviewAction.parseIds("101, 101") == nil,
          RouterPackReviewAction.parseIds("101.5") == nil,
          RouterPackReviewAction.parseIds("101, -2") == nil else {
      throw RouterPackRuntimeError.invalid("人工回执 ID 解析回归")
    }
    print("PASS manual ACK input validation")
    await api.setResponse(.array([
      .object(["message_id": .int(101), "chat": .object(["id": .int(-2)])]),
      .object(["message_id": .int(102), "chat": .object(["id": .int(-2)])])
    ]))
    let copied: [Int] = try await transport.copyMessages(from: -1, messageIds: [9, 10], to: -2)
    guard copied == [101, 102] else { throw RouterPackRuntimeError.invalid("合法相册回执被拒绝") }
    print("PASS complete ordered target-matched album ACK")
    await api.setResponse(.array([
      .object(["message_id": .int(101), "chat": .object(["id": .int(-3)])]),
      .object(["message_id": .int(102), "chat": .object(["id": .int(-2)])])
    ]))
    do {
      _ = try await transport.copyMessages(from: -1, messageIds: [9, 10], to: -2)
      failures += 1
      print("FAIL accepted cross-target album ACK")
    } catch RouterPackDeliveryError.ambiguous { print("PASS rejected cross-target album ACK") }
    guard RouterPackReviewAction.parseIds("1") == [1] else { throw RouterPackRuntimeError.invalid("单个人工回执 ID 无效") }

    let document: RouterPackDocument = try RouterPackImporter.parse(
      Data(contentsOf: URL(fileURLWithPath: "Resources/RouterPack/ai-welfare.trplugin.json")),
      schemaData: Data(contentsOf: URL(fileURLWithPath: "Resources/RouterPack/routerpack-v1.schema.json")))
    let directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("routerpack-controller-\(UUID().uuidString)")
    let controller: RouterPackController = RouterPackController(config: config, api: api, logs: LogStore(), directory: directory)
    await api.pause()
    let apply: Task<Void, Error> = Task { try await controller.apply(document, bindings: RouterPackBindings(channels: [-1]), activate: true, approvedHosts: ["xiaopeng66.github.io"]) }
    await api.waitChecking()
    await controller.disable()
    await api.release()
    do {
      try await apply.value
      failures += 1
      print("FAIL apply overrode explicit disable")
    } catch { print("PASS explicit disable invalidated pending confirmation") }
    await controller.refresh()
    if controller.snapshot?.enabled == true {
      failures += 1
      print("FAIL plugin enabled after disable race")
    } else { print("PASS plugin remains disabled") }

    config.config.dryRun = true
    do {
      try await controller.apply(document, bindings: RouterPackBindings(channels: [-1]), activate: true, approvedHosts: ["xiaopeng66.github.io"])
      failures += 1
      print("FAIL activated in dryRun")
    } catch { print("PASS dryRun rejected activation") }
    try await controller.apply(document, bindings: RouterPackBindings(channels: [-1]), activate: false, approvedHosts: ["xiaopeng66.github.io"])
    try await controller.ingest(TGMessage(chat: .init(id: -1), messageId: 11))
    await controller.refresh()
    guard controller.snapshot?.enabled == false, controller.snapshot?.pendingCount == 0 else {
      throw RouterPackRuntimeError.invalid("模拟模式接收或启用回归")
    }
    try await controller.tick(now: Date())
    print("PASS dryRun saved disabled, ignored ingestion and skipped runtime")

    let previousToken: String = KeychainStore.get("routerPack.boundBotToken") ?? ""
    config.config.dryRun = false
    config.config.botToken = "2:" + UUID().uuidString
    await api.setBot(.int(2))
    do {
      try await controller.apply(document, bindings: RouterPackBindings(channels: [-1]), activate: true, approvedHosts: ["xiaopeng66.github.io"])
      failures += 1
      print("FAIL allowed replacement Bot to claim old runtime")
    } catch { print("PASS identity swap blocked from existing runtime") }
    guard KeychainStore.get("routerPack.boundBotToken") == previousToken else {
      throw RouterPackRuntimeError.invalid("身份不匹配后凭据绑定被覆盖")
    }
    await controller.refresh()
    guard controller.snapshot?.enabled == false else { throw RouterPackRuntimeError.invalid("身份切换后插件未保持停用") }
    print("PASS identity mismatch preserves prior binding and disabled state")
    if failures > 0 { exit(1) }
    print("PASS offline controller integration")
  }
}
#endif
