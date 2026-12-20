import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if GROUP_AI_SERVICE_HARNESS && !canImport(Combine)
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> {
  var wrappedValue: Value
  init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
@MainActor final class LogStore {
  var entries: [String] = []
  func add(_ text: String, level: String = "info") { entries.append(text) }
}
#endif

@MainActor final class GroupAIHarnessConfig {
  var value: RouterConfig
  init(_ value: RouterConfig) { self.value = value }
}

actor GroupAIHarnessTransport: GroupAITransport {
  private(set) var calls: [(String, JSONValue)] = []
  private var nextId: Int64 = 500
  private var limited: Bool = false
  var rateLimitOnce: Bool = false

  func enableRateLimit() { rateLimitOnce = true }

  func call(_ method: String, _ params: JSONValue, token: String, readTimeout: TimeInterval?) async throws -> JSONValue {
    calls.append((method, params))
    if rateLimitOnce && !limited {
      limited = true
      throw TGError(code: 429, descriptionText: "retry", retryAfter: 1, migrateToChatId: nil)
    }
    nextId += 1
    return .object(["message_id": .int(nextId), "chat": .object(["id": params.objectValue?["chat_id"] ?? .int(0)])])
  }
}

final class GroupAIHarnessHTTPState: @unchecked Sendable {
  let lock: NSLock = NSLock()
  var requests: [(String, JSONValue)] = []
  var nextId: Int64 = 10000

  func respond(_ method: String, params: JSONValue) -> JSONValue {
    lock.lock()
    defer { lock.unlock() }
    requests.append((method, params))
    if method == "getChatMember" {
      let id: Int64 = params.objectValue?["user_id"]?.intValue ?? 0
      return .object(["status": .string(id == 7 ? "administrator" : "member"), "user": .object(["id": .int(id)])])
    }
    nextId += 1
    return .object(["message_id": .int(nextId), "chat": .object(["id": params.objectValue?["chat_id"] ?? .int(0)])])
  }

  func snapshot() -> [(String, JSONValue)] {
    lock.lock()
    defer { lock.unlock() }
    return requests
  }

  func waitForReply(_ messageId: Int, timeout: TimeInterval) async -> JSONValue? {
    let deadline: Date = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if let params: JSONValue = snapshot().first(where: { (entry: (String, JSONValue)) in
        entry.0 == "sendMessage" && entry.1.objectValue?["reply_parameters"]?.objectValue?["message_id"]?.intValue == Int64(messageId)
      })?.1 { return params }
      do { try await Task.sleep(nanoseconds: 20_000_000) } catch { return nil }
    }
    return snapshot().first(where: { (entry: (String, JSONValue)) in
      entry.0 == "sendMessage" && entry.1.objectValue?["reply_parameters"]?.objectValue?["message_id"]?.intValue == Int64(messageId)
    })?.1
  }

  func waitForEdit(_ expected: String, timeout: TimeInterval) async -> Bool {
    let deadline: Date = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if snapshot().contains(where: { (entry: (String, JSONValue)) -> Bool in
        entry.0 == "editMessageText" && (entry.1.objectValue?["text"]?.stringValue?.contains(expected) == true)
      }) { return true }
      do { try await Task.sleep(nanoseconds: 20_000_000) } catch { return false }
    }
    return snapshot().contains(where: { (entry: (String, JSONValue)) -> Bool in
      entry.0 == "editMessageText" && (entry.1.objectValue?["text"]?.stringValue?.contains(expected) == true)
    })
  }
}

