import Foundation
import NaturalLanguage

enum MemoryTier: String, Codable, CaseIterable {
  case short   // 出现率低：可抛
  case mid     // 出现率中：少抛
  case long    // 出现率高：不抛

  var label: String {
    switch self {
    case .short: return "短"
    case .mid: return "中"
    case .long: return "长"
    }
  }
}

struct MemoryItem: Codable, Identifiable {
  var id: String = UUID().uuidString
  var text: String
  var tier: MemoryTier
  var weight: Double
  var hits: Int = 0
  var createdAt: Date = Date()
  var lastUsed: Date = Date()
  var embedding: [Float]?
}

struct StoredTurn: Codable {
  var role: String
  var content: String
  var tokens: Int
  var date: Date = Date()
}

struct MemoryStats {
  var turns: Int
  var tokens: Int
  var short: Int
  var mid: Int
  var long: Int
}

struct CompactReport {
  var removedTurns: Int
  var keptTurns: Int
  var short: Int
  var mid: Int
  var long: Int
  var beforeTokens: Int
  var afterTokens: Int
}

// 分层记忆 + 词频权重 + 本地向量索引。368k 阈值触发压缩。
final class ChatMemoryStore {
  static let shared: ChatMemoryStore = ChatMemoryStore()

  static let compactThreshold: Int = 372_000
  private static let keepRecentTurns: Int = 8
  private static let maxMemoryTokens: Int = 6_000

  private struct ChatState: Codable {
    var turns: [StoredTurn] = []
    var items: [MemoryItem] = []
    var lastCompact: Date?
  }

  private let queue: DispatchQueue = DispatchQueue(label: "com.minis.router.chatmemory", qos: .utility)
  private var cache: [Int64: ChatState] = [:]
  private let dir: URL

  private let stopwords: Set<String> = [
    "的", "了", "是", "在", "和", "我", "你", "他", "她", "它", "们", "这", "那", "有", "就", "不",
    "也", "都", "而", "及", "与", "着", "过", "很", "还", "会", "把", "被", "让", "给", "对", "吗",
    "呢", "吧", "啊", "哦", "嗯", "一个", "什么", "怎么", "可以", "没有", "这个", "那个", "the", "a",
    "an", "and", "or", "of", "to", "in", "is", "are", "was", "were", "it", "this", "that", "for",
    "on", "with", "as", "at", "by", "be", "from", "but", "not", "you", "i", "we", "they"
  ]

