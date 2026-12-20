import Foundation

struct RouterPackHarnessFailure: LocalizedError {
  let errorDescription: String?
}

struct RouterPackImportChecks {
  let schemaData: Data
  let baseline: JSONValue
  var passed: Int = 0

  mutating func accept(_ name: String, _ data: Data, schema: Data? = nil) throws -> RouterPackDocument {
    do {
      let result: RouterPackDocument = try RouterPackImporter.parse(data, schemaData: schema ?? schemaData)
      passed += 1
      return result
    } catch { throw RouterPackHarnessFailure(errorDescription: "ACCEPT failed [\(name)]: \(error.localizedDescription)") }
  }

  mutating func reject(_ name: String, _ data: Data, schema: Data? = nil) throws {
    var rejected: Bool = false
    do { _ = try RouterPackImporter.parse(data, schemaData: schema ?? schemaData) }
    catch {
      guard error is RouterPackImportError, !error.localizedDescription.isEmpty else { throw RouterPackHarnessFailure(errorDescription: "unexpected error [\(name)]: \(error)") }
      rejected = true
    }
    guard rejected else { throw RouterPackHarnessFailure(errorDescription: "REJECT unexpectedly accepted [\(name)]") }
    passed += 1
  }

  mutating func mutation(_ name: String, _ path: [String], _ value: JSONValue) throws {
    try reject(name, Self.encode(Self.replacing(baseline, path[...], value)))
  }

  static func encode(_ value: JSONValue) throws -> Data {
    let encoder: JSONEncoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value)
  }

  static func replacing(_ value: JSONValue, _ path: ArraySlice<String>, _ replacement: JSONValue?) throws -> JSONValue {
    guard let first: String = path.first else {
      guard let replacement: JSONValue = replacement else { throw RouterPackHarnessFailure(errorDescription: "cannot remove root") }
      return replacement
    }
    switch value {
    case .object(var object):
      if path.count == 1 { object[first] = replacement }
      else {
        guard let child: JSONValue = object[first] else { throw RouterPackHarnessFailure(errorDescription: "missing test path " + first) }
        object[first] = try replacing(child, path.dropFirst(), replacement)
      }
      return .object(object)
    case .array(var array):
      guard let index: Int = Int(first), array.indices.contains(index) else { throw RouterPackHarnessFailure(errorDescription: "invalid test index") }
      if path.count == 1 && replacement == nil { array.remove(at: index) }
      else { array[index] = try replacing(array[index], path.dropFirst(), replacement) }
      return .array(array)
    default: throw RouterPackHarnessFailure(errorDescription: "test path traverses scalar")
    }
  }

  mutating func parser(_ name: String, _ raw: Data, valid: Bool) throws {
    var accepted: Bool = false
    do {
      var parser: RouterPackJSONParser = try RouterPackJSONParser(data: raw, label: "test")
      _ = try parser.parse()
      accepted = true
    } catch {}
    guard accepted == valid else { throw RouterPackHarnessFailure(errorDescription: "strict parser mismatch [\(name)]") }
    passed += 1
  }

  mutating func schema(_ name: String, value: String, rules: String, valid: Bool) throws {
    var accepted: Bool = false
    do {
      var valueParser: RouterPackJSONParser = try RouterPackJSONParser(data: Data(value.utf8), label: "value")
      let parsed: RouterPackJSON = try valueParser.parse()
      var ruleParser: RouterPackJSONParser = try RouterPackJSONParser(data: Data(rules.utf8), label: "schema")
      var validator: RouterPackSchema = try RouterPackSchema(ruleParser.parse())
      try validator.validate(parsed)
      accepted = true
    } catch {}
    guard accepted == valid else { throw RouterPackHarnessFailure(errorDescription: "schema mismatch [\(name)]") }
    passed += 1
  }

  mutating func cover(_ value: JSONValue, schema: RouterPackJSON, path: [String]) throws {
    guard let rules: [String: RouterPackJSON] = schema.object else { return }
    let name: String = path.joined(separator: "/")
    if let variants: [RouterPackJSON] = rules["oneOf"]?.array {
      guard case .object(let object) = value else { throw RouterPackHarnessFailure(errorDescription: "variant test expects object") }
      let kind: String? = object["kind"]?.stringValue
      guard let branch: RouterPackJSON = variants.first(where: { (variant: RouterPackJSON) in variant.object?["properties"]?.object?["kind"]?.object?["const"]?.string == kind }) else { throw RouterPackHarnessFailure(errorDescription: "cannot select fixture schema branch") }
      try cover(value, schema: branch, path: path)
      return
    }
    if rules["const"] != nil {
      try mutation("const " + name, path, .null)
      return
    }
    if rules["enum"] != nil { try mutation("enum " + name, path, .string("unknown-capability")) }
    switch value {
    case .object(let object):
      try mutation("object type " + name, path, .array([]))
      var unknown: [String: JSONValue] = object
      unknown["__unexpected"] = .null
      try mutation("unknown field " + name, path, .object(unknown))
      for item: RouterPackJSON in rules["required"]?.array ?? [] {
        if let key: String = item.string { try reject("required " + name + "/" + key, Self.encode(Self.replacing(baseline, (path + [key])[...], nil))) }
      }
      for key: String in object.keys.sorted() {
        if let child: JSONValue = object[key], let childSchema: RouterPackJSON = rules["properties"]?.object?[key] { try cover(child, schema: childSchema, path: path + [key]) }
        else if let child: JSONValue = object[key], let childSchema: RouterPackJSON = rules["patternProperties"]?.object?.values.first { try cover(child, schema: childSchema, path: path + [key]) }
      }
    case .array(let array):
      try mutation("array type " + name, path, .object([:]))
      if let minimum: Int64 = rules["minItems"]?.number?.int64, minimum > 0 { try mutation("minItems " + name, path, .array([])) }
      if let maximum: Int64 = rules["maxItems"]?.number?.int64, let first: JSONValue = array.first { try mutation("maxItems " + name, path, .array(Array(repeating: first, count: Int(maximum) + 1))) }
      if rules["uniqueItems"]?.bool == true, let first: JSONValue = array.first { try mutation("uniqueItems " + name, path, .array([first, first])) }
      if let items: RouterPackJSON = rules["items"] {
        for (offset, child): (Int, JSONValue) in array.enumerated() { try cover(child, schema: items, path: path + [String(offset)]) }
      }
    case .string:
      try mutation("string type " + name, path, .int(1))
      if rules["minLength"] != nil { try mutation("minLength " + name, path, .string("")) }
      if let maximum: Int64 = rules["maxLength"]?.number?.int64 { try mutation("maxLength " + name, path, .string(String(repeating: "x", count: Int(maximum) + 1))) }
    case .int:
      try mutation("integer bool " + name, path, .bool(true))
      try mutation("integer string " + name, path, .string("1"))
      try mutation("integer fraction " + name, path, .double(1.5))
      if let minimum: Int64 = rules["minimum"]?.number?.int64 { try mutation("minimum " + name, path, .int(minimum - 1)) }
      if let maximum: Int64 = rules["maximum"]?.number?.int64 { try mutation("maximum " + name, path, .int(maximum + 1)) }
    case .bool: try mutation("boolean type " + name, path, .int(1))
    default: break
    }
  }
}

