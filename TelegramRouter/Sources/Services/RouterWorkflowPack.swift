import Foundation

struct RouterWorkflowPack: Codable, Sendable, Identifiable {
  struct Limits: Codable, Sendable {
    struct Hours: Codable, Sendable {
      let from: String
      let to: String
    }
    let quietHours: Hours?
    let dailyRuns: Int
    let cooldownSeconds: Int
  }

  struct Entry: Codable, Sendable {
    let id: String
    let keywords: [String]
    let text: String
  }

  let id: String
  let name: String
  let version: String
  let description: String?
  let author: String?
  let requires: [String]
  let timezone: String
  let limits: Limits
  let knowledge: [Entry]?
  let workflows: [RouterWorkflow]

  var commands: Set<String> { Set(workflows.compactMap(\.trigger.name)) }
  var needsModel: Bool { requires.contains("ai.stream.v1") }

  static let reserved: Set<String> = Set("start help band unband ai proactive ask say compact memory bind targets test status ok chat bindall topics learn autobind update watch unwatch reset forget remember works plugins".split(separator: " ").map(String.init))

  static func resource(_ name: String) throws -> Data {
    guard let url: URL = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "RouterPack") ?? Bundle.main.url(forResource: name, withExtension: "json") else { throw RouterWorkflowError("缺少内置资源 \(name)") }
    return try Data(contentsOf: url)
  }

  static func parse(_ data: Data) throws -> Self {
    try parse(data, schema: resource("routerpack-v2.schema"))
  }

  static func parse(_ data: Data, schema: Data) throws -> Self {
    var input: RouterPackJSONParser = try RouterPackJSONParser(data: data, label: "RouterPack v2")
    var source: RouterPackJSONParser = try RouterPackJSONParser(data: schema, label: "RouterPack Schema")
    let root: RouterPackJSON = try input.parse()
    let rules: RouterPackJSON = try source.parse()
    guard rules.object?["$id"]?.string == "urn:telegram-router:routerpack:schema:2", rules.object?["additionalProperties"]?.bool == false,
          rules.object?["$schema"]?.string == "https://json-schema.org/draft/2020-12/schema" else { throw RouterWorkflowError("缺少可信 v2 规范") }
    guard root.object?["schema_version"]?.number?.int64 != 1 else { throw RouterWorkflowError("这是 v1 投递插件，请从福利与频道投递入口导入。") }
    var validator: RouterPackSchema = try RouterPackSchema(rules)
    try validator.validate(root)
    let decoder: JSONDecoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let pack: Self = try decoder.decode(Self.self, from: JSONEncoder().encode(root.jsonValue()))
    try pack.validate()
    return pack
  }

  private func validate() throws {
    func clean(_ text: String) -> Bool {
      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !text.unicodeScalars.contains { (s: Unicode.Scalar) in s.value < 32 && ![9,10,13].contains(s.value) || (0x202a...0x202e).contains(s.value) || (0x2066...0x2069).contains(s.value) }
    }
    let labels: [String] = [id, name, version, timezone] + [author, description].compactMap { $0 }
    guard labels.allSatisfy(clean), ![id, version, name, timezone, author ?? ""].contains(where: { $0.contains(where: \.isNewline) }), TimeZone(identifier: timezone) != nil else { throw RouterWorkflowError("请检查名称、版本号或时区") }
    if let quiet: Limits.Hours = limits.quietHours {
      guard quiet.from != quiet.to, quiet.from.utf8.count == 5, quiet.to.utf8.count == 5 else { throw RouterWorkflowError("静默时间无效") }
    }
    var expected: Set<String> = ["group.events.v1"]
    var seen: Set<String> = []
    var used: Set<String> = []
    var usesAI: Bool = false
    for entry: Entry in knowledge ?? [] {
      guard seen.insert(entry.id).inserted, !entry.id.contains(where: \.isNewline), clean(entry.text), entry.keywords.allSatisfy(clean) else { throw RouterWorkflowError("知识条目重复或无有效内容") }
      expected.insert("knowledge.inline.v1")
    }
    seen.removeAll()
    for flow: RouterWorkflow in workflows {
      let key: String = flow.id
      func fail(_ reason: String) -> RouterWorkflowError { RouterWorkflowError("\(key) · \(reason)") }
      guard seen.insert(key).inserted, !key.contains(where: \.isNewline), clean(flow.name), !flow.name.contains(where: \.isNewline) else { throw fail("流程标识重复或名称无效") }
      let trigger: RouterWorkflow.Trigger = flow.trigger
      if let command: String = trigger.name {
        guard !command.contains(where: \.isNewline), !Self.reserved.contains(command), used.insert(command).inserted else { throw fail("命令 /\(command) 已保留或重复") }
      }
      guard flow.audience != "admins" || trigger.kind == "command" else { throw fail("管理员权限仅供命令使用") }
      if let condition: RouterWorkflow.Filter = flow.when {
        let words: [String] = (condition.any ?? []) + (condition.all ?? []) + (condition.none ?? [])
        guard words.allSatisfy(clean), (condition.minChars ?? 0) <= (condition.maxChars ?? 4096), !(condition.media == "text" && trigger.kind == "photo") else { throw fail("触发条件互相冲突或含空关键词") }
      }
      let context: RouterWorkflow.Context = flow.context
      let ai: [RouterWorkflow.Step] = flow.steps.filter { $0.kind == "ai" }
      if trigger.scheduled {
        guard flow.output == "say", context.scope == "group", flow.when == nil else { throw fail("主动任务须使用本群上下文及独立发言，不能附消息条件") }
        if let time: String = trigger.at, time.utf8.count != 5 || quiet(at: time) { throw fail("定时与静默窗口冲突") }
        expected.insert("timing.proactive.v1")
      }
      expected.insert("group.\(flow.output).v1")
      if context.scope != "current" { expected.insert("memory.recent.v1") }
      if context.summary { expected.insert("memory.summary.v1") }
      if context.images > 0 { expected.insert("ai.vision.v1") }
      if let policy: RouterWorkflow.Context.Policy = context.policy {
        guard !context.summary, !ai.isEmpty,
          policy.identities == "named" || policy.identities == "anonymous",
          policy.quotes == "include" || policy.quotes == "omit" else { throw fail("上下文策略与摘要或工作流类型冲突") }
        expected.insert("context.policy.v1")
      }
      guard context.scope != "current" || context.recent == 1, !context.summary || context.scope == "group", context.images <= context.recent else { throw fail("上下文范围与摘要、历史或图片数量冲突") }
      if ai.isEmpty {
        guard flow.steps.count == 1, let template: String = flow.steps.first?.template, clean(template), context.images == 0, !context.summary else { throw fail("固定文本必须单独使用，不能索取图片或摘要") }
        _ = try RouterWorkflow.render(template, fields: [:])
      } else {
        usesAI = true
        expected.insert("ai.stream.v1")
        guard flow.steps.last?.kind == "ai", ai.count <= 2 else { throw fail("最多两步 AI，最后一步输出正文") }
        for (index, step): (Int, RouterWorkflow.Step) in flow.steps.enumerated() {
          guard let instruction: String = step.instruction, clean(instruction) else { throw fail("不能混用固定文本或空提示词") }
          if step.kind == "gate" {
            guard index == 0 else { throw fail("条件判定只允许出现在第一步") }
            expected.insert("ai.gate.v1")
          }
          if step.task == "describe", context.images == 0 { throw fail("看图任务缺少图片额度") }
          if let result: RouterWorkflow.Result = step.result {
            try result.validateContract()
            expected.insert("ai.result.json.v1")
          }
        }
      }
    }
    guard knowledge == nil || usesAI else { throw RouterWorkflowError("本地模板不使用模型知识条目") }
    let difference: Set<String> = expected.symmetricDifference(requires)
    guard difference.isEmpty else { throw RouterWorkflowError("能力须与实际使用完全一致，请检查 " + difference.sorted().joined(separator: "、")) }
  }

  func quiet(at clock: String) -> Bool {
    guard let hours: Limits.Hours = limits.quietHours else { return false }
    if hours.from < hours.to { return clock >= hours.from && clock < hours.to }
    return clock >= hours.from || clock < hours.to
  }

  func local(_ date: Date) -> (day: String, clock: String, weekday: Int) {
    var calendar: Calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: timezone) ?? .gmt
    let parts: DateComponents = calendar.dateComponents([.year,.month,.day,.hour,.minute,.weekday], from: date)
    return (String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0), String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0), ((parts.weekday ?? 1) + 5) % 7 + 1)
  }

  func lookup(_ text: String) -> [Entry] {
    (knowledge ?? []).compactMap { (entry: Entry) -> (Int, Entry)? in
      let hits: Int = entry.keywords.filter { text.localizedCaseInsensitiveContains($0) }.count
      return hits > 0 ? (hits, entry) : nil
    }.sorted { a, b in a.0 != b.0 ? a.0 > b.0 : a.1.id < b.1.id }.prefix(3).map { $0.1 }
  }
}

