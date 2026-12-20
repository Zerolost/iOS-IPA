import Foundation

@main
struct RouterWorkflowHarness {
  static func replace(_ value: JSONValue, path: [String], with replacement: JSONValue) -> JSONValue {
    guard let first: String = path.first else { return replacement }
    switch value {
    case .object(var map):
      guard let child: JSONValue = map[first] else { fatalError("missing mutation key \(first)") }
      map[first] = replace(child, path: Array(path.dropFirst()), with: replacement)
      return .object(map)
    case .array(var items):
      guard let index: Int = Int(first), items.indices.contains(index) else { fatalError("missing mutation index \(first)") }
      items[index] = replace(items[index], path: Array(path.dropFirst()), with: replacement)
      return .array(items)
    default: fatalError("mutation passed scalar")
    }
  }

  static func json(_ value: JSONValue) throws -> Data {
    try JSONEncoder().encode(value)
  }

  static func rejected(_ data: Data, schema: Data, label: String) throws {
    do {
      _ = try RouterWorkflowPack.parse(data, schema: schema)
      fatalError("unsafe workflow accepted: \(label)")
    } catch let error as RouterWorkflowError {
      guard !error.reason.isEmpty else { fatalError("empty validation error: \(label)") }
    } catch let error as RouterPackImportError {
      guard !error.localizedDescription.isEmpty else { fatalError("empty schema error: \(label)") }
    }
  }

  static func main() throws {
    guard CommandLine.arguments.count == 7 else { fatalError("provide schema and four sample plugins and v1") }
    let schema: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    var accepted: Int = 0
    let paths: [String] = Array(CommandLine.arguments.dropFirst(2).dropLast())
    for path: String in paths {
      let data: Data = try Data(contentsOf: URL(fileURLWithPath: path))
      do {
        let pack: RouterWorkflowPack = try RouterWorkflowPack.parse(data, schema: schema)
        guard !pack.commands.contains(where: { RouterWorkflowPack.reserved.contains($0) }), pack.id != "" else { fatalError("pack constraints failed: \(path)") }
        accepted += 1
      } catch { fatalError("sample failed \(path): \(error.localizedDescription)") }
    }
    let v1: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments.last!))
    do {
      _ = try RouterWorkflowPack.parse(v1, schema: schema)
      fatalError("v1 was accepted as v2")
    } catch {}
    let unsafe: String = "https://example.test"
    let fields: [String: String] = ["text": unsafe, "sender": "<@x>", "group": "G", "date": "2026-12-18", "quote": "{sender}"]
    let rendered: String = try RouterWorkflow.render("{text} · {sender} · {quote}", fields: fields)
    guard rendered == "\(unsafe) · <@x> · {sender}" else { fatalError("template expansion was recursive") }
    for invalid: String in ["{cmd}", "{text", "{{text}}", "}"] {
      do { _ = try RouterWorkflow.render(invalid, fields: fields); fatalError("unsafe template accepted: \(invalid)") } catch {}
    }
    let faqData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[4]))
    let faq: RouterWorkflowPack = try RouterWorkflowPack.parse(faqData, schema: schema)
    let matches: [RouterWorkflowPack.Entry] = faq.lookup("请问如何绑定机器人？")
    guard matches.first?.id == "bind" else { fatalError("keyword knowledge lookup failed") }
    let zoneData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[3]))
    let digest: RouterWorkflowPack = try RouterWorkflowPack.parse(zoneData, schema: schema)
    let point: Date = ISO8601DateFormatter().date(from: "2026-12-18T18:30:00+08:00")!
    let local: (day: String, clock: String, weekday: Int) = digest.local(point)
    let scheduled: RouterWorkflow.Trigger? = digest.workflows.first(where: { $0.id == "evening" })?.trigger
    guard local.day == "2026-12-18", local.clock == "18:30", local.weekday == 5,
      scheduled?.weekdays == [1,2,3,4,5] else { fatalError("timezone or daily schedule failed") }
    let copilotData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
    let copilotJSON: JSONValue = try JSONDecoder().decode(JSONValue.self, from: copilotData)
    guard let flows: [JSONValue] = copilotJSON.objectValue?["workflows"]?.arrayValue,
      let triage: [JSONValue] = flows.first(where: { $0.objectValue?["id"]?.stringValue == "sort" })?.objectValue?["steps"]?.arrayValue,
      let resultObject: JSONValue = triage.first?.objectValue?["result"] else { fatalError("structured result sample missing") }
    let result: RouterWorkflow.Result = try JSONDecoder().decode(RouterWorkflow.Result.self, from: json(resultObject))
    let validResult: String = "{\"category\":\"bug\",\"reason\":\"缺少输入校验\"}"
    guard try result.validate(validResult) == validResult else { fatalError("valid structured result rejected") }
    for invalid: String in ["{\"category\":\"unsafe\",\"reason\":\"x\"}", "{\"category\":\"bug\",\"reason\":\"x\",\"extra\":true}", "{\"category\":\"bug\",\"category\":\"request\",\"reason\":\"x\"}", "```json\n\(validResult)\n```", "\(validResult) trailing"] {
      do { _ = try result.validate(invalid); fatalError("invalid structured result accepted: \(invalid)") } catch {}
    }
    let unsafeCategory: JSONValue = .object(["type": .string("string"), "enum": .array([.string("bug")]), "maxLength": .int(16), "pattern": .string("(a+)+$")])
    let unsafeResult: JSONValue = replace(copilotJSON, path: ["workflows","5","steps","0","result","schema","properties","category"], with: unsafeCategory)
    try rejected(json(unsafeResult), schema: schema, label: "untrusted result regex")
    try rejected(json(replace(copilotJSON, path: ["workflows","0","trigger","name"], with: .string("chat"))), schema: schema, label: "reserved built-in command")
    try rejected(try json(replace(copilotJSON, path: ["requires"], with: .array([.string("group.events.v1")]))), schema: schema, label: "under-declared capabilities")
    try rejected(json(replace(copilotJSON, path: ["workflows","1","context","images"], with: .int(3))), schema: schema, label: "images exceed recent context")
    var unknown: [String: JSONValue] = copilotJSON.objectValue ?? [:]
    unknown["unexpected"] = .string("network")
    try rejected(json(.object(unknown)), schema: schema, label: "root unknown field")
    var bytes: [UInt8] = Array(copilotData)
    bytes.insert(contentsOf: Data([0xef,0xbb,0xbf]), at: 0)
    try rejected(Data(bytes), schema: schema, label: "UTF8 BOM")
    let digestJSON: JSONValue = try JSONDecoder().decode(JSONValue.self, from: zoneData)
    let invalidQuiet: JSONValue = replace(digestJSON, path: ["limits","quiet_hours","from"], with: .string("14:00"))
    let alteredQuiet: JSONValue = replace(invalidQuiet, path: ["limits","quiet_hours","to"], with: .string("14:00"))
    try rejected(json(alteredQuiet), schema: schema, label: "empty quiet window")
    print("RouterWorkflowHarness PASS: \(accepted) valid/versioned packs; v1 rejection; reserved command, exact capability, image scope, unknown field, BOM and quiet-window negatives; safe templates; inline knowledge; Asia/Shanghai calendar")
  }
}
