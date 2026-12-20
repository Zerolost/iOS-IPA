import Foundation

struct RouterPackDocument: Sendable, Hashable, Codable {
  let root: [String: JSONValue]

  var id: String { if case .string(let value) = root["id"] { return value }; return "" }
  var version: String { if case .string(let value) = root["version"] { return value }; return "" }
  var enabled: Bool { if case .bool(let value) = root["enabled"] { return value }; return false }
  var requiredCapabilities: [String] {
    guard case .array(let values) = root["requires"] else { return [] }
    return values.compactMap { (value: JSONValue) -> String? in if case .string(let text) = value { return text }; return nil }
  }
}

enum RouterPackImporter {
  static let capabilities: Set<String> = [
    "sources.website_cards.v1", "sources.telegram_channels.v1",
    "delivery.durable_outbox.v1", "timing.cn_workday_quiet.v1"
  ]

  static func parse(_ data: Data, schemaData: Data) throws -> RouterPackDocument {
    var parser: RouterPackJSONParser = try RouterPackJSONParser(data: data, label: "RouterPack")
    let value: RouterPackJSON = try parser.parse()
    let root: [String: RouterPackJSON] = try object(value, "$")
    var schemaParser: RouterPackJSONParser = try RouterPackJSONParser(data: schemaData, label: "RouterPack schema")
    let schemaValue: RouterPackJSON = try schemaParser.parse()
    let schemaRoot: [String: RouterPackJSON] = try object(schemaValue, "$schema")
    guard schemaRoot["$id"]?.string == "urn:telegram-router:routerpack:schema:1",
      schemaRoot["$schema"]?.string == "https://json-schema.org/draft/2020-12/schema",
      schemaRoot["type"]?.string == "object", schemaRoot["additionalProperties"]?.bool == false else {
      throw failure("$schema", "expected the bundled strict RouterPack v1 schema")
    }
    var schema: RouterPackSchema = try RouterPackSchema(schemaValue)
    try schema.validate(value)
    try semantics(root)
    let converted: [String: JSONValue] = root.mapValues { (item: RouterPackJSON) in item.jsonValue() }
    return RouterPackDocument(root: converted)
  }

  private static func failure(_ path: String, _ reason: String) -> RouterPackImportError {
    RouterPackImportError(location: path, reason: reason)
  }

  private static func object(_ value: RouterPackJSON?, _ path: String) throws -> [String: RouterPackJSON] {
    guard let result: [String: RouterPackJSON] = value?.object else { throw failure(path, "expected object") }
    return result
  }

  private static func array(_ value: RouterPackJSON?, _ path: String) throws -> [RouterPackJSON] {
    guard let result: [RouterPackJSON] = value?.array else { throw failure(path, "expected array") }
    return result
  }

  private static func string(_ value: RouterPackJSON?, _ path: String) throws -> String {
    guard let result: String = value?.string else { throw failure(path, "expected string") }
    return result
  }

  private static func boolean(_ value: RouterPackJSON?, _ path: String) throws -> Bool {
    guard let result: Bool = value?.bool else { throw failure(path, "expected boolean") }
    return result
  }

  private static func integer(_ value: RouterPackJSON?, _ path: String) throws -> Int {
    guard let result: Int64 = value?.number?.int64, let converted: Int = Int(exactly: result) else { throw failure(path, "expected bounded integer") }
    return converted
  }

  private static func identifier(_ text: String) -> Bool {
    let bytes: [UInt8] = Array(text.utf8)
    guard (1...64).contains(bytes.count), let first: UInt8 = bytes.first, (97...122).contains(first) else { return false }
    return bytes.allSatisfy { (byte: UInt8) in (97...122).contains(byte) || (48...57).contains(byte) || [45, 95].contains(byte) }
  }