final class GroupAIHarnessURLProtocol: URLProtocol {
  static let state: GroupAIHarnessHTTPState = GroupAIHarnessHTTPState()
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let method: String = request.url?.lastPathComponent ?? ""
    FileHandle.standardError.write(Data("Telegram mock request \(method)\n".utf8))
    let params: JSONValue = (try? JSONDecoder().decode(JSONValue.self, from: request.httpBody ?? Data())) ?? .null
    let result: JSONValue = Self.state.respond(method, params: params)
    let data: Data = try! JSONEncoder().encode(JSONValue.object(["ok": .bool(true), "result": result]))
    let response: HTTPURLResponse = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

@main struct GroupAIHarness {
  static func event(chatId: Int64 = -10, id: Int = 1, text: String = "小明决定周五发布，由小红复核", sender: Int64 = 7, thread: Int? = nil) -> GroupAIEvent {
    GroupAIEvent(chatId: chatId, messageId: id, timestamp: Date(timeIntervalSince1970: 1700000000), receivedAt: Date(), senderId: sender,
      senderName: "小明", username: "xiaoming", isBot: false, text: text, replyToMessageId: nil,
      replyToSenderId: nil, replyToSenderName: nil, replyToText: nil, threadId: thread, photoFileId: nil, photoBytes: nil)
  }

  static func check(_ value: @autoclosure () throws -> Bool) rethrows {
    let result: Bool = try value()
    precondition(result)
  }

  static func fails(_ body: () throws -> Void) {
    var failed: Bool = false
    do { try body() } catch { failed = true }
    precondition(failed)
  }

  static func fixtureRequests(_ baseURL: String) async throws -> [JSONValue] {
    var components: URLComponents = URLComponents(string: baseURL)!
    components.path = "/__requests"
    var request: URLRequest = URLRequest(url: components.url!)
    request.timeoutInterval = 5
    let (data, response): (Data, URLResponse) = try await URLSession.shared.data(for: request)
    precondition((response as? HTTPURLResponse)?.statusCode == 200)
    return try JSONDecoder().decode(JSONValue.self, from: data).arrayValue ?? []
  }

  static func message(id: Int, user: Int64, text: String, bot: Bool = false, anonymous: Bool = false) throws -> TGMessage {
    var object: [String: JSONValue] = ["message_id": .int(Int64(id)), "date": .int(Int64(Date().timeIntervalSince1970)),
      "chat": .object(["id": .int(-900), "type": .string("supergroup"), "title": .string("隔离服务测试")]),
      "from": .object(["id": .int(user), "first_name": .string("成员\(user)"), "is_bot": .bool(bot)]), "text": .string(text)]
    if anonymous { object["sender_chat"] = .object(["id": .int(-900), "type": .string("supergroup")]) }
    return try JSONDecoder().decode(TGMessage.self, from: JSONEncoder().encode(JSONValue.object(object)))
  }

