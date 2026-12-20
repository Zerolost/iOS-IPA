import Foundation

struct RouterPackWebsite: Sendable {
  let id: String
  let url: URL
  let prefix: String
  let fields: [String: JSONValue]
  let minute: Int
  let seenLimit: Int
}

struct RouterPackRuntimeConfiguration: Sendable {
  static let capabilities: Set<String> = ["sources.website_cards.v1", "sources.telegram_channels.v1", "delivery.durable_outbox.v1", "timing.cn_workday_quiet.v1"]
  let websites: [RouterPackWebsite]
  let channelSourceIds: [String]
  let targets: [Int64]
  let sourceFilter: [String]
  let tagFilter: [String]
  let keywordFilter: [String]
  let message: RouterPackMessagePlan
  let quietFrom: Int
  let quietTo: Int
  let flushAt: Int
  let pendingLimit: Int
  let retryLimit: Int
  let calendarTTL: TimeInterval

  init(document: RouterPackDocument, bindings: RouterPackBindings, approvedHosts: Set<String>) throws {
    guard !document.id.isEmpty, Set(document.requiredCapabilities).isSubset(of: Self.capabilities) else {
      throw RouterPackRuntimeError.invalid("不支持的 RouterPack capability 或空 ID。")
    }
    let root: [String: JSONValue] = document.root
    let definitions: [String: JSONValue] = try Self.object(root, "bindings")
    let routing: [String: JSONValue] = try Self.object(root, "routing")
    guard Set(bindings.channels).count == bindings.channels.count, !bindings.channels.contains(0), bindings.primaryChat != 0 else {
      throw RouterPackRuntimeError.invalid("绑定必须是非零、唯一的稳定 Chat ID。")
    }
    var resolved: [String: [Int64]] = [:]
    for (name, value) in definitions {
      guard let definition: [String: JSONValue] = value.objectValue else { throw RouterPackRuntimeError.invalid("无效 binding。") }
      let kind: String = try Self.string(definition, "kind")
      let required: Bool = definition["required"] == .bool(true)
      switch kind {
      case "telegram_bot": resolved[name] = []
      case "telegram_chat":
        resolved[name] = bindings.primaryChat.map { [$0] } ?? []
        if required && bindings.primaryChat == nil { throw RouterPackRuntimeError.invalid("缺少必需私聊绑定。") }
      case "telegram_channel_set":
        let minimum: Int = Int(definition["minimum"]?.intValue ?? (required ? 1 : 0))
        guard bindings.channels.count >= minimum else { throw RouterPackRuntimeError.invalid("绑定频道数量不足。") }
        resolved[name] = bindings.channels
      default: throw RouterPackRuntimeError.invalid("未知 binding 类型。")
      }
    }
    var targetIds: [Int64] = []
    for name in try Self.strings(routing, "target_bindings") {
      guard let values: [Int64] = resolved[name] else { throw RouterPackRuntimeError.invalid("目标 binding 不存在。") }
      targetIds.append(contentsOf: values)
    }
    self.targets = Array(Set(targetIds)).sorted()
    guard !targets.isEmpty else { throw RouterPackRuntimeError.invalid("至少需要一个投递目标。") }
    let filter: [String: JSONValue] = try Self.object(routing, "filter")
    self.sourceFilter = try Self.strings(filter, "source_any")
    self.tagFilter = try Self.strings(filter, "tag_any")
    self.keywordFilter = try Self.strings(filter, "keyword_any")
    let message: [String: JSONValue] = try Self.object(root, "message")
    let headers: [String: JSONValue] = try Self.object(message, "headers")
    var headerStrings: [String: String] = [:]
    for key in ["new", "merged", "morning", "catchup"] { headerStrings[key] = try Self.string(headers, key) }
    self.message = RouterPackMessagePlan(cardTemplate: try Self.string(message, "card_template"), titleLimit: try Self.integer(message, "title_max_utf16"), messageLimit: try Self.integer(message, "max_utf16"), continuation: try Self.string(message, "continuation"), headers: headerStrings)
    let timing: [String: JSONValue] = try Self.object(root, "timing")
    self.quietFrom = try Self.time(timing, "quiet_from")
    self.quietTo = try Self.time(timing, "quiet_to")
    self.flushAt = try Self.time(timing, "flush_at")
    self.pendingLimit = min(200, try Self.integer(timing, "pending_limit"))
    self.retryLimit = min(3, try Self.integer(try Self.object(root, "delivery"), "retry_max_attempts"))
    self.calendarTTL = TimeInterval(try Self.integer(try Self.object(timing, "calendar"), "ttl_days")) * 86400
    guard quietFrom < quietTo, quietTo <= flushAt, pendingLimit > 0, retryLimit > 0, self.message.titleLimit > 0, (64...3500).contains(self.message.messageLimit) else {
      throw RouterPackRuntimeError.invalid("不支持的静默、队列或消息限制。")
    }
    guard let sources: [JSONValue] = root["sources"]?.arrayValue else { throw RouterPackRuntimeError.invalid("缺少 sources。") }
    var websites: [RouterPackWebsite] = []
    var channelIds: [String] = []
    for value in sources {
      guard let source: [String: JSONValue] = value.objectValue else { throw RouterPackRuntimeError.invalid("无效 source。") }
      let id: String = try Self.string(source, "id")
      switch try Self.string(source, "kind") {
      case "website_cards":
        let url: URL = try Self.approvedURL(try Self.string(source, "url"), hosts: approvedHosts)
        let cron: [String] = try Self.string(try Self.object(source, "schedule"), "cron").components(separatedBy: " ")
        guard cron.count == 5, cron.dropFirst().allSatisfy({ $0 == "*" }), let minute: Int = Int(cron[0]), (0...59).contains(minute) else { throw RouterPackRuntimeError.invalid("仅支持每小时固定分钟 cron。") }
        websites.append(RouterPackWebsite(id: id, url: url, prefix: try Self.string(try Self.object(source, "extract"), "prefix"), fields: try Self.object(source, "fields"), minute: minute, seenLimit: min(4000, try Self.integer(source, "seen_limit"))))
      case "telegram_channels":
        let binding: String = try Self.string(source, "binding")
        guard resolved[binding] == bindings.channels, !bindings.channels.isEmpty else { throw RouterPackRuntimeError.invalid("频道来源绑定不完整。") }
        channelIds.append(id)
      default: throw RouterPackRuntimeError.invalid("运行时不支持该来源。")
      }
    }
    self.websites = websites
    self.channelSourceIds = channelIds
    try RouterPackFormatter.validate(self.message)
  }