  private static func semantics(_ root: [String: RouterPackJSON]) throws {
    guard root["format"]?.string == "routerpack", try integer(root["schema_version"], "$/schema_version") == 1 else { throw failure("$", "unsupported RouterPack format or schema major") }
    let id: String = try string(root["id"], "$/id")
    guard identifier(id) else { throw failure("$/id", "must be a canonical ASCII identifier") }
    let version: String = try string(root["version"], "$/version")
    let components: [Substring] = version.split(separator: ".", omittingEmptySubsequences: false)
    guard components.count == 3, components.allSatisfy({ (component: Substring) in !component.isEmpty && component.utf8.allSatisfy { (byte: UInt8) in (48...57).contains(byte) } }) else { throw failure("$/version", "expected three ASCII numeric components") }
    _ = try boolean(root["enabled"], "$/enabled")
    let requires: [String] = try array(root["requires"], "$/requires").map { (item: RouterPackJSON) in try string(item, "$/requires") }
    guard Set(requires).isSubset(of: capabilities) else { throw failure("$/requires", "unsupported capability") }
    let bindings: [String: RouterPackJSON] = try object(root["bindings"], "$/bindings")
    var kinds: [String: String] = [:]
    var required: Set<String> = []
    for name: String in bindings.keys.sorted() {
      guard identifier(name) else { throw failure("$/bindings", "invalid binding name") }
      let binding: [String: RouterPackJSON] = try object(bindings[name], "$/bindings/" + name)
      let kind: String = try string(binding["kind"], "$/bindings/" + name + "/kind")
      guard ["telegram_bot", "telegram_chat", "telegram_channel_set"].contains(kind) else { throw failure("$/bindings/" + name, "unsupported binding kind") }
      kinds[name] = kind
      if try boolean(binding["required"], "$/bindings/" + name + "/required") { required.insert(name) }
    }
    let routing: [String: RouterPackJSON] = try object(root["routing"], "$/routing")
    let bot: String = try string(routing["bot_binding"], "$/routing/bot_binding")
    guard kinds[bot] == "telegram_bot", required.contains(bot) else { throw failure("$/routing/bot_binding", "must reference a required telegram_bot binding") }
    let targets: [String] = try array(routing["target_bindings"], "$/routing/target_bindings").map { (item: RouterPackJSON) in try string(item, "$/routing/target_bindings") }
    guard !targets.isEmpty else { throw failure("$/routing/target_bindings", "at least one target is required") }
    for target: String in targets {
      guard kinds[target] == "telegram_chat" || kinds[target] == "telegram_channel_set" else { throw failure("$/routing/target_bindings", "target must reference a chat or channel set binding") }
    }
    let sources: [RouterPackJSON] = try array(root["sources"], "$/sources")
    let hasWebsite: Bool = sources.contains { (item: RouterPackJSON) in item.object?["kind"]?.string == "website_cards" }
    var ids: Set<String> = []
    var needed: Set<String> = ["delivery.durable_outbox.v1", "timing.cn_workday_quiet.v1"]
    for (offset, item): (Int, RouterPackJSON) in sources.enumerated() {
      let path: String = "$/sources/\(offset)"
      let source: [String: RouterPackJSON] = try object(item, path)
      let sourceID: String = try string(source["id"], path + "/id")
      guard identifier(sourceID), ids.insert(sourceID).inserted else { throw failure(path + "/id", "invalid or duplicate source identifier") }
      let kind: String = try string(source["kind"], path + "/kind")
      needed.insert("sources." + kind + ".v1")
      switch kind {
      case "telegram_channels":
        let binding: String = try string(source["binding"], path + "/binding")
        guard kinds[binding] == "telegram_channel_set", required.contains(binding) else { throw failure(path + "/binding", "must reference a required channel set") }
        if hasWebsite && !targets.contains(binding) { throw failure(path + "/binding", "website publishing must include this channel set as a target") }
      case "website_cards":
        try RouterPackImportURL.validate(try string(source["url"], path + "/url"), path: path + "/url")
      default: throw failure(path + "/kind", "unsupported source kind")
      }
    }
    guard needed.isSubset(of: Set(requires)) else { throw failure("$/requires", "missing capability required by sources, timing or durable delivery") }
    let timing: [String: RouterPackJSON] = try object(root["timing"], "$/timing")
    let quietFrom: Int = try minute(string(timing["quiet_from"], "$/timing/quiet_from"))
    let quietTo: Int = try minute(string(timing["quiet_to"], "$/timing/quiet_to"))
    let flushAt: Int = try minute(string(timing["flush_at"], "$/timing/flush_at"))
    guard quietFrom < quietTo, quietTo <= flushAt else { throw failure("$/timing", "requires quiet_from < quiet_to <= flush_at within one day") }
    let delivery: [String: RouterPackJSON] = try object(root["delivery"], "$/delivery")
    guard delivery["namespace"]?.string == "routerpack." + id + ".v1" else { throw failure("$/delivery/namespace", "must remain routerpack.<plugin id>.v1 across version changes") }
    try messageBudget(object(root["message"], "$/message"))
  }

  private static func minute(_ text: String) throws -> Int {
    let bytes: [UInt8] = Array(text.utf8)
    guard bytes.count == 5, bytes[2] == 58, [0, 1, 3, 4].allSatisfy({ (index: Int) in (48...57).contains(bytes[index]) }) else { throw failure("$/timing", "time must be ASCII HH:mm") }
    let hour: Int = Int(bytes[0] - 48) * 10 + Int(bytes[1] - 48)
    let minute: Int = Int(bytes[3] - 48) * 10 + Int(bytes[4] - 48)
    guard hour < 24, minute < 60 else { throw failure("$/timing", "time is outside 00:00...23:59") }
    return hour * 60 + minute
  }