  @MainActor static func serviceChecks(baseURL: String) async throws {
    let configuration: URLSessionConfiguration = .ephemeral
    configuration.protocolClasses = [GroupAIHarnessURLProtocol.self]
    let api: TelegramAPI = TelegramAPI(session: URLSession(configuration: configuration))
    let logs: LogStore = LogStore()
    let directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("group-ai-service-\(UUID().uuidString)")
    let service: GroupAIService = GroupAIService(api: api, logs: logs, directory: directory)
    var config: RouterConfig = RouterConfig()
    config.botToken = "local-test"
    config.ai.apiKey = "local-test"
    config.ai.model = "group"
    config.ai.baseURL = baseURL
    config.ai.chatEnabled = true
    config.dryRun = false
    let initial: RouterConfig = config
    service.start(config: { initial })
    defer { service.stop() }
    precondition(service.isRunning)
    func command(_ text: String, id: Int, user: Int64, bot: Bool = false, anonymous: Bool = false) async throws {
      let input: TGMessage = try message(id: id, user: user, text: text, bot: bot, anonymous: anonymous)
      FileHandle.standardError.write(Data("GroupAI command start \(id) \(text)\n".utf8))
      let handled: Bool = await service.handleCommand(text, message: input, config: config)
      FileHandle.standardError.write(Data("GroupAI command done \(id) handled=\(handled)\n".utf8))
      precondition(handled, "Unhandled group command \(text)")
    }
    try await command("/band", id: 1, user: 8)
    precondition(!service.isBound(-900))
    try await command("/band", id: 2, user: 7)
    precondition(service.isBound(-900))
    try await command("/chat off", id: 3, user: 8)
    precondition(service.settings(for: -900)?.enabled == true)
    try await command("/chat off", id: 4, user: 7)
    precondition(service.settings(for: -900)?.enabled == false)
    try await command("/chat on", id: 5, user: 7)
    precondition(service.settings(for: -900)?.enabled == true)
    config.ownerIds = [7, 8]
    try await command("/unband", id: 6, user: 7, bot: true)
    precondition(service.isBound(-900))
    try await command("/unband", id: 7, user: 7, anonymous: true)
    precondition(service.isBound(-900))
    try await command("/chat off", id: 8, user: 8)
    precondition(service.settings(for: -900)?.enabled == false)
    try await command("/chat on", id: 9, user: 8)
    precondition(service.settings(for: -900)?.enabled == true)
    let prior: [(String, JSONValue)] = GroupAIHarnessURLProtocol.state.snapshot()
    let verified: [Int64] = prior.compactMap { (method: String, params: JSONValue) -> Int64? in
      method == "getChatMember" ? params.objectValue?["user_id"]?.intValue : nil
    }
    precondition(verified == [8, 7, 8, 7, 7])
    let started: Date = Date()
    try await service.receive(message(id: 101, user: 7, text: "小明决定周五发布"), config: config)
    try await service.receive(message(id: 102, user: 8, text: "小红负责审核"), config: config)
    precondition(Date().timeIntervalSince(started) < 0.5)
    precondition(service.snapshots.first?.messageCount == 2)
    let reopened: GroupAIStore = try GroupAIStore(directory: directory)
    precondition(reopened.records[-900]?.messages.count == 2)
    let deliveredFinalBatch: Bool = await GroupAIHarnessURLProtocol.state.waitForEdit("本轮看到2条；流式完成", timeout: 15)
    let requests: [(String, JSONValue)] = GroupAIHarnessURLProtocol.state.snapshot()
    let edits: [String] = requests.compactMap { (method: String, params: JSONValue) -> String? in
      method == "editMessageText" ? params.objectValue?["text"]?.stringValue : nil
    }
    precondition(deliveredFinalBatch, "Expected completed GroupAI SSE output, observed edits \(edits)")
    service.stop()
    print("GroupAIService PASS: verified-admin/empty-owner-denial/bot-anonymous-denial/chat-subcommands/immediate-durability/debounced-whole-batch")
  }

