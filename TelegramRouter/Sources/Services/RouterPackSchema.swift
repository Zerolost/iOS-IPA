import Foundation

struct RouterPackSchema {
  private let root: RouterPackJSON
  private var expressions: [String: NSRegularExpression] = [:]
  private var operations: Int = 0
  private var exhausted: Bool = false
  private static let keywords: Set<String> = [
    "$schema", "$id", "$defs", "$ref", "title", "description", "type", "const", "enum",
    "properties", "patternProperties", "required", "additionalProperties", "oneOf", "anyOf", "allOf", "not",
    "minLength", "maxLength", "pattern", "format", "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum",
    "minItems", "maxItems", "uniqueItems", "items", "prefixItems", "minProperties", "maxProperties"
  ]

  init(_ root: RouterPackJSON) throws {
    self.root = root
    try check(root, path: "$schema", depth: 0, references: [])
    operations = 0
  }

  mutating func validate(_ value: RouterPackJSON) throws {
    operations = 0
    exhausted = false
    try validate(value, schema: root, path: "$", depth: 0)
    guard !exhausted else { throw error("$", "schema evaluation exceeds safety budget") }
  }

  private func error(_ path: String, _ reason: String) -> RouterPackImportError {
    RouterPackImportError(location: path, reason: reason)
  }

  private mutating func step(_ depth: Int, _ path: String) throws {
    operations += 1
    guard depth <= 64, operations <= 100_000 else {
      exhausted = true
      throw error(path, "schema evaluation exceeds safety budget")
    }
  }

