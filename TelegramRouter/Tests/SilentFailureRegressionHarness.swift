import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

private enum SilentFailureHarnessError: Error, CustomStringConvertible {
  case failed(String)
  var description: String {
    switch self { case .failed(let message): return message }
  }
}

private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
  guard condition() else { throw SilentFailureHarnessError.failed("FAIL: \(message)") }
}

private final class PoisonUpdatesURLProtocol: URLProtocol {
  private static let lock: NSLock = NSLock()
  private static var responseBody: Data = Data()
  private static var requestBodies: [Data] = []

  static func configure(body: Data) {
    lock.lock(); defer { lock.unlock() }
    responseBody = body
    requestBodies = []
  }

  static func requests() -> [Data] {
    lock.lock(); defer { lock.unlock() }
    return requestBodies
  }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "api.telegram.org"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let body: Data = request.httpBody ?? Data()
    Self.lock.lock()
    Self.requestBodies.append(body)
    let responseBody: Data = Self.responseBody
    Self.lock.unlock()
    let response: HTTPURLResponse = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"] )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: responseBody)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

private actor NoCallRouterPackTransport: RouterPackTransport {
  private(set) var externalCalls: Int = 0

  func fetch(_ url: URL, approvedHosts: Set<String>) async throws -> Data {
    externalCalls += 1
    throw RouterPackRuntimeError.invalid("harness 禁止网络访问")
  }

  func sendText(_ text: String, to chatId: Int64) async throws -> [Int] {
    externalCalls += 1
    throw RouterPackRuntimeError.invalid("harness 禁止发送")
  }

  func copyMessages(from chatId: Int64, messageIds: [Int], to targetChatId: Int64) async throws -> [Int] {
    externalCalls += 1
    throw RouterPackRuntimeError.invalid("harness 禁止发送")
  }
}

@main
struct SilentFailureRegressionHarness {
  private static let sourceRoot: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

  static func main() async throws {
    try await testPoisonGetUpdates()
    try await testRouterPackInvalidMessageID()
    try await testFilePolicyAndAlbumReceipts()
    try testWatcherCursorPolicy()
    print("SilentFailureRegressionHarness PASS: 5 confirmed silent-failure cases")
  }

  private static func testPoisonGetUpdates() async throws {
    let body = Data(#"{"ok":true,"result":[{"update_id":7},{"update_id":"broken"}]}"#.utf8)
    PoisonUpdatesURLProtocol.configure(body: body)
    let configuration: URLSessionConfiguration = .ephemeral
    configuration.protocolClasses = [PoisonUpdatesURLProtocol.self]
    let api: TelegramAPI = TelegramAPI(session: URLSession(configuration: configuration))

    for attempt in 1...2 {
      do {
        _ = try await api.getUpdates(token: "test-token", offset: 41, limit: 100, timeout: 0, allowed: ["message"])
        throw SilentFailureHarnessError.failed("poison batch attempt \(attempt) returned success")
      } catch let error as TGError {
        try require(error.code == -2, "poison batch reports a decode error")
        try require(error.descriptionText.contains("第 2 条"), "poison batch identifies the bad element")
        try require(error.descriptionText.contains("未确认该批次"), "poison batch says no update was acknowledged")
      }
    }
    let requests: [Data] = PoisonUpdatesURLProtocol.requests()
    try require(requests.count == 2, "poison batch made exactly two controlled polls")
    for request in requests {
      let json: [String: Any] = try JSONSerialization.jsonObject(with: request) as! [String: Any]
      try require((json["offset"] as? NSNumber)?.int64Value == 41, "poison batch leaves offset unchanged for retry")
    }
    print("PASS case 1: mixed getUpdates batch is an observable failure; two polls keep offset 41")
  }

  private static func testRouterPackInvalidMessageID() async throws {
    let pluginURL: URL = sourceRoot.appendingPathComponent("Resources/RouterPack/ai-welfare.trplugin.json")
    let schemaURL: URL = sourceRoot.appendingPathComponent("Resources/RouterPack/routerpack-v1.schema.json")
    let document: RouterPackDocument = try RouterPackImporter.parse(
      Data(contentsOf: pluginURL), schemaData: Data(contentsOf: schemaURL))
    let directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("silent-failure-routerpack-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let transport: NoCallRouterPackTransport = NoCallRouterPackTransport()
    let runtime: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: transport)
    let bindings: RouterPackBindings = RouterPackBindings(primaryChat: nil, channels: [-1001, -1002])
    try await runtime.install(document, bindings: bindings, activate: true, approvedHosts: ["xiaopeng66.github.io"])

    let invalid = RouterPackChannelEvent(chatId: -1001, messageIds: [0], text: "bad", receivedAt: Date())
    do {
      try await runtime.ingest(invalid)
      throw SilentFailureHarnessError.failed("RouterPack accepted message ID 0")
    } catch let error as RouterPackRuntimeError {
      guard case .invalid = error else { throw SilentFailureHarnessError.failed("RouterPack returned wrong error: \(error)") }
    }
    let first: RouterPackSnapshot = await runtime.snapshot()
    try require(!first.lastError.isEmpty, "invalid RouterPack ingest persists a visible lastError")
    try require(first.lastError.contains("消息 ID"), "visible RouterPack error names the invalid ID boundary")
    try require(first.pendingCount == 0 && first.reviewInputs.isEmpty, "invalid ingest creates no phantom pending work")

    let restored: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: transport)
    let persisted: RouterPackSnapshot = await restored.snapshot()
    try require(persisted.lastError == first.lastError, "invalid ingest error survives runtime reopen")
    let externalCalls: Int = await transport.externalCalls
    try require(externalCalls == 0, "invalid ingest performs no external delivery call")
    print("PASS case 2: RouterPack ID 0 is rejected, persisted in snapshot, and performs zero delivery calls")
  }