  @MainActor static func workflowChecks(baseURL: String) async throws {
    let configuration: URLSessionConfiguration = .ephemeral
    configuration.protocolClasses = [GroupAIHarnessURLProtocol.self]
    let api: TelegramAPI = TelegramAPI(session: URLSession(configuration: configuration))
    let logs: LogStore = LogStore()
    let root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("group-ai-workflow-\(UUID().uuidString)")
    let schema: Data = try Data(contentsOf: URL(fileURLWithPath: "Resources/RouterPack/routerpack-v2.schema.json"))
    var packData: Data = try Data(contentsOf: URL(fileURLWithPath: "Resources/RouterPack/group-copilot.trplugin.json"))
    guard var rootFields: [String: Any] = try JSONSerialization.jsonObject(with: packData) as? [String: Any],
      var testLimits: [String: Any] = rootFields["limits"] as? [String: Any] else { fatalError("workflow harness pack shape invalid") }
    testLimits["cooldown_seconds"] = 1
    rootFields["limits"] = testLimits
    packData = try JSONSerialization.data(withJSONObject: rootFields, options: [.sortedKeys])
    let pack: RouterWorkflowPack = try RouterWorkflowPack.parse(packData, schema: schema)
    guard let flow: RouterWorkflow = pack.workflows.first(where: { (item: RouterWorkflow) in item.id == "sort" }) else { fatalError("triage workflow missing") }
    let now: Date = Date()
    let currentEvent: GroupAIEvent = GroupAIEvent(chatId: -900, messageId: 190, timestamp: now, receivedAt: now, senderId: 77,
      senderName: "敏感姓名", username: "private_handle", isBot: false, text: "当前缺陷描述", replyToMessageId: 189,
      replyToSenderId: 76, replyToSenderName: "引用姓名", replyToText: "引用中的私密内容", threadId: nil, photoFileId: nil, photoBytes: nil)
    let botEvent: GroupAIEvent = GroupAIEvent(chatId: -900, messageId: 191, timestamp: now, receivedAt: now, senderId: nil,
      senderName: "BotSecretName", username: nil, isBot: true, text: "机器人消息", replyToMessageId: nil,
      replyToSenderId: nil, replyToSenderName: nil, replyToText: nil, threadId: nil, photoFileId: nil, photoBytes: nil)
    let stalePhoto: GroupAIEvent = GroupAIEvent(chatId: -900, messageId: 188, timestamp: now.addingTimeInterval(-90000), receivedAt: now,
      senderId: 75, senderName: "旧成员", username: "old_handle", isBot: false, text: "过期图片", replyToMessageId: nil,
      replyToSenderId: nil, replyToSenderName: nil, replyToText: nil, threadId: nil, photoFileId: "local-only-file-id", photoBytes: 100)
    var policyRecord: GroupAIRecord = GroupAIRecord(chatId: -900, title: "不应出站的群名")
    _ = try policyRecord.append(currentEvent)
    _ = try policyRecord.append(botEvent)
    _ = try policyRecord.append(stalePhoto)
    let projectedEvents: [GroupAIEvent] = GroupAIWorkflowContext.events(record: policyRecord, flow: flow, source: currentEvent, now: now)
    precondition(projectedEvents.map(\.messageId) == [190], "context policy must filter bots and stale events before selection")
    let projectedText: String = try GroupAIWorkflowContext.text(event: currentEvent, flow: flow, selected: projectedEvents)
    for sensitive: String in ["敏感姓名", "private_handle", "sender_id", "username", "引用姓名", "引用中的私密内容", "local-only-file-id", "不应出站的群名"] {
      precondition(!projectedText.contains(sensitive), "context projection leaked \\(sensitive)")
    }
    precondition(projectedText.contains("成员1"))
    let expiredSource: [GroupAIEvent] = GroupAIWorkflowContext.events(record: policyRecord, flow: flow, source: stalePhoto, now: now)
    precondition(!expiredSource.contains(where: { (event: GroupAIEvent) in event.messageId == stalePhoto.messageId }), "filtered source must not be reinserted")
    let library: RouterWorkflowLibrary = try RouterWorkflowLibrary(directory: root.appendingPathComponent("library"), schemaData: schema)
    let packId: String = try library.importPack(packData)
    try library.setApproval(id: packId, chatIds: [-900], enabled: true)
    let service: GroupAIService = GroupAIService(api: api, logs: logs, directory: root.appendingPathComponent("groups"), workflowLibrary: library)
    var config: RouterConfig = RouterConfig()
    config.botToken = "test-token"
    config.ownerIds = [7]
    config.ai.apiKey = "test-key"
    config.ai.model = "group"
    config.ai.baseURL = baseURL
    config.ai.chatEnabled = true
    let configBox: GroupAIHarnessConfig = GroupAIHarnessConfig(config)
    service.start(config: { configBox.value })
    defer { service.stop() }
    let band: TGMessage = try message(id: 201, user: 7, text: "/band")
    let bandHandled: Bool = await service.handleCommand("/band", message: band, config: config)
    precondition(bandHandled)
    precondition(service.isBound(-900))
    let translation: TGMessage = try message(id: 202, user: 8, text: "/tr Bonjour, comment allez-vous ?")
    let translationHandled: Bool = await service.handleCommand("/tr Bonjour, comment allez-vous ?", message: translation, config: config)
    precondition(translationHandled)
    let completed: Bool = await GroupAIHarnessURLProtocol.state.waitForEdit("本轮看到1条；流式完成", timeout: 15)
    precondition(completed, "Authorized RouterPack command must reach SSE and stream a reply")
    let requests: [(String, JSONValue)] = GroupAIHarnessURLProtocol.state.snapshot()
    let translated: Bool = requests.contains { (method: String, params: JSONValue) -> Bool in
      method == "sendMessage" && params.objectValue?["chat_id"]?.intValue == -900 && params.objectValue?["reply_parameters"]?.objectValue?["message_id"]?.intValue == 202
    }
    precondition(translated, "Workflow output must stay in its approved chat and reply to its source")
    do { try await Task.sleep(nanoseconds: 3_100_000_000) } catch { throw CancellationError() }
    configBox.value.ai.model = "group-structured"
    let triage: TGMessage = try message(id: 203, user: 8, text: "/triage 新增报错没有校验")
    let triageHandled: Bool = await service.handleCommand("/triage 新增报错没有校验", message: triage, config: configBox.value)
    precondition(triageHandled)
    let structuredReply: JSONValue? = await GroupAIHarnessURLProtocol.state.waitForReply(203, timeout: 15)
    precondition(structuredReply?.objectValue?["text"]?.stringValue == "分类 bug；建议补充输入校验。", "only the validated JSON result may enter the next step")
    let successfulRequests: [JSONValue] = try await fixtureRequests(baseURL).filter { (item: JSONValue) in item.objectValue?["model"]?.stringValue == "group-structured" }
    precondition(successfulRequests.count == 2)
    let firstMessages: [JSONValue] = successfulRequests[0].objectValue?["messages"]?.arrayValue ?? []
    let allPromptText: String = firstMessages.compactMap { (item: JSONValue) in item.objectValue?["content"]?.stringValue }.joined(separator: "\n")
    for privateValue: String in ["成员8", "xiaoming", "sender_id", "username", "隔离服务测试", "-900"] {
      precondition(!allPromptText.contains(privateValue), "workflow context policy leaked \\(privateValue)")
    }
    precondition(allPromptText.contains("成员1") && allPromptText.contains("身份已按本次运行匿名化"))
    let secondMessages: [JSONValue] = successfulRequests[1].objectValue?["messages"]?.arrayValue ?? []
    let intermediate: String? = secondMessages.first(where: { (item: JSONValue) in item.objectValue?["role"]?.stringValue == "assistant" })?.objectValue?["content"]?.stringValue
    precondition(intermediate == "{\"category\":\"bug\",\"reason\":\"缺少输入校验\"}", "next step must receive validated JSON")
    do { try await Task.sleep(nanoseconds: 3_100_000_000) } catch { throw CancellationError() }
    configBox.value.ai.model = "group-structured-invalid"
    let invalid: TGMessage = try message(id: 204, user: 8, text: "/triage 这个输入不合法")
    let invalidHandled: Bool = await service.handleCommand("/triage 这个输入不合法", message: invalid, config: configBox.value)
    precondition(invalidHandled)
    let invalidDeadline: Date = Date().addingTimeInterval(20)
    var rejected: Bool = false
    while Date() < invalidDeadline {
      if service.snapshots.first(where: { (snapshot: GroupAISnapshot) in snapshot.chatId == -900 })?.lastError.isEmpty == false {
        rejected = true
        break
      }
      do { try await Task.sleep(nanoseconds: 50_000_000) } catch { break }
    }
    precondition(rejected, "invalid JSON must reach the service rejection path")
    let invalidRequests: [JSONValue] = try await fixtureRequests(baseURL).filter { (item: JSONValue) in item.objectValue? ["model"]?.stringValue == "group-structured-invalid" }
    precondition(invalidRequests.count == 1, "invalid JSON must stop before the next model step")
    let invalidReply: JSONValue? = await GroupAIHarnessURLProtocol.state.waitForReply(204, timeout: 0.4)
    precondition(invalidReply == nil, "invalid JSON must not publish any output")
    print("RouterPack v2 service PASS: same-chat streaming, policy projection, validated JSON handoff and fail-closed output")
  }

