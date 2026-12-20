import Foundation

actor RouterPackRuntime {
  private let transport: any RouterPackTransport
  private let store: RouterPackRuntimeStore
  private var state: RouterPackStoredRuntime
  private var processing: Bool = false
  private var generation: UUID = UUID()
  private var storageFault: String = ""

  init(directory: URL, transport: any RouterPackTransport) throws {
    self.transport = transport
    let store: RouterPackRuntimeStore = try RouterPackRuntimeStore(directory: directory)
    self.store = store
    var loaded: RouterPackStoredRuntime = try store.load()
    var recovered: Bool = false
    for id in Array(loaded.packs.keys) {
      guard var pack: RouterPackStoredPack = loaded.packs[id] else { continue }
      for batchIndex in pack.batches.indices {
        for partIndex in pack.batches[batchIndex].parts.indices where pack.batches[batchIndex].parts[partIndex].status == .inFlight {
          pack.batches[batchIndex].parts[partIndex].status = .review
          pack.batches[batchIndex].parts[partIndex].error = "上次进程在发送中终止；结果未知，禁止自动重试。"
          pack.lastError = "存在发送中断回执，需人工核对。"
          recovered = true
        }
      }
      loaded.packs[id] = pack
    }
    if recovered { try store.save(loaded) }
    self.state = loaded
  }

  func install(_ document: RouterPackDocument, bindings: RouterPackBindings, activate: Bool, approvedHosts: Set<String>) async throws {
    try healthy()
    _ = try RouterPackRuntimeConfiguration(document: document, bindings: bindings, approvedHosts: approvedHosts)
    var candidate: RouterPackStoredRuntime = state
    if let oldId: String = candidate.activeId, oldId != document.id { candidate.packs[oldId]?.enabled = false }
    var pack: RouterPackStoredPack = candidate.packs[document.id] ?? RouterPackStoredPack(document: document, bindings: bindings, approvedHosts: approvedHosts, enabled: false, enabledSince: Date())
    if !pack.enabled && activate { pack.enabledSince = Date() }
    pack.document = document
    pack.bindings = bindings
    pack.approvedHosts = Set(approvedHosts.map { $0.lowercased() })
    pack.enabled = activate
    candidate.packs[document.id] = pack
    candidate.activeId = document.id
    try commit(candidate)
    generation = UUID()
  }

  func disable() async throws {
    try healthy()
    guard let id: String = state.activeId else { return }
    var candidate: RouterPackStoredRuntime = state
    candidate.packs[id]?.enabled = false
    try commit(candidate)
    generation = UUID()
  }

  func snapshot() -> RouterPackSnapshot {
    let pack: RouterPackStoredPack? = state.activeId.flatMap { state.packs[$0] }
    let deliveries: [RouterPackDeliverySnapshot] = pack?.batches.flatMap { batch in
      batch.parts.map { part in RouterPackDeliverySnapshot(id: part.id, eventIds: batch.eventIds, targetChatId: part.target, part: part.index, status: part.status.rawValue, attempts: part.attempts, acknowledgementIds: part.acknowledgementIds, retryAt: part.retryAt, error: part.error) }
    } ?? []
    let paused: Int = deliveries.filter { $0.status == "review" || $0.status == "failed" }.count + (pack?.inputs.values.filter { !$0.error.isEmpty }.count ?? 0)
    let limit: Int = pack.flatMap { try? RouterPackRuntimeConfiguration(document: $0.document, bindings: $0.bindings, approvedHosts: $0.approvedHosts).pendingLimit } ?? 200
    let reviewInputs: [RouterPackInputSnapshot] = pack?.inputs.values.filter { !$0.error.isEmpty && !$0.settled }.map { RouterPackInputSnapshot(id: $0.id, messageIds: $0.messageIds, error: $0.error) }.sorted { $0.id < $1.id } ?? []
    return RouterPackSnapshot(document: pack?.document, bindings: pack?.bindings, enabled: (pack?.enabled ?? false) && storageFault.isEmpty, pendingCount: pack?.pendingCount ?? 0, pausedCount: paused, lastError: storageFault.isEmpty ? (pack?.lastError ?? "") : storageFault, calendarDegraded: pack?.calendarDegraded ?? true, ingestionPaused: !storageFault.isEmpty || (pack?.pendingCount ?? 0) >= limit, deliveries: deliveries, reviewInputs: reviewInputs)
  }

  func resolveDelivery(_ deliveryId: String, decision: RouterPackReviewDecision) async throws {
    try healthy()
    guard !processing, let id: String = state.activeId, var pack: RouterPackStoredPack = state.packs[id], let location: (Int, Int) = locate(deliveryId, in: pack) else { throw RouterPackRuntimeError.invalid("投递不存在或运行时正在执行，请稍后重试人工核对。") }
    var part: RouterPackPart = pack.batches[location.0].parts[location.1]
    guard part.status == .review || part.status == .failed else { throw RouterPackRuntimeError.invalid("只允许人工处理已暂停或失败的投递。") }
    switch decision {
    case .acknowledge(let ids):
      let expected: Int
      switch part.payload {
      case .text: expected = 1
      case .copy(_, let messageIds): expected = messageIds.count
      }
      guard ids.count == expected, ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count, (pack.outgoing[String(part.target)] ?? []).isDisjoint(with: ids) else { throw RouterPackRuntimeError.invalid("人工回执须为完整、唯一、未占用的正消息 ID。") }
      part.acknowledgementIds = ids
      part.status = .acknowledged
      pack.outgoing[String(part.target), default: []].formUnion(ids)
      part.error = "用户已核对 Telegram 消息 ID 并确认。"
    case .discard:
      part.status = .discarded
      part.error = "用户明确放弃此目标/分片；不是 Telegram 成功回执。"
    }
    pack.batches[location.0].parts[location.1] = part
    if pack.batches[location.0].parts.allSatisfy({ $0.status == .acknowledged || $0.status == .discarded }) {
      for eventId in pack.batches[location.0].eventIds where pack.inputs[eventId]?.error.isEmpty == true { pack.inputs[eventId]?.settled = true }
    }
    pack.lastError = part.error
    try savePack(pack, id: id)
  }

  func discardInput(_ inputId: String) async throws {
    try healthy()
    guard !processing, let id: String = state.activeId, var pack: RouterPackStoredPack = state.packs[id], let input: RouterPackInput = pack.inputs[inputId], !input.error.isEmpty, !input.settled else { throw RouterPackRuntimeError.invalid("条目不存在、尚未暂停或运行时正在执行。") }
    if let batchId: String = input.batchId, let index: Int = pack.batches.firstIndex(where: { $0.id == batchId }) {
      guard pack.batches[index].eventIds == [inputId] else { throw RouterPackRuntimeError.invalid("合并批次须按目标/分片逐项核对，不能按单条放弃整个批次。") }
      guard pack.batches[index].parts.allSatisfy({ $0.status != .inFlight }) else { throw RouterPackRuntimeError.invalid("发送中条目不能放弃。") }
      for partIndex in pack.batches[index].parts.indices where pack.batches[index].parts[partIndex].status != .acknowledged { pack.batches[index].parts[partIndex].status = .discarded }
    }
    pack.inputs[inputId]?.settled = true
    pack.lastError = "用户明确放弃需要处理的条目；保留永久记录。"
    try savePack(pack, id: id)
  }

  private func healthy() throws {
    guard storageFault.isEmpty else { throw RouterPackRuntimeError.storage(storageFault) }
  }

  private func commit(_ candidate: RouterPackStoredRuntime) throws {
    do { try store.save(candidate); state = candidate }
    catch { storageFault = error.localizedDescription; throw RouterPackRuntimeError.storage(storageFault) }
  }

  private func savePack(_ pack: RouterPackStoredPack, id: String) throws {
    var candidate: RouterPackStoredRuntime = state
    candidate.packs[id] = pack
    try commit(candidate)
  }

  private func configuration(_ pack: RouterPackStoredPack) throws -> RouterPackRuntimeConfiguration {
    try RouterPackRuntimeConfiguration(document: pack.document, bindings: pack.bindings, approvedHosts: pack.approvedHosts)
  }

  func ingest(_ event: RouterPackChannelEvent) async throws {
    try healthy()
    guard let id: String = state.activeId, var pack: RouterPackStoredPack = state.packs[id], pack.enabled, event.receivedAt >= pack.enabledSince, pack.bindings.channels.contains(event.chatId) else { return }
    let config: RouterPackRuntimeConfiguration = try configuration(pack)
    do {
      guard !event.messageIds.isEmpty, event.messageIds.count <= 100, event.messageIds.allSatisfy({ $0 > 0 }), Set(event.messageIds).count == event.messageIds.count, event.mediaGroupId != "", event.mediaGroupId != nil || event.messageIds.count == 1 else {
        throw RouterPackRuntimeError.invalid("频道事件的消息 ID 或相册边界无效。")
      }
    } catch {
      // 输入校验是永久的业务错误：先持久化诊断，再抛给轮询器，避免坏更新看起来像成功空闲。
      pack.lastError = error.localizedDescription
      try savePack(pack, id: id)
      throw error
    }
    let ids: [Int] = event.messageIds.sorted()
    if let outgoing: Set<Int> = pack.outgoing[String(event.chatId)], !outgoing.isDisjoint(with: ids) { return }
    let clock: RouterPackClock = RouterPackClock(event.receivedAt)
    let quiet: Bool = clock.isWorkday(pack, now: event.receivedAt, ttl: config.calendarTTL) && (config.quietFrom..<config.quietTo).contains(clock.minute)
    for sourceId in config.channelSourceIds {
      let identity: String = event.mediaGroupId.map { "g:\($0)" } ?? "m:\(ids[0])"
      let eventId: String = "channel:\(sourceId):\(event.chatId):\(identity)"
      if var existing: RouterPackInput = pack.inputs[eventId] {
        if Set(ids).isSubset(of: Set(existing.messageIds)) { continue }
        guard event.mediaGroupId != nil else { throw RouterPackRuntimeError.invalid("消息事件身份冲突。") }
        if existing.batchId != nil || existing.settled {
          existing.messageIds = Array(Set(existing.messageIds + ids)).sorted()
          existing.error = "相册已冻结后收到新成员；禁止拆组重发，需人工核对。"
          existing.settled = false
          pack.inputs[eventId] = existing
          pack.lastError = existing.error
          if let batchId: String = existing.batchId, let index: Int = pack.batches.firstIndex(where: { $0.id == batchId }) {
            for part in pack.batches[index].parts.indices where pack.batches[index].parts[part].status == .ready {
              pack.batches[index].parts[part].status = .review
              pack.batches[index].parts[part].error = existing.error
            }
          }
          try savePack(pack, id: id)
          throw RouterPackRuntimeError.invalid(existing.error)
        }
        let merged: [Int] = Array(Set(existing.messageIds + ids)).sorted()
        guard merged.count <= 100 else { throw RouterPackRuntimeError.invalid("相册超过 copyMessages 原生限制。") }
        existing.messageIds = merged
        existing.albumReadyAt = event.receivedAt.addingTimeInterval(2)
        pack.inputs[eventId] = existing
        continue
      }
      let accepted: Bool = config.accepts(source: "telegram", tags: [], text: event.text)
      let targets: [Int64] = config.targets.filter { $0 != event.chatId }
      if accepted && !targets.isEmpty && pack.pendingCount >= config.pendingLimit {
        var original: RouterPackStoredPack = state.packs[id]!
        original.overflowed = true
        original.lastError = RouterPackRuntimeError.overflow.localizedDescription
        try savePack(original, id: id)
        throw RouterPackRuntimeError.overflow
      }
      var input: RouterPackInput = RouterPackInput(id: eventId, sourceId: sourceId, receivedAt: event.receivedAt, targets: targets, card: nil, messagePlan: nil, originChat: event.chatId, messageIds: ids, quietDay: quiet ? clock.day : nil)
      input.settled = !accepted || targets.isEmpty
      input.albumReadyAt = event.mediaGroupId == nil ? nil : event.receivedAt.addingTimeInterval(2)
      pack.inputs[eventId] = input
    }
    try savePack(pack, id: id)
  }

  func tick(now: Date) async throws {
    try healthy()
    guard !processing, let id: String = state.activeId, let initial: RouterPackStoredPack = state.packs[id], initial.enabled else { return }
    processing = true
    defer { processing = false }
    let epoch: UUID = generation
    let config: RouterPackRuntimeConfiguration = try configuration(initial)
    let clock: RouterPackClock = RouterPackClock(now)
    try await refreshCalendar(id: id, now: now, epoch: epoch, clock: clock, ttl: config.calendarTTL)
    guard generation == epoch, var classified: RouterPackStoredPack = state.packs[id] else { return }
    var pending: [RouterPackInput] = []
    var reclassified: Bool = false
    for (eventId, var input) in classified.inputs where !input.settled {
      if input.batchId == nil {
        let received: RouterPackClock = RouterPackClock(input.receivedAt)
        if let cache: RouterPackYearCalendar = classified.calendars[String(received.year)], (0...config.calendarTTL).contains(now.timeIntervalSince(cache.fetchedAt)) {
          let workday: Bool = cache.days[received.day] ?? (2...6).contains(received.weekday)
          let quietDay: String? = workday && (config.quietFrom..<config.quietTo).contains(received.minute) ? received.day : nil
          if input.quietDay != quietDay { input.quietDay = quietDay; classified.inputs[eventId] = input; reclassified = true }
        }
      }
      pending.append(input)
    }
    if reclassified { try savePack(classified, id: id) }
    var firstError: (any Error)? = nil
    for source in config.websites {
      guard generation == epoch, let current: RouterPackStoredPack = state.packs[id], current.enabled else { return }
      guard clock.minute % 60 >= source.minute, current.pollSlots[source.id] != clock.hourSlot else { continue }
      if pending.count >= config.pendingLimit { continue }
      do {
        let data: Data = try await transport.fetch(source.url, approvedHosts: current.approvedHosts)
        guard generation == epoch else { return }
        let cards: [RouterPackCard] = try RouterPackCardScanner.cards(data, source: source)
        try receiveCards(cards, source: source, id: id, now: now)
      } catch {
        try healthy()
        if generation != epoch { return }
        if var failed: RouterPackStoredPack = state.packs[id] { failed.lastError = error.localizedDescription; try savePack(failed, id: id) }
        if firstError == nil { firstError = error }
      }
      guard let latest: RouterPackStoredPack = state.packs[id] else { return }
      pending = latest.inputs.values.filter { !$0.settled }
    }
    guard generation == epoch, let current: RouterPackStoredPack = state.packs[id], current.enabled else { return }
    let workday: Bool = clock.isWorkday(current, now: now, ttl: config.calendarTTL)
    if !workday || !(config.quietFrom..<config.quietTo).contains(clock.minute) {
      let fresh: Bool = pending.contains { $0.error.isEmpty && $0.quietDay == nil }
      let oldQuiet: Bool = pending.contains { $0.quietDay.map { $0 < clock.day } ?? false }
      if !workday || fresh || oldQuiet || clock.minute >= config.flushAt {
        try prepare(id: id, now: now, config: config, pending: pending, fresh: fresh)
        try await deliver(id: id, now: now, epoch: epoch, config: config)
      }
    }
    if let firstError: any Error = firstError { throw firstError }
  }

  private func receiveCards(_ cards: [RouterPackCard], source: RouterPackWebsite, id: String, now: Date) throws {
    guard var pack: RouterPackStoredPack = state.packs[id] else { return }
    let config: RouterPackRuntimeConfiguration = try configuration(pack)
    let clock: RouterPackClock = RouterPackClock(now)
    let quiet: Bool = clock.isWorkday(pack, now: now, ttl: config.calendarTTL) && (config.quietFrom..<config.quietTo).contains(clock.minute)
    let baseline: Bool = !pack.baselines.contains(source.id)
    let known: Set<String> = Set(pack.seen[source.id] ?? [])
    let candidates: [RouterPackCard] = cards.filter { !known.contains($0.id) && pack.inputs["web:\(source.id):\($0.id)"] == nil }
    let accepted: [RouterPackCard] = baseline ? [] : candidates.filter { config.accepts(source: $0.source, tags: $0.tags, text: $0.title) }
    guard pack.pendingCount + accepted.count <= config.pendingLimit else {
      pack.overflowed = true
      pack.lastError = RouterPackRuntimeError.overflow.localizedDescription
      try savePack(pack, id: id)
      throw RouterPackRuntimeError.overflow
    }
    let acceptedIds: Set<String> = Set(accepted.map { $0.id })
    for card in candidates {
      let eventId: String = "web:\(source.id):\(card.id)"
      let deliver: Bool = acceptedIds.contains(card.id)
      var input: RouterPackInput = RouterPackInput(id: eventId, sourceId: source.id, receivedAt: now, targets: deliver ? config.targets : [], card: deliver ? card : nil, messagePlan: deliver ? config.message : nil, originChat: nil, messageIds: [], quietDay: quiet ? clock.day : nil)
      input.settled = !deliver
      pack.inputs[eventId] = input
    }
    var seen: [String] = pack.seen[source.id] ?? []
    var seenSet: Set<String> = Set(seen)
    for card in cards where seenSet.insert(card.id).inserted { seen.append(card.id) }
    pack.seen[source.id] = Array(seen.suffix(max(1, source.seenLimit)))
    pack.baselines.insert(source.id)
    pack.pollSlots[source.id] = clock.hourSlot
    pack.overflowed = pack.pendingCount >= config.pendingLimit
    try savePack(pack, id: id)
  }

  private func refreshCalendar(id: String, now: Date, epoch: UUID, clock: RouterPackClock, ttl: TimeInterval) async throws {
    guard var pack: RouterPackStoredPack = state.packs[id] else { return }
    if let cache: RouterPackYearCalendar = pack.calendars[String(clock.year)], (0...ttl).contains(now.timeIntervalSince(cache.fetchedAt)) {
      if pack.calendarDegraded { pack.calendarDegraded = false; try savePack(pack, id: id) }
      return
    }
    if let attempted: Date = pack.calendarAttempt, (0..<3600).contains(now.timeIntervalSince(attempted)) {
      if !pack.calendarDegraded { pack.calendarDegraded = true; try savePack(pack, id: id) }
      return
    }
    pack.calendarDegraded = true
    pack.calendarAttempt = now
    try savePack(pack, id: id)
    let providers: [(String, String)] = [
      ("https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/\(clock.year).json", "raw.githubusercontent.com"),
      ("https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/\(clock.year).json", "cdn.jsdelivr.net"),
      ("https://api.jiejiariapi.com/v1/holidays/\(clock.year)", "api.jiejiariapi.com")
    ]
    for (index, provider) in providers.enumerated() {
      do {
        let hosts: Set<String> = [provider.1]
        let url: URL = try RouterPackRuntimeConfiguration.approvedURL(provider.0, hosts: hosts)
        let data: Data = try await transport.fetch(url, approvedHosts: hosts)
        guard generation == epoch else { return }
        let days: [String: Bool] = try RouterPackCalendarParser.parse(data, year: clock.year, provider: index)
        guard var latest: RouterPackStoredPack = state.packs[id] else { return }
        latest.calendars[String(clock.year)] = RouterPackYearCalendar(fetchedAt: now, days: days)
        latest.calendarDegraded = false
        try savePack(latest, id: id)
        return
      } catch {
        try healthy()
        if generation != epoch { return }
      }
    }
    if var latest: RouterPackStoredPack = state.packs[id] {
      latest.calendarDegraded = true
      latest.lastError = "三个日历源不可用；按周一至周五静默（降级）。"
      try savePack(latest, id: id)
    }
  }

  private func prepare(id: String, now: Date, config: RouterPackRuntimeConfiguration, pending: [RouterPackInput], fresh: Bool) throws {
    guard var pack: RouterPackStoredPack = state.packs[id] else { return }
    let overflowed: Bool = pending.count >= config.pendingLimit
    let waiting: [RouterPackInput] = pending.filter { $0.batchId == nil && $0.error.isEmpty }.sorted { $0.receivedAt == $1.receivedAt ? $0.id < $1.id : $0.receivedAt < $1.receivedAt }
    var changed: Bool = pack.overflowed != overflowed
    var groups: [[RouterPackInput]] = []
    for input in waiting {
      if let ready: Date = input.albumReadyAt {
        if ready > now { continue }
        if input.messageIds.count < 2 {
          if now.timeIntervalSince(ready) >= 58 {
            pack.inputs[input.id]?.error = "相册仅有一个成员，无法确认完整组；需人工核对。"
            pack.lastError = "存在不完整相册，未降级发送。"
            changed = true
          }
          continue
        }
      }
      if let origin: Int64 = input.originChat {
        let batchId: String = UUID().uuidString
        let parts: [RouterPackPart] = input.targets.map { target in RouterPackPart(id: "\(id):\(batchId):\(target):0", target: target, index: 0, payload: .copy(chatId: origin, messageIds: input.messageIds)) }
        pack.batches.append(RouterPackBatch(id: batchId, eventIds: [input.id], parts: parts))
        pack.inputs[input.id]?.batchId = batchId
        changed = true
      } else if let index: Int = groups.firstIndex(where: { $0.first?.targets == input.targets && $0.first?.messagePlan == input.messagePlan }) {
        groups[index].append(input)
      } else { groups.append([input]) }
    }
    let clock: RouterPackClock = RouterPackClock(now)
    for group in groups {
      guard let first: RouterPackInput = group.first, let plan: RouterPackMessagePlan = first.messagePlan else { throw RouterPackRuntimeError.invalid("持久网页事件缺少消息快照。") }
      let quietInputs: [RouterPackInput] = group.filter { $0.quietDay != nil }
      let kind: String
      if !quietInputs.isEmpty && !fresh {
        kind = clock.minute == config.flushAt && quietInputs.allSatisfy({ $0.quietDay == clock.day }) ? "morning" : "catchup"
      } else { kind = group.count > 1 || !quietInputs.isEmpty ? "merged" : "new" }
      let count: String = String(group.count)
      let header: String = try RouterPackFormatter.expand(plan.headers[kind] ?? "", values: RouterPackFormatter.values(card: nil, count: count, date: clock.day, weekday: clock.weekdayName, plan: plan))
      var valid: [RouterPackInput] = []
      for input in group {
        guard let card: RouterPackCard = input.card else { throw RouterPackRuntimeError.invalid("持久网页事件缺少卡片。") }
        let entry: String = try RouterPackFormatter.expand(plan.cardTemplate, values: RouterPackFormatter.values(card: card, count: count, date: clock.day, weekday: clock.weekdayName, plan: plan))
        if header.utf16.count + plan.continuation.utf16.count + entry.utf16.count > plan.messageLimit {
          let error: String = "条目 \(card.id) 的完整 URL 无法容纳；已暂停该条，未截断或省略。"
          pack.inputs[input.id]?.error = error
          pack.lastError = error
          changed = true
        } else { valid.append(input) }
      }
      if valid.isEmpty { continue }
      let cards: [RouterPackCard] = valid.compactMap { $0.card }
      let chunks: [String] = try RouterPackFormatter.chunks(cards, plan: plan, headerKind: kind, now: now)
      let batchId: String = UUID().uuidString
      var parts: [RouterPackPart] = []
      for target in first.targets {
        for (index, chunk) in chunks.enumerated() {
          parts.append(RouterPackPart(id: "\(id):\(batchId):\(target):\(index)", target: target, index: index, payload: .text(chunk)))
        }
      }
      let eventIds: [String] = valid.map { $0.id }
      pack.batches.append(RouterPackBatch(id: batchId, eventIds: eventIds, parts: parts))
      for eventId in eventIds { pack.inputs[eventId]?.batchId = batchId }
      changed = true
    }
    guard changed else { return }
    pack.overflowed = overflowed
    try savePack(pack, id: id)
  }

  private struct DeliverySlot {
    let batchIndex: Int
    let partIndex: Int
    let batchId: String
    let partId: String

    func part(in pack: RouterPackStoredPack) -> RouterPackPart? {
      guard pack.batches.indices.contains(batchIndex) else { return nil }
      let batch: RouterPackBatch = pack.batches[batchIndex]
      guard batch.id == batchId, batch.parts.indices.contains(partIndex), batch.parts[partIndex].id == partId else { return nil }
      return batch.parts[partIndex]
    }
  }

  private func deliver(id: String, now: Date, epoch: UUID, config: RouterPackRuntimeConfiguration) async throws {
    guard let batches: [RouterPackBatch] = state.packs[id]?.batches else { return }
    var due: [DeliverySlot] = []
    for batchIndex in batches.indices {
      let batch: RouterPackBatch = batches[batchIndex]
      for partIndex in batch.parts.indices where batch.parts[partIndex].isDue(at: now) {
        due.append(DeliverySlot(batchIndex: batchIndex, partIndex: partIndex, batchId: batch.id, partId: batch.parts[partIndex].id))
      }
    }
    for slot in due {
      try healthy()
      guard generation == epoch, state.activeId == id, var pack: RouterPackStoredPack = state.packs[id], pack.enabled else { return }
      guard var part: RouterPackPart = slot.part(in: pack) else { throw RouterPackRuntimeError.invalid("发送前持久 outbox 身份丢失。") }
      guard part.isDue(at: now) else { continue }
      let batchIndex: Int = slot.batchIndex
      let partIndex: Int = slot.partIndex
      let blocked: Bool = pack.batches[batchIndex].parts.contains { $0.target == part.target && $0.index < part.index && $0.status != .acknowledged && $0.status != .discarded }
      if blocked { continue }
      if part.attempts >= config.retryLimit {
        part.status = .failed
        part.error = "已达最大 3 次以内的配置尝试上限。"
        pack.batches[batchIndex].parts[partIndex] = part
        pack.lastError = part.error
        try savePack(pack, id: id)
        continue
      }
      part.status = .inFlight
      part.attempts += 1
      part.retryAt = nil
      pack.batches[batchIndex].parts[partIndex] = part
      try savePack(pack, id: id)
      let started: Date = Date()
      let outcome: Result<[Int], any Error>
      do {
        let ids: [Int]
        switch part.payload {
        case .text(let text): ids = try await transport.sendText(text, to: part.target)
        case .copy(let origin, let messageIds): ids = try await transport.copyMessages(from: origin, messageIds: messageIds, to: part.target)
        }
        let expected: Int
        switch part.payload {
        case .text: expected = 1
        case .copy(_, let messageIds): expected = messageIds.count
        }
        guard ids.count == expected, ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count else { throw RouterPackDeliveryError.ambiguous("Telegram ACK 消息 ID 缺失、不完整或无效。") }
        outcome = .success(ids)
      } catch { outcome = .failure(error) }
      guard var latest: RouterPackStoredPack = state.packs[id], var completed: RouterPackPart = slot.part(in: latest), completed.status == .inFlight, completed.attempts == part.attempts else {
        throw RouterPackRuntimeError.invalid("发送后持久 outbox 身份丢失。")
      }
      switch outcome {
      case .success(let ids):
        if !(latest.outgoing[String(part.target)] ?? []).isDisjoint(with: ids) {
          completed.status = .review
          completed.error = "ACK ID 与既有输出冲突；禁止自动重试。"
        } else {
          completed.status = .acknowledged
          completed.acknowledgementIds = ids
          completed.error = ""
          latest.outgoing[String(part.target), default: []].formUnion(ids)
        }
      case .failure(let error):
        switch error {
        case RouterPackDeliveryError.retryable(let retryAfter):
          if let delay: TimeInterval = retryAfter, !delay.isFinite || delay < 0 {
            completed.status = .review
            completed.error = "无效 retry_after；需人工核对。"
          } else if completed.attempts >= config.retryLimit {
            completed.status = .failed
            completed.error = "明确未发送，但已达最大尝试次数。"
          } else {
            completed.status = .ready
            completed.retryAt = now.addingTimeInterval(max(0, Date().timeIntervalSince(started)) + (retryAfter ?? TimeInterval(30 * completed.attempts)))
            completed.error = "明确未发送，等待可重试时间。"
          }
        case RouterPackDeliveryError.rejected(let reason): completed.status = .failed; completed.error = reason
        case RouterPackDeliveryError.ambiguous(let reason): completed.status = .review; completed.error = reason
        default: completed.status = .review; completed.error = "传输结果未知（含取消/超时）；需人工核对，禁止自动重试。"
        }
      }
      latest.batches[batchIndex].parts[partIndex] = completed
      if !completed.error.isEmpty { latest.lastError = completed.error }
      if latest.batches[batchIndex].parts.allSatisfy({ $0.status == .acknowledged || $0.status == .discarded }) {
        for eventId in latest.batches[batchIndex].eventIds where latest.inputs[eventId]?.error.isEmpty == true { latest.inputs[eventId]?.settled = true }
      }
      latest.overflowed = latest.pendingCount >= config.pendingLimit
      try savePack(latest, id: id)
    }
  }

  private func locate(_ key: String, in pack: RouterPackStoredPack) -> (Int, Int)? {
    for batch in pack.batches.indices {
      if let part: Int = pack.batches[batch].parts.firstIndex(where: { $0.id == key }) { return (batch, part) }
    }
    return nil
  }
}

private extension RouterPackPart {
  func isDue(at now: Date) -> Bool {
    status == .ready && (retryAt.map { $0 <= now } ?? true)
  }
}
