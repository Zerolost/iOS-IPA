import Foundation

enum RouterPackCardScanner {
  static func cards(_ data: Data, source: RouterPackWebsite) throws -> [RouterPackCard] {
    guard data.count <= 4 * 1024 * 1024, let page: String = String(data: data, encoding: .utf8), !source.prefix.isEmpty, let marker: Range<String.Index> = page.range(of: source.prefix) else { throw RouterPackRuntimeError.invalid("网页缺少有效 cards JSON 标记。") }
    let bytes: [UInt8] = Array(page[marker.upperBound...].utf8)
    var start: Int = 0
    while start < bytes.count && [9, 10, 13, 32].contains(bytes[start]) { start += 1 }
    guard start < bytes.count, bytes[start] == 91 else { throw RouterPackRuntimeError.invalid("cards 必须是 JSON 数组，禁止执行脚本。") }
    var depth: Int = 0
    var quoted: Bool = false
    var escaped: Bool = false
    var end: Int? = nil
    for index in start..<bytes.count {
      let byte: UInt8 = bytes[index]
      if quoted {
        if escaped { escaped = false }
        else if byte == 92 { escaped = true }
        else if byte == 34 { quoted = false }
      } else if byte == 34 { quoted = true }
      else if byte == 91 { depth += 1 }
      else if byte == 93 {
        depth -= 1
        if depth == 0 { end = index + 1; break }
      }
    }
    guard let end: Int = end, !quoted else { throw RouterPackRuntimeError.invalid("cards JSON 数组不完整。") }
    let values: [JSONValue] = try JSONDecoder().decode([JSONValue].self, from: Data(bytes[start..<end]))
    var cards: [RouterPackCard] = []
    var ids: Set<String> = []
    for value in values {
      guard let object: [String: JSONValue] = value.objectValue else { throw RouterPackRuntimeError.invalid("cards 条目必须为对象。") }
      func field(_ name: String) -> String {
        guard case .string(let key)? = source.fields[name], case .string(let result)? = object[key] else { return "" }
        return result
      }
      let id: String = field("id")
      let url: String = field("url")
      guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, ids.insert(id).inserted else { continue }
      let rawSource: String = field("source")
      let group: String = rawSource.components(separatedBy: "_").first ?? rawSource
      let tagKey: String = source.fields["tags"]?.stringValue ?? "tags"
      let tags: [String] = object[tagKey]?.arrayValue?.compactMap { value in
        if case .string(let string) = value { return string }
        return nil
      } ?? []
      cards.append(RouterPackCard(id: id, source: group, title: field("title"), url: url, tags: tags))
    }
    guard !cards.isEmpty else { throw RouterPackRuntimeError.invalid("cards 为空或无有效 ID/URL；保留原基线。") }
    return cards
  }
}

enum RouterPackFormatter {
  static func expand(_ template: String, values: [String: String]) throws -> String {
    var output: String = ""
    var cursor: String.Index = template.startIndex
    while cursor < template.endIndex {
      let character: Character = template[cursor]
      if character == "{" {
        guard let end: String.Index = template[cursor...].firstIndex(of: "}") else { throw RouterPackRuntimeError.invalid("模板括号不完整。") }
        let key: String = String(template[template.index(after: cursor)..<end])
        guard let value: String = values[key] else { throw RouterPackRuntimeError.invalid("未知模板字段 \(key)。") }
        output += value
        cursor = template.index(after: end)
      } else {
        guard character != "}" else { throw RouterPackRuntimeError.invalid("模板括号不完整。") }
        output.append(character)
        cursor = template.index(after: cursor)
      }
    }
    return output
  }

  static func title(_ value: String, limit: Int) -> String {
    guard value.utf16.count > limit else { return value }
    var result: String = ""
    var count: Int = 0
    for scalar in value.unicodeScalars {
      let length: Int = scalar.utf16.count
      if count + length > max(0, limit - 1) { break }
      result.unicodeScalars.append(scalar)
      count += length
    }
    return result + "…"
  }

  static func values(card: RouterPackCard?, count: String, date: String, weekday: String, plan: RouterPackMessagePlan) -> [String: String] {
    ["source": card?.source ?? "", "title": card.map { title($0.title, limit: plan.titleLimit) } ?? "", "url": card?.url ?? "", "count": count, "date": date, "weekday": weekday]
  }

  static func validate(_ plan: RouterPackMessagePlan) throws {
    let allowed: [String: String] = values(card: nil, count: String(repeating: "9", count: 20), date: "9999-12-31", weekday: "星期三", plan: plan)
    _ = try expand(plan.cardTemplate, values: allowed)
    for field in ["source", "title", "url"] {
      guard plan.cardTemplate.contains("{\(field)}") else { throw RouterPackRuntimeError.invalid("卡片模板必须保留 \(field)。") }
    }
    for header in plan.headers.values {
      let rendered: String = try expand(header, values: allowed)
      guard rendered.utf16.count + plan.continuation.utf16.count + 1 + 64 <= plan.messageLimit else { throw RouterPackRuntimeError.invalid("消息头未给完整条目保留 64 UTF-16 单位。") }
    }
  }

  static func chunks(_ cards: [RouterPackCard], plan: RouterPackMessagePlan, headerKind: String, now: Date) throws -> [String] {
    guard !cards.isEmpty else { return [] }
    let components: RouterPackClock = RouterPackClock(now)
    let header: String = try expand(plan.headers[headerKind] ?? "", values: values(card: nil, count: String(cards.count), date: components.day, weekday: components.weekdayName, plan: plan))
    let continued: String = header + plan.continuation
    var chunks: [String] = []
    var current: String = header
    var hasEntry: Bool = false
    for card in cards {
      let entry: String = try expand(plan.cardTemplate, values: values(card: card, count: String(cards.count), date: components.day, weekday: components.weekdayName, plan: plan))
      guard continued.utf16.count + entry.utf16.count <= plan.messageLimit else { throw RouterPackRuntimeError.invalid("条目 \(card.id) 含完整 URL 时超出消息限制，需人工处理。") }
      if current.utf16.count + entry.utf16.count > plan.messageLimit {
        guard hasEntry else { throw RouterPackRuntimeError.invalid("单个条目超出消息限制。") }
        chunks.append(current)
        current = continued
      }
      current += entry
      hasEntry = true
    }
    if hasEntry { chunks.append(current) }
    return chunks
  }
}

struct RouterPackClock {
  let day: String
  let hourSlot: String
  let minute: Int
  let year: Int
  let weekday: Int
  let weekdayName: String

  init(_ date: Date) {
    var calendar: Calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let components: DateComponents = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: date)
    self.year = components.year ?? 1970
    self.day = String(format: "%04d-%02d-%02d", year, components.month ?? 1, components.day ?? 1)
    self.hourSlot = day + String(format: "-%02d", components.hour ?? 0)
    self.minute = (components.hour ?? 0) * 60 + (components.minute ?? 0)
    self.weekday = components.weekday ?? 1
    self.weekdayName = ["星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"][weekday - 1]
  }

  func isWorkday(_ pack: RouterPackStoredPack, now: Date, ttl: TimeInterval) -> Bool {
    if let cached: RouterPackYearCalendar = pack.calendars[String(year)], now.timeIntervalSince(cached.fetchedAt) >= 0, now.timeIntervalSince(cached.fetchedAt) <= ttl, let override: Bool = cached.days[day] { return override }
    return (2...6).contains(weekday)
  }
}