  private init() {
    let base: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    dir = base.appendingPathComponent("chat-memory", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  }

  // MARK: - 对外

  func append(chatId: Int64, role: String, content: String) {
    let turn: StoredTurn = StoredTurn(role: role, content: content, tokens: Self.estimateTokens(content))
    queue.sync {
      var state: ChatState = load(chatId)
      state.turns.append(turn)
      cache[chatId] = state
      save(chatId, state)
    }
  }

  func turns(chatId: Int64, limit: Int = 40) -> [AIChat.Turn] {
    var out: [AIChat.Turn] = []
    queue.sync {
      let state: ChatState = load(chatId)
      out = state.turns.suffix(limit).map { AIChat.Turn(role: $0.role, content: $0.content) }
    }
    return out
  }

  func estimatedTokens(chatId: Int64) -> Int {
    var total: Int = 0
    queue.sync {
      let state: ChatState = load(chatId)
      total = state.turns.reduce(0) { $0 + $1.tokens }
    }
    return total
  }

  func needsCompact(chatId: Int64, threshold: Int = ChatMemoryStore.compactThreshold) -> Bool {
    estimatedTokens(chatId: chatId) >= threshold
  }

  func stats(chatId: Int64) -> MemoryStats {
    var out: MemoryStats = MemoryStats(turns: 0, tokens: 0, short: 0, mid: 0, long: 0)
    queue.sync {
      let state: ChatState = load(chatId)
      out.turns = state.turns.count
      out.tokens = state.turns.reduce(0) { $0 + $1.tokens }
      out.short = state.items.filter { $0.tier == .short }.count
      out.mid = state.items.filter { $0.tier == .mid }.count
      out.long = state.items.filter { $0.tier == .long }.count
    }
    return out
  }

  // MARK: - 压缩

  func compact(chatId: Int64) async -> CompactReport {
    await withCheckedContinuation { (cont: CheckedContinuation<CompactReport, Never>) in
      queue.async {
        cont.resume(returning: self.compactLocked(chatId))
      }
    }
  }

  private func compactLocked(_ chatId: Int64) -> CompactReport {
    var state: ChatState = load(chatId)
    let before: Int = state.turns.reduce(0) { $0 + $1.tokens }
    let keep: Int = max(Self.keepRecentTurns, state.turns.count / 10)
    guard state.turns.count > keep else {
      return CompactReport(removedTurns: 0, keptTurns: state.turns.count, short: 0, mid: 0, long: 0,
                           beforeTokens: before, afterTokens: before)
    }
    let window: [StoredTurn] = Array(state.turns.dropLast(keep))
    let recent: [StoredTurn] = Array(state.turns.suffix(keep))

    // 1. 词频统计：df / N 决定层级
    var df: [String: Int] = [:]
    var sentences: [(String, Set<String>)] = []
    for turn in window {
      let terms: [String] = Self.terms(in: turn.content, stopwords: stopwords)
      for term in Set(terms) { df[term, default: 0] += 1 }
      for sentence in Self.sentences(in: turn.content) {
        let set: Set<String> = Set(Self.terms(in: sentence, stopwords: stopwords))
        if !set.isEmpty { sentences.append((sentence, set)) }
      }
    }
    let n: Int = max(1, window.count)
    var tierOf: [String: MemoryTier] = [:]
    for (term, count) in df {
      let ratio: Double = Double(count) / Double(n)
      if ratio >= 0.25 { tierOf[term] = .long }
      else if ratio >= 0.06 { tierOf[term] = .mid }
      else { tierOf[term] = .short }
    }

    // 2. 长记忆：整句保留，按信息量排序后限量
    var newItems: [MemoryItem] = []
    var usedTokens: Int = 0
    let scored: [(String, Double, MemoryTier)] = sentences.map { sentence, terms in
      var score: Double = 0
      var tier: MemoryTier = .short
      for term in terms {
        let t: MemoryTier = tierOf[term] ?? .short
        let ratio: Double = Double(df[term] ?? 1) / Double(n)
        score += ratio
        if t == .long { tier = .long }
        else if t == .mid && tier != .long { tier = .mid }
      }
      return (sentence, score, tier)
    }.sorted { $0.1 > $1.1 }

    var longCount: Int = 0
    var midCount: Int = 0
    var shortCount: Int = 0
    for (sentence, score, tier) in scored {
      guard sentence.count >= 6 else { continue }
      if tier == .short {
        shortCount += 1
        continue
      }
      let cost: Int = Self.estimateTokens(sentence)
      guard usedTokens + cost <= Self.maxMemoryTokens else { break }
      usedTokens += cost
      let item: MemoryItem = MemoryItem(text: String(sentence.prefix(240)), tier: tier,
                                        weight: min(1.0, score / 3.0))
      newItems.append(item)
      if tier == .long { longCount += 1 } else { midCount += 1 }
    }

    // 3. 合并 + 去重 + 分层清理
    var merged: [MemoryItem] = state.items
    let existing: Set<String> = Set(merged.map { String($0.text.prefix(40)) })
    for item in newItems where !existing.contains(String(item.text.prefix(40))) {
      merged.append(item)
    }
    let now: Date = Date()
    merged = merged.filter { item in
      switch item.tier {
      case .long: return true
      case .mid: return now.timeIntervalSince(item.createdAt) < 60 * 60 * 24 * 45
      case .short: return now.timeIntervalSince(item.createdAt) < 60 * 60 * 24 * 3
      }
    }
    // 单条最多 400 条，优先保留长时记忆
    if merged.count > 400 {
      let longs: [MemoryItem] = merged.filter { $0.tier == .long }
      let others: [MemoryItem] = merged.filter { $0.tier != .long }.sorted { $0.weight > $1.weight }
      merged = Array(longs.prefix(240)) + Array(others.prefix(400 - min(240, longs.count)))
    }

    // 4. 向量索引（本地，失败则退化为词频）
    let embedded: [MemoryItem] = merged.map { item in
      var copy: MemoryItem = item
      if copy.embedding == nil { copy.embedding = Self.vector(for: copy.text) }
      return copy
    }

    state.turns = recent
    state.items = embedded
    state.lastCompact = Date()
    cache[chatId] = state
    save(chatId, state)

    let after: Int = recent.reduce(0) { $0 + $1.tokens }
    return CompactReport(removedTurns: window.count, keptTurns: recent.count,
                         short: shortCount, mid: midCount, long: longCount,
                         beforeTokens: before, afterTokens: after)
  }

  // MARK: - 召回

  func recall(chatId: Int64, query: String, limit: Int = 6) -> [MemoryItem] {
    var picked: [MemoryItem] = []
    queue.sync {
      let state: ChatState = load(chatId)
      guard !state.items.isEmpty else { return }
      let q: [Float]? = Self.vector(for: query)
      var scored: [(MemoryItem, Double)] = state.items.map { item in
        var sim: Double = 0
        if let q, let e = item.embedding, e.count == q.count {
          sim = Self.cosine(q, e)
        }
        let tierBoost: Double = item.tier == .long ? 0.15 : (item.tier == .mid ? 0.07 : 0)
        let fresh: Double = max(0, 1 - Date().timeIntervalSince(item.lastUsed) / (60 * 60 * 24 * 30))
        return (item, sim + tierBoost + fresh * 0.05 + item.weight * 0.1)
      }
      scored.sort { $0.1 > $1.1 }
      var budget: Int = 1_200
      for (item, _) in scored where picked.count < limit {
        let cost: Int = Self.estimateTokens(item.text)
        guard budget - cost >= 0 else { continue }
        budget -= cost
        picked.append(item)
      }
      // 记录命中
      if !picked.isEmpty {
        var updated: ChatState = state
        let ids: Set<String> = Set(picked.map { $0.id })
        for i in updated.items.indices where ids.contains(updated.items[i].id) {
          updated.items[i].hits += 1
          updated.items[i].lastUsed = Date()
        }
        cache[chatId] = updated
        save(chatId, updated)
      }
    }
    return picked
  }

  func remember(chatId: Int64, text: String) {
    queue.sync {
      var state: ChatState = load(chatId)
      var item: MemoryItem = MemoryItem(text: text, tier: .long, weight: 1.0)
      item.embedding = Self.vector(for: text)
      state.items.append(item)
      cache[chatId] = state
      save(chatId, state)
    }
  }

  func forget(chatId: Int64, keyword: String) -> Int {
    var removed: Int = 0
    queue.sync {
      var state: ChatState = load(chatId)
      let before: Int = state.items.count
      state.items.removeAll { $0.tier != .long && $0.text.contains(keyword) }
      removed = before - state.items.count
      cache[chatId] = state
      save(chatId, state)
    }
    return removed
  }

  func clear(chatId: Int64) {
    queue.sync {
      var state: ChatState = load(chatId)
      state.turns = []
      state.items = []
      state.lastCompact = nil
      cache[chatId] = state
      save(chatId, state)
    }
  }

  // MARK: - 存储

  private func fileURL(_ chatId: Int64) -> URL {
    dir.appendingPathComponent("\(chatId).json")
  }

  private func load(_ chatId: Int64) -> ChatState {
    if let hit: ChatState = cache[chatId] { return hit }
    guard let data: Data = try? Data(contentsOf: fileURL(chatId)),
          let state: ChatState = try? JSONDecoder().decode(ChatState.self, from: data) else {
      return ChatState()
    }
    cache[chatId] = state
    return state
  }

  private func save(_ chatId: Int64, _ state: ChatState) {
    guard let data: Data = try? JSONEncoder().encode(state) else { return }
    try? data.write(to: fileURL(chatId), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  // MARK: - 文本处理

  static func estimateTokens(_ text: String) -> Int {
    var cjk: Int = 0
    var other: Int = 0
    for scalar in text.unicodeScalars {
      if (0x4E00...0x9FFF).contains(scalar.value) || (0x3040...0x30FF).contains(scalar.value) {
        cjk += 1
      } else {
        other += 1
      }
    }
    return cjk + max(1, other / 4)
  }

  static func terms(in text: String, stopwords: Set<String>) -> [String] {
    var out: [String] = []
    let tokenizer: NLTokenizer = NLTokenizer(unit: .word)
    tokenizer.string = text
    tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
      let raw: String = String(text[range]).lowercased()
      let trimmed: String = raw.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
      if trimmed.count >= 2, !stopwords.contains(trimmed) { out.append(trimmed) }
      return true
    }
    return out
  }

  static func sentences(in text: String) -> [String] {
    var out: [String] = []
    let tokenizer: NLTokenizer = NLTokenizer(unit: .sentence)
    tokenizer.string = text
    tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
      let s: String = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
      if s.count >= 6 { out.append(s) }
      return true
    }
    return out
  }

  // 本地句向量：NLEmbedding 不可用时退化为 128 维哈希词袋
  private static let sentenceEmbedding: NLEmbedding? =
    NLEmbedding.sentenceEmbedding(for: .simplifiedChinese) ?? NLEmbedding.sentenceEmbedding(for: .english)

  static func vector(for text: String) -> [Float]? {
    if let model = sentenceEmbedding, let v = model.vector(for: String(text.prefix(500))) {
      return v.map { Float($0) }
    }
    let tokens: [String] = terms(in: text, stopwords: [])
    guard !tokens.isEmpty else { return nil }
    var v: [Float] = Array(repeating: 0, count: 128)
    for token in tokens {
      var hash: UInt64 = 1469598103934665603
      for byte in token.utf8 { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
      v[Int(hash % 128)] += 1
    }
    let norm: Float = sqrt(v.reduce(0) { $0 + $1 * $1 })
    if norm > 0 { v = v.map { $0 / norm } }
    return v
  }

  static func cosine(_ a: [Float], _ b: [Float]) -> Double {
    guard a.count == b.count, !a.isEmpty else { return 0 }
    var dot: Double = 0
    var na: Double = 0
    var nb: Double = 0
    for i in 0..<a.count {
      dot += Double(a[i] * b[i])
      na += Double(a[i] * a[i])
      nb += Double(b[i] * b[i])
    }
    guard na > 0, nb > 0 else { return 0 }
    return dot / (sqrt(na) * sqrt(nb))
  }
}