struct RouterWorkflowError: LocalizedError {
  let reason: String
  init(_ reason: String) { self.reason = reason }
  var errorDescription: String? { reason }
}

struct RouterWorkflow: Codable, Sendable, Identifiable {
  struct Trigger: Codable, Sendable {
    let kind: String
    let name: String?
    let at: String?
    let weekdays: [Int]?
    var scheduled: Bool { kind == "idle" || kind == "daily" }
  }
  struct Filter: Codable, Sendable {
    let any: [String]?
    let all: [String]?
    let none: [String]?
    let minChars: Int?
    let maxChars: Int?
    let media: String?

    func accepts(_ text: String, image: Bool) -> Bool {
      let hit: (String) -> Bool = { word in text.localizedCaseInsensitiveContains(word) }
      guard media != "image" || image, media != "text" || !image,
            text.count >= (minChars ?? 0), text.count <= (maxChars ?? Int.max),
            any?.contains(where: hit) ?? true, all?.allSatisfy(hit) ?? true else { return false }
      return !(none?.contains(where: hit) ?? false)
    }
  }
  struct Context: Codable, Sendable {
    struct Policy: Codable, Sendable {
      let maxAgeSeconds: Int
      let includeBots: Bool
      let identities: String
      let quotes: String
      let inputTokens: Int
    }
    let scope: String
    let recent: Int
    let summary: Bool
    let images: Int
    let policy: Policy?
  }
  struct Result: Codable, Sendable {
    let format: String
    let schema: JSONValue