  private func resolve(_ reference: String) throws -> RouterPackJSON {
    if reference == "#" { return root }
    guard reference.hasPrefix("#/"), !reference.contains("%") else { throw error("$schema", "only local JSON Pointer references are supported") }
    var value: RouterPackJSON = root
    for segment: Substring in reference.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false) {
      let bytes: [UInt8] = Array(segment.utf8)
      var index: Int = 0
      var decoded: [UInt8] = []
      while index < bytes.count {
        let byte: UInt8 = bytes[index]
        if byte == 126 {
          guard index + 1 < bytes.count, [48, 49].contains(bytes[index + 1]) else { throw error("$schema", "invalid JSON Pointer escape") }
          decoded.append(bytes[index + 1] == 48 ? 126 : 47)
          index += 2
        } else { decoded.append(byte); index += 1 }
      }
      let key: String = String(decoding: decoded, as: UTF8.self)
      if let object: [String: RouterPackJSON] = value.object, let next: RouterPackJSON = object[key] { value = next }
      else if let array: [RouterPackJSON] = value.array, let offset: Int = Int(key), offset >= 0, offset < array.count, String(offset) == key { value = array[offset] }
      else { throw error("$schema", "unresolved local reference") }
    }
    return value
  }

  private mutating func expression(_ pattern: String) throws -> NSRegularExpression {
    if let cached: NSRegularExpression = expressions[pattern] { return cached }
    do {
      let result: NSRegularExpression = try NSRegularExpression(pattern: pattern)
      expressions[pattern] = result
      return result
    } catch { throw self.error("$schema", "invalid regular expression") }
  }

  private mutating func matches(_ text: String, _ pattern: String) throws -> Bool {
    try expression(pattern).firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) != nil
  }

  private mutating func check(_ schema: RouterPackJSON, path: String, depth: Int, references: Set<String>) throws {
    try step(depth, path)
    if schema.bool != nil { return }
    guard let object: [String: RouterPackJSON] = schema.object else { throw error(path, "schema must be an object or boolean") }
    for key: String in object.keys.sorted() {
      guard Self.keywords.contains(key) else { throw error(path + "/" + key, "unsupported schema keyword") }
      guard let item: RouterPackJSON = object[key] else { continue }
      switch key {
      case "$schema":
        guard item.string == "https://json-schema.org/draft/2020-12/schema" else { throw error(path, "unsupported schema dialect") }
      case "$id", "title", "description":
        guard item.string != nil else { throw error(path + "/" + key, "must be a string") }
      case "$ref":
        guard let reference: String = item.string, !references.contains(reference) else { throw error(path, "invalid or cyclic schema reference") }
        try check(resolve(reference), path: reference, depth: depth + 1, references: references.union([reference]))
      case "type":
        guard let type: String = item.string, ["object", "array", "string", "number", "integer", "boolean", "null"].contains(type) else { throw error(path, "unsupported schema type") }
      case "properties", "patternProperties", "$defs":
        guard let map: [String: RouterPackJSON] = item.object else { throw error(path + "/" + key, "must be an object of schemas") }
        for name: String in map.keys.sorted() {
          if key == "patternProperties" { _ = try expression(name) }
          if let child: RouterPackJSON = map[name] { try check(child, path: path + "/" + key + "/" + name, depth: depth + 1, references: references) }
        }
      case "required":
        guard let names: [RouterPackJSON] = item.array, names.allSatisfy({ (name: RouterPackJSON) in name.string != nil }), Set(names).count == names.count else { throw error(path, "required must contain unique string names") }
      case "oneOf", "anyOf", "allOf", "prefixItems":
        guard let variants: [RouterPackJSON] = item.array, !variants.isEmpty else { throw error(path + "/" + key, "must be a nonempty schema array") }
        for (offset, child): (Int, RouterPackJSON) in variants.enumerated() { try check(child, path: path + "/" + key + "/\(offset)", depth: depth + 1, references: references) }
      case "additionalProperties", "items", "not":
        try check(item, path: path + "/" + key, depth: depth + 1, references: references)
      case "minLength", "maxLength", "minItems", "maxItems", "minProperties", "maxProperties":
        guard let count: Int64 = item.number?.int64, count >= 0 else { throw error(path + "/" + key, "must be a nonnegative integer") }
      case "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum":
        guard item.number != nil else { throw error(path + "/" + key, "must be a finite number") }
      case "uniqueItems":
        guard item.bool != nil else { throw error(path + "/" + key, "must be boolean") }
      case "pattern":
        guard let pattern: String = item.string else { throw error(path, "pattern must be a string") }
        _ = try expression(pattern)
      case "format":
        guard item.string == "uri" else { throw error(path, "unsupported schema string format") }
      case "enum":
        guard let values: [RouterPackJSON] = item.array, !values.isEmpty, Set(values).count == values.count else { throw error(path, "enum must contain unique values") }
      case "const": break
      default: throw error(path, "unsupported schema keyword")
      }
    }
  }

  private func acceptsType(_ value: RouterPackJSON, _ type: String) -> Bool {
    switch (type, value) {
    case ("object", .object), ("array", .array), ("string", .string), ("number", .number), ("boolean", .bool), ("null", .null): return true
    case ("integer", .number(let number)): return number.isInteger
    default: return false
    }
  }

  private mutating func validate(_ value: RouterPackJSON, schema: RouterPackJSON, path: String, depth: Int) throws {
    try step(depth, path)
    if let permitted: Bool = schema.bool {
      if !permitted { throw error(path, "value is forbidden by schema") }
      return
    }
    guard let rules: [String: RouterPackJSON] = schema.object else { throw error(path, "invalid schema") }
    if let reference: String = rules["$ref"]?.string { try validate(value, schema: resolve(reference), path: path, depth: depth + 1) }
    if let type: String = rules["type"]?.string, !acceptsType(value, type) { throw error(path, "expected " + type) }
    if let constant: RouterPackJSON = rules["const"], value != constant { throw error(path, "does not match required constant") }
    if let allowed: [RouterPackJSON] = rules["enum"]?.array, !allowed.contains(value) { throw error(path, "unsupported enum value") }
    for keyword: String in ["oneOf", "anyOf", "allOf"] {
      if let variants: [RouterPackJSON] = rules[keyword]?.array {
        var successes: Int = 0
        var firstFailure: Error?
        for variant: RouterPackJSON in variants {
          do { try validate(value, schema: variant, path: path, depth: depth + 1); successes += 1 }
          catch { if firstFailure == nil { firstFailure = error } }
        }
        if keyword == "oneOf" && successes != 1 { throw error(path, "must match exactly one supported schema variant") }
        if keyword == "anyOf" && successes == 0 { throw error(path, "must match a supported schema variant") }
        if keyword == "allOf" && successes != variants.count { throw firstFailure ?? error(path, "does not satisfy all schemas") }
      }
    }
    if let negation: RouterPackJSON = rules["not"] {
      var matched: Bool = false
      do { try validate(value, schema: negation, path: path, depth: depth + 1); matched = true } catch {}
      if matched { throw error(path, "matches a forbidden schema") }
    }
    if let number: RouterPackJSONNumber = value.number {
      if let bound: RouterPackJSONNumber = rules["minimum"]?.number, number < bound { throw error(path, "below minimum") }
      if let bound: RouterPackJSONNumber = rules["maximum"]?.number, number > bound { throw error(path, "above maximum") }
      if let bound: RouterPackJSONNumber = rules["exclusiveMinimum"]?.number, number <= bound { throw error(path, "not above exclusive minimum") }
      if let bound: RouterPackJSONNumber = rules["exclusiveMaximum"]?.number, number >= bound { throw error(path, "not below exclusive maximum") }
    }
    if let text: String = value.string {
      let length: Int64 = Int64(text.unicodeScalars.count)
      if let bound: Int64 = rules["minLength"]?.number?.int64, length < bound { throw error(path, "string is too short") }
      if let bound: Int64 = rules["maxLength"]?.number?.int64, length > bound { throw error(path, "string is too long") }
      if let pattern: String = rules["pattern"]?.string, try !matches(text, pattern) { throw error(path, "string does not match required pattern") }
      if rules["format"]?.string == "uri" && !Self.isURI(text) { throw error(path, "must be a valid absolute URI") }
    }
    if let array: [RouterPackJSON] = value.array {
      if let bound: Int64 = rules["minItems"]?.number?.int64, Int64(array.count) < bound { throw error(path, "array has too few items") }
      if let bound: Int64 = rules["maxItems"]?.number?.int64, Int64(array.count) > bound { throw error(path, "array has too many items") }
      if rules["uniqueItems"]?.bool == true && Set(array).count != array.count { throw error(path, "array items must be unique") }
      let prefix: [RouterPackJSON] = rules["prefixItems"]?.array ?? []
      for (offset, item): (Int, RouterPackJSON) in array.enumerated() {
        if offset < prefix.count { try validate(item, schema: prefix[offset], path: path + "/\(offset)", depth: depth + 1) }
        else if let itemSchema: RouterPackJSON = rules["items"] { try validate(item, schema: itemSchema, path: path + "/\(offset)", depth: depth + 1) }
      }
    }
    if let object: [String: RouterPackJSON] = value.object {
      if let bound: Int64 = rules["minProperties"]?.number?.int64, Int64(object.count) < bound { throw error(path, "object has too few properties") }
      if let bound: Int64 = rules["maxProperties"]?.number?.int64, Int64(object.count) > bound { throw error(path, "object has too many properties") }
      for required: RouterPackJSON in rules["required"]?.array ?? [] {
        if let key: String = required.string, object[key] == nil { throw error(path + "/" + key, "required field is missing") }
      }
      let properties: [String: RouterPackJSON] = rules["properties"]?.object ?? [:]
      let patterns: [String: RouterPackJSON] = rules["patternProperties"]?.object ?? [:]
      for key: String in object.keys.sorted() {
        guard let item: RouterPackJSON = object[key] else { continue }
        var covered: Bool = false
        if let child: RouterPackJSON = properties[key] { try validate(item, schema: child, path: path + "/" + key, depth: depth + 1); covered = true }
        for pattern: String in patterns.keys.sorted() {
          if try matches(key, pattern), let child: RouterPackJSON = patterns[pattern] {
            try validate(item, schema: child, path: path + "/" + key, depth: depth + 1)
            covered = true
          }
        }
        if !covered, let additional: RouterPackJSON = rules["additionalProperties"] { try validate(item, schema: additional, path: path + "/" + key, depth: depth + 1) }
      }
    }
  }

  static func isURI(_ text: String) -> Bool {
    let bytes: [UInt8] = Array(text.utf8)
    guard !bytes.isEmpty, bytes.allSatisfy({ (byte: UInt8) in (33...126).contains(byte) && ![34, 60, 62, 92, 94, 96, 123, 124, 125].contains(byte) }) else { return false }
    var index: Int = 0
    while index < bytes.count {
      if bytes[index] == 37 {
        guard index + 2 < bytes.count, isHex(bytes[index + 1]), isHex(bytes[index + 2]) else { return false }
        index += 3
      } else { index += 1 }
    }
    guard let components: URLComponents = URLComponents(string: text), let scheme: String = components.scheme, !scheme.isEmpty else { return false }
    return true
  }

  private static func isHex(_ byte: UInt8) -> Bool {
    (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
  }
}