  func accepts(source: String, tags: [String], text: String) -> Bool {
    (sourceFilter.isEmpty || sourceFilter.contains(source)) && (tagFilter.isEmpty || !Set(tagFilter).isDisjoint(with: tags)) && (keywordFilter.isEmpty || keywordFilter.contains { text.range(of: $0, options: [.caseInsensitive, .literal]) != nil })
  }

  static func approvedURL(_ text: String, hosts: Set<String>) throws -> URL {
    guard let components: URLComponents = URLComponents(string: text), components.scheme?.lowercased() == "https", components.user == nil, components.password == nil, components.port == nil || components.port == 443, let host: String = components.host?.lowercased(), !host.isEmpty, !host.contains("%"), !host.contains("\\"), !host.hasSuffix("."), hosts.contains(where: { $0.lowercased() == host }), let url: URL = components.url else { throw RouterPackRuntimeError.invalid("来源 URL 必须为已确认主机的 HTTPS 地址。") }
    return url
  }

  static func object(_ object: [String: JSONValue], _ key: String) throws -> [String: JSONValue] {
    guard case .object(let value)? = object[key] else { throw RouterPackRuntimeError.invalid("缺少对象 \(key)。") }
    return value
  }

  static func string(_ object: [String: JSONValue], _ key: String) throws -> String {
    guard case .string(let value)? = object[key] else { throw RouterPackRuntimeError.invalid("缺少字符串 \(key)。") }
    return value
  }

  static func strings(_ object: [String: JSONValue], _ key: String) throws -> [String] {
    guard case .array(let values)? = object[key] else { throw RouterPackRuntimeError.invalid("缺少数组 \(key)。") }
    return try values.map { value in
      guard case .string(let string) = value else { throw RouterPackRuntimeError.invalid("\(key) 必须为字符串列表。") }
      return string
    }
  }

  static func integer(_ object: [String: JSONValue], _ key: String) throws -> Int {
    guard case .int(let value)? = object[key], let result: Int = Int(exactly: value) else { throw RouterPackRuntimeError.invalid("缺少整数 \(key)。") }
    return result
  }

  static func time(_ object: [String: JSONValue], _ key: String) throws -> Int {
    let components: [String] = try string(object, key).components(separatedBy: ":")
    guard components.count == 2, let hour: Int = Int(components[0]), let minute: Int = Int(components[1]), (0...23).contains(hour), (0...59).contains(minute) else { throw RouterPackRuntimeError.invalid("无效时间 \(key)。") }
    return hour * 60 + minute
  }
}