@main
struct RouterPackImportHarness {
  static func main() throws {
    guard CommandLine.arguments.count == 3 else { throw RouterPackHarnessFailure(errorDescription: "usage: RouterPackImportHarness plugin.json routerpack-v1.schema.json") }
    let pluginData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
    let schemaData: Data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
    let original: RouterPackDocument = try RouterPackImporter.parse(pluginData, schemaData: schemaData)
    var checks: RouterPackImportChecks = RouterPackImportChecks(schemaData: schemaData, baseline: .object(original.root))
    let document: RouterPackDocument = try checks.accept("supplied plugin", pluginData)
    guard document.id == "ai-welfare", document.version == "1.0.0", !document.enabled, Set(document.requiredCapabilities) == RouterPackImporter.capabilities else { throw RouterPackHarnessFailure(errorDescription: "document contract mismatch") }
    let persisted: Data = try JSONEncoder().encode(document)
    guard try JSONDecoder().decode(RouterPackDocument.self, from: persisted) == document else { throw RouterPackHarnessFailure(errorDescription: "Codable round trip mismatch") }
    checks.passed += 2
    let cases: [(String, [String], JSONValue)] = [
      ("unknown root field", ["script"], .string("run()")),
      ("unsupported major", ["schema_version"], .int(2)),
      ("inline bot token", ["bindings", "bot", "token"], .string("not-a-credential")),
      ("unknown nested field", ["timing", "execute"], .string("command")),
      ("invalid target reference", ["routing", "target_bindings"], .array([.string("missing")])),
      ("bot used as target", ["routing", "target_bindings"], .array([.string("bot")])),
      ("invalid channel reference", ["sources", "1", "binding"], .string("primary_chat")),
      ("optional source channels", ["bindings", "channels", "required"], .bool(false)),
      ("duplicate source id", ["sources", "1", "id"], .string("website")),
      ("missing capability", ["requires"], .array([.string("sources.website_cards.v1")])),
      ("loop guard disabled", ["routing", "skip_origin_chat"], .bool(false)),
      ("own echo guard disabled", ["routing", "ignore_recorded_outgoing"], .bool(false)),
      ("non-data extractor", ["sources", "0", "extract", "kind"], .string("javascript_eval")),
      ("template expression", ["message", "card_template"], .string("{process.env.KEY}")),
      ("invalid template braces", ["message", "card_template"], .string("{{title}}")),
      ("unsafe retry mode", ["delivery", "ambiguous_result"], .string("retry_now")),
      ("cross-midnight quiet window", ["timing", "quiet_from"], .string("23:00")),
      ("flush inside quiet window", ["timing", "flush_at"], .string("05:30")),
      ("state namespace collision", ["delivery", "namespace"], .string("routerpack.other.v1")),
      ("zero channel minimum", ["bindings", "channels", "minimum"], .int(0)),
      ("history replay", ["sources", "1", "history"], .string("all")),
      ("invalid chunk size", ["message", "max_utf16"], .int(5000)),
      ("unconditional archive claim", ["message", "archive_footer_requires_ack"], .bool(false)),
      ("channels omitted from targets", ["routing", "target_bindings"], .array([.string("primary_chat")])),
      ("optional active bot", ["bindings", "bot", "required"], .bool(false)),
      ("card URL and source omitted", ["message", "card_template"], .string("{title}")),
      ("oversize UTF16 card template", ["message", "card_template"], .string(String(repeating: "🐟", count: 1750) + "{source}{title}{url}")),
      ("unknown capability", ["requires"], .array([.string("execute.shell.v1")])),
      ("bot reference is chat", ["routing", "bot_binding"], .string("primary_chat")),
      ("missing bot reference", ["routing", "bot_binding"], .string("absent")),
      ("missing channel reference", ["sources", "1", "binding"], .string("absent")),
      ("zero-length quiet window", ["timing", "quiet_to"], .string("00:00")),
      ("invalid flush time", ["timing", "flush_at"], .string("24:00")),
      ("header expression", ["message", "headers", "new"], .string("{source}")),
      ("header nested braces", ["message", "headers", "new"], .string("{{count}}")),
      ("header dangling open brace", ["message", "headers", "new"], .string("{count")),
      ("header dangling closing brace", ["message", "headers", "new"], .string("count}")),
      ("card header variable", ["message", "card_template"], .string("{source}{title}{url}{count}")),
      ("card empty placeholder", ["message", "card_template"], .string("{source}{title}{url}{}")),
      ("id final newline", ["id"], .string("ai-welfare\n")),
      ("version final newline", ["version"], .string("1.0.0\n")),
      ("provenance traversal", ["provenance", "files", "0", "path"], .string("a/../b")),
      ("provenance backslash", ["provenance", "files", "0", "path"], .string("a\\b")),
      ("provenance absolute", ["provenance", "files", "0", "path"], .string("/etc/passwd")),
      ("duplicate filter", ["routing", "filter", "keyword_any"], .array([.string("x"), .string("x")])),
      ("empty filter item", ["routing", "filter", "tag_any"], .array([.string("")])),
      ("too long filter item", ["routing", "filter", "source_any"], .array([.string(String(repeating: "x", count: 201))]))
    ]
    for (name, path, value): (String, [String], JSONValue) in cases { try checks.mutation(name, path, value) }
    let unsafeURLs: [String] = [
      "http://example.com/", "file:///etc/passwd", "https://127.0.0.1/", "https://10.0.0.1/",
      "https://localhost/", "https://user:password@example.com/", "https://2130706433/", "https://127.1/",
      "https://0x7f000001/", "https://0177.0.0.1/", "https://%31%32%37.0.0.1/", "https://localhost./",
      "https://example.com:99999/", "https://example.com:0/", "https://example.com:/", "https://example.com:-1/",
      "https://example.com:+443/", "https://example.com:443x/", "https://@example.com/", "https:///example.com/",
      "https://example.com\\@127.0.0.1/", "https://example.com/#fragment", "https://exa mple.com/",
      "https://example.com/%ZZ", "https://example.com/%", "https://example.com/\n", "https://example.com/🐟",
      "https://169.254.169.254/", "https://100.64.0.1/", "https://172.31.255.255/", "https://192.168.1.1/",
      "https://0.0.0.0/", "https://224.0.0.1/", "https://255.255.255.255/", "https://198.18.0.1/",
      "https://192.0.2.1/", "https://198.51.100.1/", "https://203.0.113.1/", "https://router.local/",
      "https://host.internal/", "https://example..com/", "https://-example.com/", "https://example.com../",
      "https://127.000.0.1/", "https://0x7f.0.0.1/", "https://0x7f.0x0.0x0.0x1/", "https://999.1.1.1/",
      "https://[::1]/", "https://[::]/", "https://[fc00::1]/", "https://[fe80::1]/", "https://[ff02::1]/",
      "https://[::ffff:127.0.0.1]/", "https://[::ffff:8.8.8.8]/", "https://[2002:7f00:1::]/",
      "https://[2001:db8::1]/", "https://[3fff::1]/", "https://[fe80::1%25en0]/", "https://[2001:::1]/",
      "https://[2001:4860::8888]:0/", "https://[2001:4860::8888]evil/", "https://2001:4860::8888/"
    ]
    for (offset, url): (Int, String) in unsafeURLs.enumerated() { try checks.mutation("unsafe URL \(offset)", ["sources", "0", "url"], .string(url)) }
    for url: String in ["https://example.com/", "https://example.com.:443/a%20b?q=x%2Fy", "https://8.8.8.8/", "https://[2001:4860:4860::8888]/", "https://[2606:4700::1111]:8443/"] {
      _ = try checks.accept("public URL", RouterPackImportChecks.encode(RouterPackImportChecks.replacing(checks.baseline, ["sources", "0", "url"][...], .string(url))))
    }
    var changed: JSONValue = try RouterPackImportChecks.replacing(checks.baseline, ["message", "headers", "new"][...], .string(String(repeating: "🐟", count: 1000)))
    changed = try RouterPackImportChecks.replacing(changed, ["message", "max_utf16"][...], .int(1024))
    try checks.reject("expanded UTF16 header exceeds reduced budget", RouterPackImportChecks.encode(changed))
    changed = try RouterPackImportChecks.replacing(changed, ["message", "headers", "new"][...], .string(String(repeating: "{count}", count: 50)))
    try checks.reject("20-digit count expansion budget", RouterPackImportChecks.encode(changed))
    changed = try RouterPackImportChecks.replacing(changed, ["message", "headers", "new"][...], .string(String(repeating: "x", count: 600)))
    changed = try RouterPackImportChecks.replacing(changed, ["message", "card_template"][...], .string(String(repeating: "x", count: 400) + "{source}{title}{url}"))
    try checks.reject("combined header plus minimum card budget", RouterPackImportChecks.encode(changed))
    changed = try RouterPackImportChecks.replacing(checks.baseline, ["version"][...], .string("2.7.0"))
    let update: RouterPackDocument = try checks.accept("stable namespace on version update", RouterPackImportChecks.encode(changed))
    guard update.root["delivery"] == document.root["delivery"] else { throw RouterPackHarnessFailure(errorDescription: "namespace changed") }
    changed = try RouterPackImportChecks.replacing(checks.baseline, ["routing", "filter", "keyword_any"][...], .array([.string("é"), .string("e\u{0301}")]))
    _ = try checks.accept("distinct Unicode scalar filter strings", RouterPackImportChecks.encode(changed))
    let canonicalData: Data = try RouterPackImportChecks.encode(checks.baseline)
    let canonicalText: String = String(decoding: canonicalData, as: UTF8.self)
    for number: String in ["1.00000000000000000000000000000001", "1.0000000000000001", "0.999999999999999999999999999999999", "true", "\"1\"", "1e999", "1e-999"] {
      try checks.reject("exact major rejects " + number, Data(canonicalText.replacingOccurrences(of: "\"schema_version\":1", with: "\"schema_version\":" + number).utf8))
    }
    _ = try checks.accept("mathematical integer numeric const", Data(canonicalText.replacingOccurrences(of: "\"schema_version\":1", with: "\"schema_version\":1.0e0").utf8))
    let invalidJSON: [(String, String)] = [
      ("duplicate JSON keys", "{\"format\":\"routerpack\",\"format\":\"routerpack\"}"),
      ("escaped duplicate keys", "{\"a\":1,\"\\u0061\":2}"),
      ("escaped slash duplicate keys", "{\"/\":1,\"\\/\":2}"),
      ("surrogate pair duplicate keys", "{\"🐟\":1,\"\\ud83d\\udc1f\":2}"),
      ("nested duplicate keys", "{\"x\":[{\"id\":1,\"\\u0069d\":2}]}"),
      ("NaN JSON", "{\"number\":NaN}"), ("Infinity JSON", "{\"number\":Infinity}"),
      ("negative Infinity JSON", "{\"number\":-Infinity}"), ("exponent overflow JSON", "{\"number\":1e999}"),
      ("unpaired surrogate value", "{\"name\":\"\\ud800\"}"),
      ("unpaired surrogate key", "{\"\\udfff\":\"value\"}"),
      ("wrong surrogate pair", "\"\\ud800\\ud800\""), ("isolated low surrogate", "\"\\udfff\""),
      ("raw control", "{\"s\":\"\n\"}"), ("invalid escape", "\"\\x41\""),
      ("short Unicode escape", "\"\\u123\""), ("missing comma", "[1 2]"),
      ("trailing object comma", "{\"a\":1,}"), ("trailing array comma", "[1,]"),
      ("leading zero", "01"), ("negative leading zero", "-01"), ("leading plus", "+1"),
      ("incomplete fraction", "1."), ("incomplete exponent", "1e+"), ("leading decimal", ".1"),
      ("trailing content", "{}{}"), ("comment", "/*no*/{}"), ("empty", "")
    ]
    for (name, text): (String, String) in invalidJSON {
      let raw: Data = Data(text.utf8)
      try checks.parser(name, raw, valid: false)
      try checks.reject(name, raw)
    }
    for raw: Data in [Data([0xff]), Data([0xc0, 0xaf]), Data([0xed, 0xa0, 0x80]), Data([0xef, 0xbb, 0xbf, 123, 125]), Data([0xff, 0xfe, 123, 0, 125, 0])] {
      try checks.parser("UTF8 or BOM", raw, valid: false)
      try checks.reject("UTF8 or BOM", raw)
    }
    try checks.reject("non-object import", Data("[]".utf8))
    try checks.reject("null import", Data("null".utf8))
    let oversized: Data = Data(repeating: 32, count: 256 * 1024 + 1)
    try checks.parser("oversize import", oversized, valid: false)
    try checks.reject("oversize import", oversized)
    let exact: Data = pluginData + Data(repeating: 32, count: 256 * 1024 - pluginData.count)
    _ = try checks.accept("exact 256 KiB import", exact)
    for depth: Int in [64, 65, 10_000] {
      try checks.parser("depth \(depth)", Data((String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)).utf8), valid: depth == 64)
    }
    try checks.parser("node bomb", Data(("[" + Array(repeating: "0", count: 65_536).joined(separator: ",") + "]").utf8), valid: false)
    try checks.parser("valid escapes", Data("{\"x\":\"\\ud83d\\udc1f\\n\\t\\/\\\\\\\"\",\"y\":-1.25e+2}".utf8), valid: true)
    var schemaParser: RouterPackJSONParser = try RouterPackJSONParser(data: schemaData, label: "schema")
    let schemaRoot: RouterPackJSON = try schemaParser.parse()
    try checks.cover(checks.baseline, schema: schemaRoot, path: [])
    let schemaCases: [(String, String, String, Bool)] = [
      ("numeric const equivalence", "1.0", #"{"const":1}"#, true),
      ("bool not numeric const", "true", #"{"const":1}"#, false),
      ("precise decimal const", "1.000000000000000000001", #"{"const":1}"#, false),
      ("precise decimal integer", "1.000000000000000000001", #"{"type":"integer"}"#, false),
      ("numeric exponent integer", "1e2", #"{"type":"integer","maximum":100}"#, true),
      ("precise maximum", "1.000000000000000000001", #"{"maximum":1}"#, false),
      ("precise minimum", "0.999999999999999999999", #"{"minimum":1}"#, false),
      ("negative numeric bounds", "-2", #"{"minimum":-3,"maximum":-1}"#, true),
      ("negative maximum", "-0.5", #"{"maximum":-1}"#, false),
      ("equivalent numeric unique", "[1,1.0]", #"{"uniqueItems":true}"#, false),
      ("object property order unique", #"[{"a":1,"b":2},{"b":2,"a":1}]"#, #"{"uniqueItems":true}"#, false),
      ("scalar distinct unique", #"["é","e\u0301"]"#, #"{"uniqueItems":true}"#, true),
      ("escaped equivalent unique", #"["a","\u0061"]"#, #"{"uniqueItems":true}"#, false),
      ("grapheme is two scalars", #""e\u0301""#, #"{"maxLength":1}"#, false),
      ("astral is one scalar", #""🐟""#, #"{"maxLength":1}"#, true),
      ("oneOf exclusivity", "1", #"{"oneOf":[{"type":"integer"},{"type":"number"}]}"#, false),
      ("local ref items", #"["ok"]"#, ##"{"$defs":{"a":{"const":"ok"}},"items":{"$ref":"#/$defs/a"}}"##, true),
      ("local ref invalid item", #"["bad"]"#, ##"{"$defs":{"a":{"const":"ok"}},"items":{"$ref":"#/$defs/a"}}"##, false),
      ("escaped ref path", "1", ##"{"$defs":{"a/b~c":{"const":1}},"$ref":"#/$defs/a~1b~0c"}"##, true),
      ("ref array pointer", "1", ##"{"allOf":[{"const":1}],"$ref":"#/allOf/0"}"##, true),
      ("remote ref", "1", #"{"$ref":"https://example.com/schema.json"}"#, false),
      ("unresolved ref", "1", ##"{"$ref":"#/$defs/missing"}"##, false),
      ("cyclic ref", "1", ##"{"$ref":"#"}"##, false),
      ("invalid pointer escape", "1", ##"{"$ref":"#/a~2b"}"##, false),
      ("unknown keyword", "1", #"{"unknown":true}"#, false),
      ("invalid regex", #""x""#, #"{"pattern":"["}"#, false),
      ("invalid schema bound", "1", #"{"minLength":true}"#, false),
      ("invalid enum", "1", #"{"enum":[1,1.0]}"#, false),
      ("false schema", "null", "false", false),
      ("pattern properties all apply", #"{"ab":1}"#, #"{"patternProperties":{"a":{"minimum":1},"b":{"maximum":0}},"additionalProperties":false}"#, false),
      ("prefix plus items", #"["ok",2]"#, #"{"prefixItems":[{"const":"ok"}],"items":{"type":"integer"}}"#, true),
      ("prefix forbidden rest", #"["ok",2]"#, #"{"prefixItems":[{"const":"ok"}],"items":false}"#, false),
      ("anyOf", "2", #"{"anyOf":[{"const":1},{"const":2}]}"#, true),
      ("allOf", "2", #"{"allOf":[{"minimum":1},{"maximum":1}]}"#, false),
      ("not", "1", #"{"not":{"const":1}}"#, false)
    ]
    for (name, value, rules, valid): (String, String, String, Bool) in schemaCases { try checks.schema(name, value: value, rules: rules, valid: valid) }
    let workBomb: String = "[" + Array(repeating: "0", count: 40_000).joined(separator: ",") + "]"
    try checks.schema("schema work budget", value: workBomb, rules: #"{"items":{"allOf":[true,true,true]}}"#, valid: false)
    try checks.schema("anyOf cannot swallow work budget", value: workBomb, rules: #"{"anyOf":[true,{"items":{"allOf":[true,true,true]}}]}"#, valid: false)
    try checks.schema("not cannot swallow work budget", value: workBomb, rules: #"{"not":{"items":{"allOf":[true,true,true]}}}"#, valid: false)
    let schemaJSON: JSONValue = schemaRoot.jsonValue()
    let unsupportedSchema: JSONValue = try RouterPackImportChecks.replacing(schemaJSON, ["executable"][...], .bool(true))
    try checks.reject("importer rejects unsupported schema keyword", pluginData, schema: RouterPackImportChecks.encode(unsupportedSchema))
    try checks.reject("schema BOM", pluginData, schema: Data([0xef, 0xbb, 0xbf]) + schemaData)
    try checks.reject("schema oversize", pluginData, schema: oversized)
    try checks.reject("schema invalid UTF8", pluginData, schema: Data([0xff]))
    try checks.reject("schema missing identity", pluginData, schema: Data("{}".utf8))
    _ = try checks.accept("failure leaves reusable valid input", pluginData)
    print("RouterPackImportHarness OK: \(checks.passed) checks; supplied plugin accepted; provided verifier negatives and schema traversal covered; Foundation-only offline Swift execution")
  }
}