  @MainActor static func main() async throws {
    if CommandLine.arguments.contains("--workflow-only") {
      guard CommandLine.arguments.count == 3, let url: URL = URL(string: CommandLine.arguments[1]),
        url.host == "127.0.0.1", url.path == "/v1" else { fatalError("Expected loopback fixture URL and --workflow-only") }
      try await workflowChecks(baseURL: CommandLine.arguments[1])
      return
    }
    precondition(!GroupAIPermission.canManage(userId: 7, ownerIds: [], verifiedStatus: nil))
    precondition(!GroupAIPermission.canManage(userId: nil, ownerIds: [], verifiedStatus: "administrator"))
    precondition(!GroupAIPermission.canManage(userId: 7, ownerIds: [], verifiedStatus: "member"))
    precondition(GroupAIPermission.canManage(userId: 7, ownerIds: [7], verifiedStatus: nil))
    precondition(GroupAIPermission.canManage(userId: 7, ownerIds: [], verifiedStatus: "creator"))
    var first: GroupAIRecord = GroupAIRecord(chatId: -10, title: "群一")
    var second: GroupAIRecord = GroupAIRecord(chatId: -20, title: "群二")
    try check(try first.append(event()))
    try check(!(try first.append(event())))
    _ = try second.append(event(chatId: -20, text: "群二秘密"))
    fails { _ = try first.append(event(chatId: -20)) }
    precondition(!first.messages.map(\.text).joined().contains("群二秘密"))
    try check(try GroupAIDecision.parse("{\"action\":\"reply\",\"message_id\":1,\"user_id\":7}", chatId: -10, messages: first.messages) == .reply(1))
    fails { _ = try GroupAIDecision.parse("{\"action\":\"reply\",\"message_id\":2}", chatId: -10, messages: first.messages) }
    fails { _ = try GroupAIDecision.parse("{\"action\":\"reply\",\"message_id\":1,\"user_id\":8}", chatId: -10, messages: first.messages) }
    fails { _ = try GroupAIDecision.parse("{\"action\":\"say\",\"chat_id\":-20}", chatId: -10, messages: first.messages) }
    fails { _ = try GroupAIDecision.parse("{\"action\":\"reply\",\"message_id\":1}", chatId: -20, messages: first.messages) }
    var directive: GroupAIDirectiveParser = GroupAIDirectiveParser(chatId: -10, messages: first.messages)
    try check(try directive.append("{\"action\":\"rep") == "")
    try check(try directive.append("ly\",\"message_id\":1}\n你好") == "你好")
    try check(try directive.append("世界") == "世界")
    try directive.finish()
    precondition(directive.decision == .reply(1))
    let long: String = String(repeating: "👨‍👩‍👧‍👦汉字🇨🇳e\u{301}", count: 1500)
    let chunks: [String] = GroupAIText.chunks(long)
    precondition(chunks.joined() == long && chunks.allSatisfy { (text: String) -> Bool in text.utf16.count <= 4096 })
    var ai: AIConfig = AIConfig()
    var settings: GroupAISettings = GroupAISettings()
    ai.model = "gpt-4o-mini"
    precondition(GroupAIModelPolicy.inputBudget(config: ai, settings: settings) < 128000)
    ai.model = "unknown-provider-model"
    precondition(GroupAIModelPolicy.inputBudget(config: ai, settings: settings) < 16384)
    settings.contextTokenLimit = 372000
    ai.model = "gpt-4.1"
    precondition(GroupAIModelPolicy.inputBudget(config: ai, settings: settings) <= 372000)
    precondition(GroupAIModelPolicy.supportsVision(model: "gpt-4o-mini"))
    precondition(!GroupAIModelPolicy.supportsVision(model: "unknown"))
    precondition(GroupAIModelPolicy.supportsVision(model: "unknown", override: .enabled))
    precondition(!GroupAIModelPolicy.supportsVision(model: "gpt-4o", override: .disabled))
    for id: Int in 2...30 { _ = try first.append(event(id: id, text: String(repeating: "内容", count: 30))) }
    let plan: GroupAICompactionPlan = try GroupAICompaction.plan(record: first, inputBudget: 12000, force: true)!
    precondition(plan.source.contains("小明") && plan.source.contains("周五") && plan.messageIds.count < first.messages.count)
    let count: Int = first.messages.count
    fails { try first.applySummary("", replacing: plan.messageIds, maximumTokens: plan.maximumSummaryTokens) }
    precondition(first.messages.count == count)
    try first.applySummary("小明决定周五发布，小红负责复核；来自消息1。", replacing: plan.messageIds, maximumTokens: plan.maximumSummaryTokens)
    precondition(first.summary.contains("小红") && first.messages.count == count - plan.messageIds.count)
    let directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("group-ai-harness-\(UUID().uuidString)")
    let store: GroupAIStore = try GroupAIStore(directory: directory)
    try store.save(GroupAIRecord(chatId: -10, title: "群一"))
    try store.save(second)
    try check(try store.ingest(event()))
    try check(!(try store.ingest(event())))
    let reopened: GroupAIStore = try GroupAIStore(directory: directory)
    precondition(reopened.records[-10]?.messages.count == 1 && reopened.records[-20]?.messages.first?.text == "群二秘密")
    let transport: GroupAIHarnessTransport = GroupAIHarnessTransport()
    let output: GroupAIOutput = GroupAIOutput(api: transport, token: "test", chatId: -10, replyId: 1, threadId: nil, interval: 0, allowed: { true })
    try await output.append("你")
    let earlyCalls: [(String, JSONValue)] = await transport.calls
    precondition(earlyCalls.count == 1 && earlyCalls[0].0 == "sendMessage")
    try await output.append("好" + long)
    try await output.finish()
    let delivered: [(Int, String)] = await output.delivered()
    precondition(delivered.map { (item: (Int, String)) -> String in item.1 }.joined() == "你好" + long)
    let calls: [(String, JSONValue)] = await transport.calls
    precondition(calls.contains { (entry: (String, JSONValue)) -> Bool in entry.0 == "editMessageText" })
    for entry: (String, JSONValue) in calls {
      precondition(entry.1.objectValue?["chat_id"]?.intValue == -10)
      if entry.0 == "sendMessage" { precondition(entry.1.objectValue?["reply_parameters"]?.objectValue?["message_id"]?.intValue == 1) }
    }
    let limited: GroupAIHarnessTransport = GroupAIHarnessTransport()
    await limited.enableRateLimit()
    let rateOutput: GroupAIOutput = GroupAIOutput(api: limited, token: "test", chatId: -10, replyId: nil, threadId: nil, interval: 0, allowed: { true })
    let rateStart: Date = Date()
    try await rateOutput.append("限流测试")
    precondition(Date().timeIntervalSince(rateStart) >= 0.95)
    print("GroupAIHarness PASS: isolation/permission/directives/budget/compaction/durable-reopen/UTF16/incremental-output/429")
    #if GROUP_AI_SERVICE_HARNESS
    guard CommandLine.arguments.count == 2, let url: URL = URL(string: CommandLine.arguments[1]),
          let port: Int = url.port, (1...65535).contains(port),
          CommandLine.arguments[1] == "http://127.0.0.1:\(port)/v1" else { fatalError("Expected loopback fixture URL") }
    try await serviceChecks(baseURL: CommandLine.arguments[1])
    try await workflowChecks(baseURL: CommandLine.arguments[1])
    #endif
  }
}