  private static func placeholders(_ text: String, allowed: Set<String>, path: String) throws -> Set<String> {
    let scalars: [UnicodeScalar] = Array(text.unicodeScalars)
    var result: Set<String> = []
    var index: Int = 0
    while index < scalars.count {
      if scalars[index].value == 123 {
        index += 1
        var token: String = ""
        while index < scalars.count && scalars[index].value != 125 {
          guard scalars[index].value != 123 else { throw failure(path, "nested template braces are forbidden") }
          token.unicodeScalars.append(scalars[index])
          index += 1
        }
        guard index < scalars.count, allowed.contains(token) else { throw failure(path, "unsupported or unfinished template placeholder") }
        result.insert(token)
      } else if scalars[index].value == 125 { throw failure(path, "unmatched template closing brace") }
      index += 1
    }
    return result
  }

  private static func expand(_ text: String, context: [String: String]) -> String {
    var result: String = text
    for key: String in context.keys.sorted() { result = result.replacingOccurrences(of: "{" + key + "}", with: context[key] ?? "") }
    return result
  }

  private static func messageBudget(_ message: [String: RouterPackJSON]) throws {
    let card: String = try string(message["card_template"], "$/message/card_template")
    let fields: Set<String> = ["source", "title", "url"]
    guard try fields.isSubset(of: placeholders(card, allowed: fields, path: "$/message/card_template")) else { throw failure("$/message/card_template", "must preserve source, title and URL") }
    let maximum: Int = try integer(message["max_utf16"], "$/message/max_utf16")
    let titleMaximum: Int = try integer(message["title_max_utf16"], "$/message/title_max_utf16")
    guard titleMaximum < maximum else { throw failure("$/message/title_max_utf16", "title limit must be below message limit") }
    let continuation: String = try string(message["continuation"], "$/message/continuation")
    let footer: String = try string(message["archive_footer"], "$/message/archive_footer")
    let overhead: Int = continuation.utf16.count + footer.utf16.count + 1
    let minimumCard: String = expand(card, context: ["source": "?", "title": "X", "url": "https://example.com/"])
    guard minimumCard.utf16.count + overhead + 64 <= maximum else { throw failure("$/message/card_template", "card template leaves insufficient UTF-16 budget") }
    let headers: [String: RouterPackJSON] = try object(message["headers"], "$/message/headers")
    for name: String in headers.keys.sorted() {
      let path: String = "$/message/headers/" + name
      let header: String = try string(headers[name], path)
      _ = try placeholders(header, allowed: ["count", "date", "weekday"], path: path)
      let expanded: String = expand(header, context: ["count": String(repeating: "9", count: 20), "date": "9999-12-31", "weekday": "周三"])
      guard expanded.utf16.count + overhead + max(64, minimumCard.utf16.count) <= maximum else { throw failure(path, "expanded header, continuation and footer leave insufficient UTF-16 card budget") }
    }
  }
}

private enum RouterPackImportURL {
  static func validate(_ text: String, path: String) throws {
    func fail(_ reason: String) -> RouterPackImportError { RouterPackImportError(location: path, reason: reason) }
    guard text.hasPrefix("https://"), RouterPackSchema.isURI(text), !text.contains("#"), !text.contains("\\") else { throw fail("source must be a canonical HTTPS URI without fragments or backslashes") }
    let authority: String = String(text.dropFirst(8).prefix { (character: Character) in character != "/" && character != "?" && character != "#" })
    guard !authority.isEmpty, !authority.contains("@"), !authority.contains("%") else { throw fail("source credentials, encoded hosts and empty hosts are forbidden") }
    let host: String
    let port: String?
    if authority.hasPrefix("[") {
      guard let end: String.Index = authority.firstIndex(of: "]") else { throw fail("invalid IPv6 source authority") }
      host = String(authority[authority.index(after: authority.startIndex)..<end]).lowercased()
      let suffix: Substring = authority[authority.index(after: end)...]
      guard suffix.isEmpty || suffix.hasPrefix(":") else { throw fail("invalid IPv6 source port") }
      port = suffix.isEmpty ? nil : String(suffix.dropFirst())
      guard let groups: [UInt16] = ipv6(host), publicIPv6(groups) else { throw fail("non-public or invalid IPv6 source is forbidden") }
    } else {
      let parts: [Substring] = authority.split(separator: ":", omittingEmptySubsequences: false)
      guard (1...2).contains(parts.count) else { throw fail("IPv6 source hosts must be bracketed") }
      host = String(parts[0]).lowercased()
      port = parts.count == 2 ? String(parts[1]) : nil
      let normalized: String = host.hasSuffix(".") ? String(host.dropLast()) : host
      if let address: [UInt8] = ipv4(normalized) {
        guard publicIPv4(address) else { throw fail("non-public IPv4 source is forbidden") }
      } else {
        guard domain(normalized) else { throw fail("local, numeric, non-canonical or invalid source host is forbidden") }
      }
    }
    if let port: String = port {
      guard !port.isEmpty, port.utf8.allSatisfy({ (byte: UInt8) in (48...57).contains(byte) }), let value: Int = Int(port), (1...65_535).contains(value) else { throw fail("source port must be in 1...65535") }
    }
    guard let components: URLComponents = URLComponents(string: text), components.scheme == "https", components.user == nil, components.password == nil, components.host != nil, components.url != nil else { throw fail("invalid HTTPS source authority") }
  }

