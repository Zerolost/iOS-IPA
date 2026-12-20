import Foundation

actor RouterPackMockTransport: RouterPackTransport {
  var pages: [Data] = []
  var actions: [String] = []
  var texts: [String] = []
  var copies: [[Int]] = []
  var targets: [Int64] = []
  var fetches: [String] = []
  var calendar: Data? = nil
  var nextId: Int = 1000
  private var beforeCopy: (@Sendable () async throws -> Void)?
  private var beforePage: (@Sendable () async throws -> Void)?

  func interceptNextPage(_ operation: @escaping @Sendable () async throws -> Void) {
    beforePage = operation
  }

  func interceptNextCopy(_ operation: @escaping @Sendable () async throws -> Void) {
    beforeCopy = operation
  }

  func configure(pages: [Data] = [], actions: [String] = [], calendar: Data? = nil) {
    self.pages = pages
    self.actions = actions
    self.calendar = calendar
  }

  func fetch(_ url: URL, approvedHosts: Set<String>) async throws -> Data {
    guard approvedHosts.contains(url.host ?? "") else { throw RouterPackRuntimeError.invalid("host not approved") }
    fetches.append(url.absoluteString)
    if url.host != "xiaopeng66.github.io" {
      if let calendar: Data = calendar { return calendar }
      throw RouterPackRuntimeError.invalid("offline calendar")
    }
    if let operation: @Sendable () async throws -> Void = beforePage {
      beforePage = nil
      try await operation()
    }
    guard !pages.isEmpty else { throw RouterPackRuntimeError.invalid("no page") }
    return pages.count == 1 ? pages[0] : pages.removeFirst()
  }

  private func result(_ count: Int) throws -> [Int] {
    let action: String = actions.isEmpty ? "ok" : actions.removeFirst()
    switch action {
    case "retry": throw RouterPackDeliveryError.retryable(retryAfter: 120)
    case "reject": throw RouterPackDeliveryError.rejected("protected content")
    case "ambiguous": throw RouterPackDeliveryError.ambiguous("timeout after dispatch")
    case "unknown": throw URLError(.timedOut)
    case "partial": return []
    default:
      let ids: [Int] = Array(nextId..<(nextId + count))
      nextId += count
      return ids
    }
  }

  func sendText(_ text: String, to chatId: Int64) async throws -> [Int] {
    texts.append(text)
    targets.append(chatId)
    return try result(1)
  }

  func copyMessages(from chatId: Int64, messageIds: [Int], to targetChatId: Int64) async throws -> [Int] {
    guard chatId != targetChatId else { throw RouterPackRuntimeError.invalid("origin echo") }
    copies.append(messageIds)
    targets.append(targetChatId)
    if let operation: @Sendable () async throws -> Void = beforeCopy {
      beforeCopy = nil
      try await operation()
    }
    return try result(messageIds.count)
  }

  func counts() -> (Int, Int) { (texts.count, copies.count) }
  func sentTexts() -> [String] { texts }
  func sentCopies() -> [[Int]] { copies }
}

@main
struct RouterPackRuntimeHarness {
  static var checks: Int = 0
  static let root: String = "/var/minis/workspace/telegram-router-mcp"
  static let hosts: Set<String> = ["xiaopeng66.github.io"]
  static let bindings: RouterPackBindings = RouterPackBindings(primaryChat: nil, channels: [-1001, -1002])

  static func expect(_ condition: Bool, _ label: String) throws {
    guard condition else { throw RouterPackRuntimeError.invalid("FAIL: \(label)") }
    checks += 1
    print("PASS: \(label)")
  }

  static func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

  static func document(version: String = "1.0.0", messageLimit: Int? = nil, sources: String = "all") throws -> RouterPackDocument {
    let directory: String = root + "/else/router-plugin/RouterPack-ai-welfare-1.0.0/routerpack/"
    let data: Data = try Data(contentsOf: URL(fileURLWithPath: directory + "ai-welfare.trplugin.json"))
    var object: [String: Any] = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    object["version"] = version
    if let messageLimit: Int = messageLimit {
      var message: [String: Any] = object["message"] as! [String: Any]
      message["max_utf16"] = messageLimit
      object["message"] = message
    }
    if sources != "all" {
      object["sources"] = (object["sources"] as! [[String: Any]]).filter { $0["kind"] as? String == sources }
    }
    return try RouterPackImporter.parse(JSONSerialization.data(withJSONObject: object), schemaData: Data(contentsOf: URL(fileURLWithPath: directory + "routerpack-v1.schema.json")))
  }