  private static func testFilePolicyAndAlbumReceipts() async throws {
    let first: Destination = Destination(id: "destination-a", name: "A", chatId: -2001, aliases: ["A"], keywords: [])
    let second: Destination = Destination(id: "destination-b", name: "B", chatId: -2002, aliases: ["B"], keywords: [])
    var config: RouterConfig = RouterConfig()
    config.destinations = [first, second]
    config.rules = [Rule(name: "文件归档", pattern: "special", destinationId: second.id, priority: 10)]
    let classifier: MessageRouter = MessageRouter()
    guard let dryPlan: FileDeliveryPolicy.Plan = FileDeliveryPolicy.plan(fileName: "special.pdf", caption: nil, config: config, classifier: classifier) else {
      throw SilentFailureHarnessError.failed("file policy returned no plan")
    }
    try require(dryPlan.destination.id == second.id && dryPlan.decision.source == "规则", "file policy honors rule target")
    guard case .send = dryPlan.mode else { throw SilentFailureHarnessError.failed("default file mode is not send") }
    config.dryRun = true
    guard case .dryRun = FileDeliveryPolicy.plan(fileName: "special.pdf", caption: nil, config: config, classifier: classifier)?.mode else {
      throw SilentFailureHarnessError.failed("file policy bypasses dry-run")
    }
    config.dryRun = false
    config.requireConfirm = true
    guard case .requireConfirmation = FileDeliveryPolicy.plan(fileName: "special.pdf", caption: nil, config: config, classifier: classifier)?.mode else {
      throw SilentFailureHarnessError.failed("file policy bypasses confirmation")
    }
    print("PASS case 3: file plan selects rule target and gates dry-run/confirmation before delivery")

    let albumBody = Data(#"{"ok":true,"result":[{"message_id":901},{"message_id":902}]}"#.utf8)
    PoisonUpdatesURLProtocol.configure(body: albumBody)
    let sessionConfig: URLSessionConfiguration = .ephemeral
    sessionConfig.protocolClasses = [PoisonUpdatesURLProtocol.self]
    let api: TelegramAPI = TelegramAPI(session: URLSession(configuration: sessionConfig))
    let pending = PendingSend(fromChatId: -2001, fromMessageId: 11, fromMessageIds: [11, 12], preview: "album", destinationId: second.id, reason: "test")
    let result: JSONValue = try await api.copyMessages(token: "test-token", fromChatId: pending.fromChatId, messageIds: pending.fromMessageIds, chatId: second.chatId, thread: .chat, threadId: nil)
    let acknowledged: [Int] = try DeliveryReceiptValidator.messageIDs(from: result, expectedCount: pending.fromMessageIds.count)
    try require(acknowledged == [901, 902], "complete album ACK validates")
    let request: [String: Any] = try JSONSerialization.jsonObject(with: PoisonUpdatesURLProtocol.requests().last!) as! [String: Any]
    try require((request["chat_id"] as? NSNumber)?.int64Value == second.chatId, "album confirmation binds target chat")
    try require((request["from_chat_id"] as? NSNumber)?.int64Value == pending.fromChatId, "album confirmation binds source chat")
    try require((request["message_ids"] as? [NSNumber])?.map(\.intValue) == [11, 12], "album confirmation sends complete sorted source ID list")

    let invalidResults: [JSONValue] = [
      .array([.object(["message_id": .int(901)])]),
      .array([.object(["message_id": .int(901)]), .object(["message_id": .int(901)])]),
      .array([.object(["chat": .object(["id": .int(second.chatId)])]), .object(["message_id": .int(902)])])
    ]
    for invalid in invalidResults {
      do {
        _ = try DeliveryReceiptValidator.messageIDs(from: invalid, expectedCount: 2)
        throw SilentFailureHarnessError.failed("invalid album ACK was accepted")
      } catch is DeliveryReceiptValidator.Error {
        // The production /ok path keeps its PendingSend on this error and does not call copyMessages again.
        try require(pending.fromMessageIds == [11, 12], "invalid album ACK does not mutate pending source list")
      }
    }
    try require(PoisonUpdatesURLProtocol.requests().count == 1, "partial or duplicate album ACK does not auto resend")
    print("PASS case 4: album confirmation sends full bound IDs; partial/duplicate/unknown ACKs remain unresolved without resend")
  }

  private static func testWatcherCursorPolicy() throws {
    let attempted: [Int] = [11, 12, 13]
    let cursorAfterFailure: Int = WatcherDeliveryPolicy.committedCursor(start: 10, freshMessageIds: attempted) { id in id != 12 }
    try require(cursorAfterFailure == 11, "watcher cursor stops before failed nth post")
    let cursorAfterRestart: Int = WatcherDeliveryPolicy.committedCursor(start: cursorAfterFailure, freshMessageIds: [12, 13]) { _ in true }
    try require(cursorAfterRestart == 13, "watcher retry resumes failed and later posts without replaying 11")
    try require(!WatcherDeliveryPolicy.isCurrent(generation: 2, expected: 1), "old watcher generation cannot commit after restart")
    print("PASS case 5: watcher commits only delivered prefix; failure and old generation cannot advance cursor")
  }
}