    func validateContract() throws {
      guard format == "json", schema.objectValue?["type"] == .string("object") else { throw RouterWorkflowError("结果契约须为 JSON 对象") }
      var nodes: Int = 0
      try Self.check(schema, depth: 0, nodes: &nodes)
    }

    func specification() throws -> String {
      try validateContract()
      let encoder: JSONEncoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      return String(decoding: try encoder.encode(schema), as: UTF8.self)
    }

    func validate(_ text: String) throws -> String {
      try validateContract()
      let trimmed: String = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, trimmed.utf8.count <= 32768 else { throw RouterWorkflowError("结构化结果为空或超过 32 KiB") }
      var input: RouterPackJSONParser = try RouterPackJSONParser(data: Data(trimmed.utf8), label: "工作流结构化结果")
      var rules: RouterPackJSONParser = try RouterPackJSONParser(data: JSONEncoder().encode(schema), label: "工作流结果契约")
      var validator: RouterPackSchema = try RouterPackSchema(rules.parse())
      try validator.validate(input.parse())
      return trimmed
    }

    private static func integer(_ value: JSONValue?) -> Int64? {
      guard case .int(let number) = value else { return nil }
      return number
    }

    private static func check(_ value: JSONValue, depth: Int, nodes: inout Int) throws {
      nodes += 1
      guard depth <= 6, nodes <= 128, case .object(let fields) = value,
        case .string(let type) = fields["type"] else { throw RouterWorkflowError("结果契约层级、节点或类型无效") }
      guard let bytes: Data = try? JSONEncoder().encode(value), bytes.count <= 8192 else { throw RouterWorkflowError("结果契约超过 8 KiB") }
      let allowed: Set<String>
      switch type {
      case "object": allowed = ["type", "properties", "required", "additionalProperties"]
      case "array": allowed = ["type", "items", "minItems", "maxItems"]
      case "string": allowed = ["type", "minLength", "maxLength", "enum"]
      case "integer", "number": allowed = ["type", "minimum", "maximum"]
      case "boolean", "null": allowed = ["type"]
      default: throw RouterWorkflowError("结果契约含不支持的类型")
      }
      guard Set(fields.keys).isSubset(of: allowed) else { throw RouterWorkflowError("结果契约含未知关键字，不允许引用、表达式或正则") }
      switch type {
      case "object":
        guard fields["additionalProperties"] == .bool(false), case .object(let properties) = fields["properties"],
          !properties.isEmpty, properties.count <= 24, case .array(let required) = fields["required"],
          Set(required).count == required.count else { throw RouterWorkflowError("对象契约须显式封闭并声明 properties 与 required") }
        for (key, child): (String, JSONValue) in properties {
          guard key.range(of: "^[a-z][a-z0-9_]{0,47}$", options: .regularExpression) != nil,
            !["constructor", "prototype"].contains(key) else { throw RouterWorkflowError("结果字段名须为安全的小写标识") }
          try check(child, depth: depth + 1, nodes: &nodes)
        }
        guard required.allSatisfy({ (entry: JSONValue) in
          guard case .string(let name) = entry else { return false }
          return properties[name] != nil
        }) else { throw RouterWorkflowError("结果契约 required 引用了不存在的字段") }
      case "array":
        guard let child: JSONValue = fields["items"], let maximum: Int64 = integer(fields["maxItems"]),
          (1...32).contains(maximum) else { throw RouterWorkflowError("数组契约须限定 1–32 个项目") }
        if fields["minItems"] != nil {
          guard let minimum: Int64 = integer(fields["minItems"]), (0...maximum).contains(minimum) else { throw RouterWorkflowError("数组契约上下限无效") }
        }
        try check(child, depth: depth + 1, nodes: &nodes)
      case "string":
        guard let maximum: Int64 = integer(fields["maxLength"]), (1...4000).contains(maximum) else { throw RouterWorkflowError("字符串契约须限定 1–4000 字符") }
        if fields["minLength"] != nil {
          guard let minimum: Int64 = integer(fields["minLength"]), (0...maximum).contains(minimum) else { throw RouterWorkflowError("字符串契约上下限无效") }
        }
        if let variants: JSONValue = fields["enum"] {
          guard case .array(let values) = variants, !values.isEmpty, values.count <= 32, Set(values).count == values.count,
            values.allSatisfy({ (entry: JSONValue) in
              guard case .string(let text) = entry else { return false }
              return text.unicodeScalars.count <= maximum && text.unicodeScalars.count >= (integer(fields["minLength"]) ?? 0)
            }) else { throw RouterWorkflowError("结果枚举须为契约范围内的唯一字符串") }
        }
      case "number", "integer":
        guard let minimum: Int64 = integer(fields["minimum"]), let maximum: Int64 = integer(fields["maximum"]),
          minimum >= -1_000_000_000, maximum <= 1_000_000_000, minimum <= maximum else { throw RouterWorkflowError("数值契约须提供 ±10 亿内的有效边界") }
      default: break
      }
    }
  }
  struct Step: Codable, Sendable {
    let kind: String
    let task: String?
    let instruction: String?
    let maxTokens: Int?
    let temperature: Double?
    let template: String?
    let result: Result?
  }
  let id: String
  let name: String
  let priority: Int
  let trigger: Trigger
  let when: Filter?
  let audience: String
  let context: Context
  let steps: [Step]
  let output: String

  static func render(_ template: String, fields: [String: String]) throws -> String {
    var result: String = ""
    var token: String?
    for ch: UnicodeScalar in template.unicodeScalars {
      switch ch.value {
      case 123:
        guard token == nil else { throw RouterWorkflowError("模板不允许嵌套变量") }
        token = ""
      case 125:
        guard let key: String = token, ["text", "sender", "group", "date", "quote"].contains(key) else { throw RouterWorkflowError("模板只支持 text、sender、group、date 和 quote") }
        result += fields[key] ?? ""
        token = nil
      default:
        if token == nil { result.unicodeScalars.append(ch) } else { token?.unicodeScalars.append(ch) }
      }
      guard result.utf8.count <= 16384 else { throw RouterWorkflowError("模板展开超出 16 KiB") }
    }
    guard token == nil else { throw RouterWorkflowError("模板变量未闭合") }
    return result
  }
}