  static func page(_ ids: [String], title: String = "题目 ] [ \\\" 🧪", urlSuffix: String = "") throws -> Data {
    let values: [[String: Any]] = ids.map { ["id": $0, "title": title + $0, "url": "https://example.org/" + $0 + urlSuffix, "source": "linux_new", "tags": ["free"]] }
    let json: String = String(data: try JSONSerialization.data(withJSONObject: values), encoding: .utf8)!
    return Data(("<script>const cards=" + json + ";neverExecute()</script>").utf8)
  }

  static func runtime(_ name: String, transport: RouterPackMockTransport, document: RouterPackDocument? = nil) async throws -> (RouterPackRuntime, URL) {
    let directory: URL = FileManager.default.temporaryDirectory.appendingPathComponent("routerpack-harness-" + name + "-" + UUID().uuidString)
    let runtime: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: transport)
    try await runtime.install(document ?? Self.document(), bindings: bindings, activate: true, approvedHosts: hosts)
    return (runtime, directory)
  }

  static func testWebsite() async throws {
    let mock: RouterPackMockTransport = RouterPackMockTransport()
    let first: Data = try page(["old"])
    let second: Data = try page(["old", "new"])
    await mock.configure(pages: [first, second])
    let (runtime, directory): (RouterPackRuntime, URL) = try await Self.runtime("web", transport: mock)
    let now: Date = date("2027-01-04T02:05:00Z")
    try await runtime.tick(now: now)
    try expect(await mock.counts().0 == 0, "first nonempty fetch establishes baseline only")
    try await runtime.tick(now: now.addingTimeInterval(3600))
    let sent: [String] = await mock.sentTexts()
    try expect(sent.count == 2, "website event independently reaches two targets")
    try expect(sent.allSatisfy { !$0.contains("存档") && $0.contains("https://example.org/new") && $0.contains("[linux]") }, "source grouping complete URL and no unacknowledged archive footer")
    try expect(await runtime.snapshot().pendingCount == 0, "all target receipts settle input")
    let restored: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: mock)
    try await restored.install(Self.document(version: "1.0.1"), bindings: bindings, activate: true, approvedHosts: hosts)
    try await restored.tick(now: now.addingTimeInterval(7200))
    try expect(await mock.counts().0 == 2, "restart and same-ID hot update never replay seen")
    let snapshot: RouterPackSnapshot = await restored.snapshot()
    try expect(snapshot.deliveries.count == 2 && snapshot.deliveries.allSatisfy { !$0.acknowledgementIds.isEmpty }, "durable per-target ACK IDs remain across update")
    do {
      try await restored.install(Self.document(), bindings: RouterPackBindings(), activate: true, approvedHosts: hosts)
      try expect(false, "invalid bindings rejected")
    } catch { try expect(await restored.snapshot().document?.version == "1.0.1", "failed install preserves previous document") }
    do {
      try await restored.install(Self.document(), bindings: bindings, activate: true, approvedHosts: ["evil.example"])
      try expect(false, "unapproved URL rejected")
    } catch { try expect(await restored.snapshot().document?.version == "1.0.1", "host approval failure is atomic") }
  }

  static func testScannerFormatter() throws {
    let config: RouterPackRuntimeConfiguration = try RouterPackRuntimeConfiguration(document: document(), bindings: bindings, approvedHosts: hosts)
    let cards: [RouterPackCard] = try RouterPackCardScanner.cards(page(["x"]), source: config.websites[0])
    try expect(cards.count == 1 && cards[0].title.contains("] ["), "JSON scanner handles brackets escaped quotes and emoji inside strings")
    for bad in ["const cards=[];", "const cards=(()=>[])();", "const cards=[{\"id\":\"a\"}"] {
      do { _ = try RouterPackCardScanner.cards(Data(bad.utf8), source: config.websites[0]); try expect(false, "invalid scanner input") }
      catch { try expect(true, "empty executable or incomplete cards rejected") }
    }
    let title: String = RouterPackFormatter.title(String(repeating: "🧪", count: 40), limit: 60)
    try expect(title.utf16.count <= 60 && title.hasSuffix("…") && !title.contains("�"), "title truncation respects UTF16 surrogate boundaries")
    let values: [RouterPackCard] = (0..<15).map { RouterPackCard(id: String($0), source: "s", title: String(repeating: "🧪", count: 40), url: "https://example.org/\($0)" + String(repeating: "q", count: 190), tags: []) }
    let chunks: [String] = try RouterPackFormatter.chunks(values, plan: config.message, headerKind: "merged", now: Date())
    try expect(chunks.count > 1 && chunks.allSatisfy { $0.utf16.count <= 3500 }, "chunk limits count complete headers and UTF16")
    try expect(values.allSatisfy { card in chunks.filter { $0.contains(card.url) }.count == 1 }, "all complete entries appear exactly once with intact URLs")
    try expect(!config.accepts(source: "other", tags: [], text: "x") == false, "empty filters impose no restrictions")
  }

  static func testDelivery() async throws {
    let now: Date = date("2027-01-04T02:10:00Z")
    let doc: RouterPackDocument = try document(sources: "telegram_channels")
    let mock: RouterPackMockTransport = RouterPackMockTransport()
    await mock.configure(actions: ["retry", "ok"])
    let (runtime, _): (RouterPackRuntime, URL) = try await Self.runtime("retry", transport: mock, document: doc)
    let event: RouterPackChannelEvent = RouterPackChannelEvent(chatId: -1001, messageIds: [1], text: "post", receivedAt: now)
    try await runtime.ingest(event)
    try await runtime.ingest(event)
    try expect(await runtime.snapshot().pendingCount == 1, "durable duplicate ingestion is idempotent")
    try await runtime.tick(now: now)
    try expect(await mock.counts().1 == 1, "origin channel is skipped")
    try await runtime.tick(now: now.addingTimeInterval(119))
    try expect(await mock.counts().1 == 1, "429 retry_after prevents early retry")
    try await runtime.tick(now: now.addingTimeInterval(121))
    let retried: RouterPackSnapshot = await runtime.snapshot()
    try expect(await mock.counts().1 == 2 && retried.pendingCount == 0, "definite unsent retry succeeds once due")
    try await runtime.ingest(RouterPackChannelEvent(chatId: -1002, messageIds: [1000], text: "echo", receivedAt: now))
    try expect(await runtime.snapshot().pendingCount == 0, "recorded output echo never enters relay queue")
    for action in ["ambiguous", "unknown", "reject", "partial"] {
      let transport: RouterPackMockTransport = RouterPackMockTransport()
      await transport.configure(actions: [action])
      let (subject, _): (RouterPackRuntime, URL) = try await Self.runtime(action, transport: transport, document: doc)
      try await subject.ingest(event)
      try await subject.tick(now: now)
      try await subject.tick(now: now.addingTimeInterval(400))
      let paused: RouterPackSnapshot = await subject.snapshot()
      try expect(await transport.counts().1 == 1 && paused.pausedCount == 1, "\(action) pauses or permanently fails without automatic resend")
    }
  }

  static func testAlbumsQuietOverflowRecovery() async throws {
    let doc: RouterPackDocument = try document(sources: "telegram_channels")
    let now: Date = date("2027-01-04T02:10:00Z")
    let mock: RouterPackMockTransport = RouterPackMockTransport()
    let (runtime, directory): (RouterPackRuntime, URL) = try await Self.runtime("album", transport: mock, document: doc)
    try await runtime.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [11], mediaGroupId: "album", receivedAt: now))
    try await runtime.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [12], mediaGroupId: "album", receivedAt: now.addingTimeInterval(1)))
    let restored: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: mock)
    try await restored.tick(now: now.addingTimeInterval(2))
    try expect(await mock.counts().1 == 0, "album assembly survives restart and waits debounce")
    try await restored.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [12], mediaGroupId: "album", receivedAt: now.addingTimeInterval(2)))
    try await restored.tick(now: now.addingTimeInterval(3))
    try expect(await mock.sentCopies() == [[11, 12]], "duplicate album member does not reset deadline or split native copy")
    do {
      try await restored.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [13], mediaGroupId: "album", receivedAt: now.addingTimeInterval(4)))
      try expect(false, "late album member pauses")
    } catch { try expect(await restored.snapshot().pausedCount > 0, "late album member requires review not partial resend") }
    let quiet: Date = date("2027-01-03T17:00:00Z")
    let quietMock: RouterPackMockTransport = RouterPackMockTransport()
    let (quietRuntime, _): (RouterPackRuntime, URL) = try await Self.runtime("quiet", transport: quietMock, document: doc)
    try await quietRuntime.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [20], receivedAt: quiet))
    try await quietRuntime.tick(now: quiet)
    try expect(await quietMock.counts().1 == 0, "weekday quiet persists without sending")
    try await quietRuntime.tick(now: date("2027-01-03T22:10:00Z"))
    try expect(await quietMock.counts().1 == 0, "quiet backlog waits until flush without new input")
    try await quietRuntime.tick(now: date("2027-01-04T00:00:00Z"))
    try expect(await quietMock.counts().1 == 1, "resume after flush catches up without new posts")
    try expect(await quietRuntime.snapshot().calendarDegraded, "three failed calendars visibly degrade to weekdays")
    let cappedMock: RouterPackMockTransport = RouterPackMockTransport()
    let (_, cappedDirectory): (RouterPackRuntime, URL) = try await Self.runtime("cap", transport: cappedMock, document: doc)
    let cappedStore: RouterPackRuntimeStore = try RouterPackRuntimeStore(directory: cappedDirectory)
    var cappedState: RouterPackStoredRuntime = try cappedStore.load()
    guard var cappedPack: RouterPackStoredPack = cappedState.packs[doc.id] else { throw RouterPackRuntimeError.invalid("missing capped pack") }
    for index: Int in 1...200 {
      let id: String = "channel:telegram:-1001:m:\(index)"
      cappedPack.inputs[id] = RouterPackInput(id: id, sourceId: "telegram", receivedAt: quiet, targets: [-1002], card: nil, messagePlan: nil, originChat: -1001, messageIds: [index])
    }
    cappedState.packs[doc.id] = cappedPack
    try cappedStore.save(cappedState)
    let capRestored: RouterPackRuntime = try RouterPackRuntime(directory: cappedDirectory, transport: cappedMock)
    do {
      try await capRestored.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [201], receivedAt: quiet))
      try expect(false, "overflow throws")
    } catch { try expect(await capRestored.snapshot().pendingCount == 200, "queue max200 pauses without eviction") }
    try expect(await capRestored.snapshot().ingestionPaused, "overflow pause and all pending survive restart")
    let crashMock: RouterPackMockTransport = RouterPackMockTransport()
    await crashMock.configure(actions: ["retry"])
    let (crash, crashDirectory): (RouterPackRuntime, URL) = try await Self.runtime("crash", transport: crashMock, document: doc)
    try await crash.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [400], receivedAt: now))
    try await crash.tick(now: now)
    let store: RouterPackRuntimeStore = try RouterPackRuntimeStore(directory: crashDirectory)
    var state: RouterPackStoredRuntime = try store.load()
    state.packs["ai-welfare"]!.batches[0].parts[0].status = .inFlight
    try store.save(state)
    let recovered: RouterPackRuntime = try RouterPackRuntime(directory: crashDirectory, transport: crashMock)
    try await recovered.tick(now: now.addingTimeInterval(500))
    let snapshot: RouterPackSnapshot = await recovered.snapshot()
    try expect(snapshot.deliveries[0].status == "review" && snapshot.deliveries[0].attempts == 1, "inflight crash recovery becomes review without retry")
  }

  static func testReentrantDelivery() async throws {
    let now: Date = date("2027-01-04T02:10:00Z")
    let doc: RouterPackDocument = try document(sources: "telegram_channels")
    let mock: RouterPackMockTransport = RouterPackMockTransport()
    let (runtime, directory): (RouterPackRuntime, URL) = try await Self.runtime("reentry", transport: mock, document: doc)
    let store: RouterPackRuntimeStore = try RouterPackRuntimeStore(directory: directory)
    for message in 1...4 {
      let ids: [Int] = message == 2 ? [2, 20] : [message]
      try await runtime.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: ids, mediaGroupId: message == 2 ? "late" : nil, receivedAt: now.addingTimeInterval(TimeInterval(message))))
    }
    let due: Date = now.addingTimeInterval(10)
    await mock.interceptNextCopy {
      let disk: RouterPackStoredRuntime = try store.load()
      try expect(disk.packs[doc.id]?.batches.first?.parts.first?.status == .inFlight, "first send already durable before transport")
      try await runtime.tick(now: due)
      do {
        try await runtime.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [21], mediaGroupId: "late", receivedAt: due))
        throw RouterPackRuntimeError.storage("late member accepted")
      } catch RouterPackRuntimeError.invalid { }
      await mock.interceptNextCopy { try await runtime.disable() }
    }
    try await runtime.tick(now: due)
    let paused: RouterPackSnapshot = await runtime.snapshot()
    try expect(await mock.sentCopies() == [[1], [3]], "nested tick does not resend; changed album is skipped and disable stops remaining work")
    try expect(!paused.enabled && paused.deliveries.map { $0.status } == ["acknowledged", "review", "acknowledged", "ready"], "ACK survives concurrent disable without losing late album review")
    let restored: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: mock)
    try expect(await restored.snapshot().enabled == false, "concurrent disable persisted")
    try await restored.install(document(version: "1.0.1", sources: "telegram_channels"), bindings: bindings, activate: true, approvedHosts: hosts)
    try await restored.tick(now: due)
    try expect(await mock.sentCopies() == [[1], [3], [4]], "same-ID update replays neither acknowledged nor paused deliveries")
  }

  static func testIdlePersistence() async throws {
    let now: Date = date("2027-01-04T02:10:00Z")
    let doc: RouterPackDocument = try document(sources: "telegram_channels")
    let mock: RouterPackMockTransport = RouterPackMockTransport()
    let (runtime, directory): (RouterPackRuntime, URL) = try await Self.runtime("idle", transport: mock, document: doc)
    let store: RouterPackRuntimeStore = try RouterPackRuntimeStore(directory: directory)
    try await runtime.tick(now: now)
    var state: RouterPackStoredRuntime = try store.load()
    state.packs[doc.id]?.calendarDegraded = false
    state.packs[doc.id]?.overflowed = true
    try store.save(state)
    let restored: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: mock)
    try await restored.tick(now: now)
    let changed: RouterPackStoredPack? = try store.load().packs[doc.id]
    try expect(changed?.calendarDegraded == true && changed?.overflowed == false, "calendar degradation and stale overflow correction persist without new work")
    let file: URL = store.file
    let handle: FileHandle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    let previous: NSNumber? = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
    try await restored.tick(now: now.addingTimeInterval(2))
    let current: NSNumber? = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? NSNumber
    try expect(previous != nil && previous == current, "no atomic rewrite on unchanged idle tick in calendar cooldown")
    await mock.configure(calendar: Data(#"{"days":[{"date":"2027-01-04","isOffDay":false}]}"#.utf8))
    try await restored.tick(now: now.addingTimeInterval(3600))
    let refreshed: RouterPackStoredPack? = try store.load().packs[doc.id]
    try expect(refreshed?.calendarDegraded == false && refreshed?.calendarAttempt == now.addingTimeInterval(3600), "calendar retries exactly at cooldown expiry and persists recovery")
    try await restored.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [90], mediaGroupId: "solo", receivedAt: now.addingTimeInterval(3600)))
    try await restored.tick(now: now.addingTimeInterval(3660))
    let reopened: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: mock)
    try expect(await reopened.snapshot().reviewInputs.count == 1, "expired single album member persists review without a send")
    try expect(await mock.counts().1 == 0, "idle and incomplete album never send")
  }

  static func testFetchReentry() async throws {
    let now: Date = date("2027-01-04T02:10:00Z")
    let mock: RouterPackMockTransport = RouterPackMockTransport()
    let (runtime, directory): (RouterPackRuntime, URL) = try await Self.runtime("fetch", transport: mock)
    await mock.interceptNextPage {
      try await runtime.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [51], receivedAt: now))
    }
    do {
      try await runtime.tick(now: now)
      try expect(false, "fetch failure must propagate")
    } catch RouterPackRuntimeError.invalid(let reason) {
      try expect(reason == "no page", "original fetch error propagates after delivery")
    }
    try expect(await mock.sentCopies() == [[51]], "failed fetch still processes input arriving during await")
    await mock.configure(pages: [try page(["seed"]), try page(["oversize"], urlSuffix: String(repeating: "x", count: 3600))])
    await mock.interceptNextPage {
      try await runtime.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [52], receivedAt: now))
    }
    try await runtime.tick(now: now)
    try expect(await mock.sentCopies() == [[51], [52]], "successful fetch sees newly ingested input and no duplicates")
    try await runtime.tick(now: now.addingTimeInterval(3600))
    let restored: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: mock)
    let review: [RouterPackInputSnapshot] = await restored.snapshot().reviewInputs
    try expect(review.count == 1 && review[0].error.contains("URL"), "oversize entry alone is paused durably, never truncated")
    try await restored.discardInput(review[0].id)
    try expect(await restored.snapshot().pendingCount == 0, "explicit discard still clears pending work")
  }

  static func testStorageFault() async throws {
    let now: Date = date("2027-01-04T02:10:00Z")
    let doc: RouterPackDocument = try document(sources: "telegram_channels")
    let mock: RouterPackMockTransport = RouterPackMockTransport()
    let (runtime, directory): (RouterPackRuntime, URL) = try await Self.runtime("fault", transport: mock, document: doc)
    let store: RouterPackRuntimeStore = try RouterPackRuntimeStore(directory: directory)
    do {
      try await runtime.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [0], receivedAt: now))
      try expect(false, "illegal ID must throw")
    } catch RouterPackRuntimeError.invalid {
      let pack: RouterPackStoredPack? = try store.load().packs[doc.id]
      try expect(pack?.lastError.contains("消息 ID") == true && pack?.pendingCount == 0, "invalid ID diagnosis survives on disk without phantom work")
    }
    try await runtime.ingest(RouterPackChannelEvent(chatId: -1001, messageIds: [60], receivedAt: now))
    let moved: URL = directory.appendingPathExtension("offline")
    await mock.interceptNextCopy { try FileManager.default.moveItem(at: directory, to: moved) }
    for _ in 0..<2 {
      do {
        try await runtime.tick(now: now)
        try expect(false, "storage fault must propagate")
      } catch RouterPackRuntimeError.storage {
        try expect(await runtime.snapshot().ingestionPaused, "failed ACK write blocks ingestion and subsequent ticks")
      }
    }
    let recovered: RouterPackRuntime = try RouterPackRuntime(directory: moved, transport: mock)
    try await recovered.tick(now: now)
    try expect(await recovered.snapshot().deliveries.first?.status == "review", "lost durable ACK reopens in review")
    try expect(await mock.sentCopies() == [[60]], "storage failure and recovery do not resend")
    let damaged: Data = Data("{invalid".utf8)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try damaged.write(to: store.file, options: .withoutOverwriting)
    do {
      _ = try RouterPackRuntime(directory: directory, transport: mock)
      try expect(false, "corrupt storage must fail to load")
    } catch is DecodingError {
      try expect(try Data(contentsOf: store.file) == damaged, "corrupt storage is never silently reset")
    }
  }

  static func testChunkOrder() async throws {
    let now: Date = date("2027-01-04T02:10:00Z")
    let mock: RouterPackMockTransport = RouterPackMockTransport()
    let (runtime, directory): (RouterPackRuntime, URL) = try await Self.runtime("chunks", transport: mock)
    let longPage: Data = try page(["x", "y"], urlSuffix: String(repeating: "a", count: 1800))
    await mock.configure(pages: [try page(["baseline"]), longPage], actions: ["retry"])
    try await runtime.tick(now: now)
    try await runtime.tick(now: now.addingTimeInterval(3600))
    let pending: RouterPackSnapshot = await runtime.snapshot()
    try expect(pending.deliveries.map { $0.attempts } == [1, 0, 1, 1], "retry blocks subsequent chunks only on the same target")
    let restored: RouterPackRuntime = try RouterPackRuntime(directory: directory, transport: mock)
    try await restored.tick(now: now.addingTimeInterval(3721))
    let done: RouterPackSnapshot = await restored.snapshot()
    try expect(done.pendingCount == 0 && done.deliveries.map { $0.attempts } == [2, 1, 1, 1], "after restart a successful retry releases the next chunk in order")
    try expect(await mock.targets == [-1002, -1001, -1001, -1002, -1002], "other target is never resent")
  }

  static func main() async throws {
    try testScannerFormatter()
    try await testChunkOrder()
    try await testWebsite()
    try await testDelivery()
    try await testAlbumsQuietOverflowRecovery()
    try await testReentrantDelivery()
    try await testFetchReentry()
    try await testStorageFault()
    try await testIdlePersistence()
    print("RouterPackRuntimeHarness: \(checks) assertions passed; no live HTTP/Telegram calls")
  }
}