  private static func ipv4(_ text: String) -> [UInt8]? {
    let parts: [Substring] = text.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    var result: [UInt8] = []
    for part: Substring in parts {
      guard !part.isEmpty, part.utf8.allSatisfy({ (byte: UInt8) in (48...57).contains(byte) }), part.count == 1 || part.first != "0", let byte: UInt8 = UInt8(part) else { return nil }
      result.append(byte)
    }
    return result
  }

  private static func publicIPv4(_ bytes: [UInt8]) -> Bool {
    let first: UInt8 = bytes[0]
    let second: UInt8 = bytes[1]
    let third: UInt8 = bytes[2]
    if [0, 10, 127].contains(first) || first >= 224 { return false }
    if first == 100 && (64...127).contains(second) { return false }
    if first == 169 && second == 254 { return false }
    if first == 172 && (16...31).contains(second) { return false }
    if first == 192 && (second == 168 || (second == 0 && [0, 2].contains(third)) || (second == 88 && third == 99)) { return false }
    if first == 198 && ([18, 19].contains(second) || (second == 51 && third == 100)) { return false }
    if first == 203 && second == 0 && third == 113 { return false }
    return true
  }

  private static func domain(_ text: String) -> Bool {
    let labels: [Substring] = text.split(separator: ".", omittingEmptySubsequences: false)
    guard text.utf8.count <= 253, labels.count >= 2, let last: Substring = labels.last,
      !last.utf8.allSatisfy({ (byte: UInt8) in (48...57).contains(byte) }),
      !["localhost", "local", "internal", "lan", "home", "invalid", "test", "onion"].contains(String(last)) else { return false }
    if labels.count <= 4 && labels.allSatisfy({ (label: Substring) in
      if label.hasPrefix("0x") {
        return label.count > 2 && label.dropFirst(2).utf8.allSatisfy { (byte: UInt8) in (48...57).contains(byte) || (97...102).contains(byte) }
      }
      return !label.isEmpty && label.utf8.allSatisfy { (byte: UInt8) in (48...57).contains(byte) }
    }) { return false }
    return labels.allSatisfy { (label: Substring) in
      !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" && label.utf8.allSatisfy { (byte: UInt8) in (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 }
    }
  }

  private static func ipv6(_ text: String) -> [UInt16]? {
    let halves: [String] = text.components(separatedBy: "::")
    guard halves.count <= 2 else { return nil }
    var result: [[UInt16]] = []
    for (offset, half): (Int, String) in halves.enumerated() {
      var groups: [UInt16] = []
      if !half.isEmpty {
        let parts: [Substring] = half.split(separator: ":", omittingEmptySubsequences: false)
        for (index, part): (Int, Substring) in parts.enumerated() {
          if part.contains(".") {
            guard offset == halves.count - 1, index == parts.count - 1, let bytes: [UInt8] = ipv4(String(part)) else { return nil }
            groups.append(UInt16(bytes[0]) << 8 | UInt16(bytes[1]))
            groups.append(UInt16(bytes[2]) << 8 | UInt16(bytes[3]))
          } else {
            guard (1...4).contains(part.count), part.utf8.allSatisfy({ (byte: UInt8) in (48...57).contains(byte) || (97...102).contains(byte) }), let value: UInt16 = UInt16(part, radix: 16) else { return nil }
            groups.append(value)
          }
        }
      }
      result.append(groups)
    }
    let count: Int = result.reduce(0) { (total: Int, groups: [UInt16]) in total + groups.count }
    if halves.count == 1 { return count == 8 ? result[0] : nil }
    guard count < 8 else { return nil }
    return result[0] + Array(repeating: 0, count: 8 - count) + result[1]
  }

  private static func publicIPv6(_ groups: [UInt16]) -> Bool {
    guard groups.count == 8, groups[0] & 0xe000 == 0x2000 else { return false }
    if groups[0] == 0x2001 && (groups[1] < 0x0200 || groups[1] == 0x0db8) { return false }
    if groups[0] == 0x2002 { return false }
    if groups[0] == 0x3fff && groups[1] & 0xf000 == 0 { return false }
    return true
  }
}
