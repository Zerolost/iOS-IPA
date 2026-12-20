import Foundation

struct RouterPackImportError: LocalizedError {
  let location: String
  let reason: String

  var errorDescription: String? { "\(location): \(reason)" }
}

struct RouterPackJSONNumber: Hashable, Comparable {
  let negative: Bool
  let digits: [UInt8]
  let exponent: Int
  let approximation: Double

  init(_ text: String) throws {
    let bytes: [UInt8] = Array(text.utf8)
    let isNegative: Bool = bytes.first == 45
    let start: Int = isNegative ? 1 : 0
    let end: Int = bytes.firstIndex(where: { (byte: UInt8) in byte == 101 || byte == 69 }) ?? bytes.count
    let mantissa: [UInt8] = Array(bytes[start..<end])
    let fraction: Int = mantissa.firstIndex(of: 46).map { (index: Int) in mantissa.count - index - 1 } ?? 0
    let coefficient: [UInt8] = mantissa.filter { (byte: UInt8) in byte != 46 }
    let first: Int = coefficient.firstIndex(where: { (byte: UInt8) in byte != 48 }) ?? coefficient.count
    if first == coefficient.count {
      negative = false
      digits = [48]
      exponent = 0
      approximation = 0
      return
    }
    guard let value: Double = Double(text), value.isFinite, value != 0 else {
      throw RouterPackImportError(location: "JSON", reason: "number is non-finite or outside supported finite precision range")
    }
    let power: Int
    if end < bytes.count {
      guard let parsed: Int = Int(String(decoding: bytes[(end + 1)...], as: UTF8.self)), (-1_000_000...1_000_000).contains(parsed) else {
        throw RouterPackImportError(location: "JSON", reason: "number exponent exceeds safety limit")
      }
      power = parsed
    } else {
      power = 0
    }
    var last: Int = coefficient.count
    while last > first + 1 && coefficient[last - 1] == 48 { last -= 1 }
    negative = isNegative
    digits = Array(coefficient[first..<last])
    exponent = power - fraction + coefficient.count - last
    approximation = value
  }

  var isInteger: Bool { exponent >= 0 }

  var int64: Int64? {
    guard isInteger, digits.count + exponent <= 19 else { return nil }
    let text: String = (negative ? "-" : "") + String(decoding: digits, as: UTF8.self) + String(repeating: "0", count: exponent)
    return Int64(text)
  }

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.negative == rhs.negative && lhs.digits == rhs.digits && lhs.exponent == rhs.exponent
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(negative)
    hasher.combine(digits)
    hasher.combine(exponent)
  }

  static func < (lhs: Self, rhs: Self) -> Bool {
    if lhs == rhs { return false }
    if lhs.negative != rhs.negative { return lhs.negative }
    if lhs.digits == [48] { return !rhs.negative }
    if rhs.digits == [48] { return lhs.negative }
    let leftOrder: Int = lhs.digits.count + lhs.exponent
    let rightOrder: Int = rhs.digits.count + rhs.exponent
    if leftOrder != rightOrder { return lhs.negative ? leftOrder > rightOrder : leftOrder < rightOrder }
    for index: Int in 0..<max(lhs.digits.count, rhs.digits.count) {
      let left: UInt8 = index < lhs.digits.count ? lhs.digits[index] : 48
      let right: UInt8 = index < rhs.digits.count ? rhs.digits[index] : 48
      if left != right { return lhs.negative ? left > right : left < right }
    }
    return false
  }
}

indirect enum RouterPackJSON: Hashable {
  case object([String: RouterPackJSON])
  case array([RouterPackJSON])
  case string(String)
  case number(RouterPackJSONNumber)
  case bool(Bool)
  case null

  var object: [String: RouterPackJSON]? { if case .object(let value) = self { return value }; return nil }
  var array: [RouterPackJSON]? { if case .array(let value) = self { return value }; return nil }
  var string: String? { if case .string(let value) = self { return value }; return nil }
  var number: RouterPackJSONNumber? { if case .number(let value) = self { return value }; return nil }
  var bool: Bool? { if case .bool(let value) = self { return value }; return nil }

  static func == (lhs: Self, rhs: Self) -> Bool {
    switch (lhs, rhs) {
    case (.null, .null): return true
    case (.bool(let left), .bool(let right)): return left == right
    case (.number(let left), .number(let right)): return left == right
    case (.string(let left), .string(let right)): return left.utf8.elementsEqual(right.utf8)
    case (.array(let left), .array(let right)): return left == right
    case (.object(let left), .object(let right)):
      guard left.count == right.count else { return false }
      let leftKeys: [String] = left.keys.sorted { (a: String, b: String) in a.utf8.lexicographicallyPrecedes(b.utf8) }
      let rightKeys: [String] = right.keys.sorted { (a: String, b: String) in a.utf8.lexicographicallyPrecedes(b.utf8) }
      return zip(leftKeys, rightKeys).allSatisfy { (pair: (String, String)) in
        pair.0.utf8.elementsEqual(pair.1.utf8) && left[pair.0] == right[pair.1]
      }
    default: return false
    }
  }

  func hash(into hasher: inout Hasher) {
    switch self {
    case .null: hasher.combine(0)
    case .bool(let value): hasher.combine(1); hasher.combine(value)
    case .number(let value): hasher.combine(2); hasher.combine(value)
    case .string(let value): hasher.combine(3); hasher.combine(Array(value.utf8))
    case .array(let value): hasher.combine(4); hasher.combine(value)
    case .object(let value):
      hasher.combine(5)
      for key: String in value.keys.sorted(by: { (a: String, b: String) in a.utf8.lexicographicallyPrecedes(b.utf8) }) {
        hasher.combine(Array(key.utf8)); hasher.combine(value[key])
      }
    }
  }

  func jsonValue() -> JSONValue {
    switch self {
    case .null: return .null
    case .bool(let value): return .bool(value)
    case .string(let value): return .string(value)
    case .number(let value): return value.int64.map { (integer: Int64) in .int(integer) } ?? .double(value.approximation)
    case .array(let value): return .array(value.map { (item: Self) in item.jsonValue() })
    case .object(let value): return .object(value.mapValues { (item: Self) in item.jsonValue() })
    }
  }
}

struct RouterPackJSONParser {
  static let maximumBytes: Int = 256 * 1024
  static let maximumDepth: Int = 64
  private let bytes: [UInt8]
  private let label: String
  private var index: Int = 0
  private var nodes: Int = 0

  init(data: Data, label: String) throws {
    guard data.count <= Self.maximumBytes else { throw RouterPackImportError(location: label, reason: "exceeds 256 KiB") }
    guard !data.starts(with: [0xef, 0xbb, 0xbf]) else { throw RouterPackImportError(location: label, reason: "UTF-8 BOM is forbidden") }
    guard String(data: data, encoding: .utf8) != nil else { throw RouterPackImportError(location: label, reason: "must be valid UTF-8") }
    bytes = Array(data)
    self.label = label
  }

  mutating func parse() throws -> RouterPackJSON {
    let value: RouterPackJSON = try readValue(depth: 0)
    whitespace()
    guard index == bytes.count else { throw failure("trailing data after JSON value") }
    return value
  }

  private func failure(_ reason: String) -> RouterPackImportError {
    RouterPackImportError(location: "\(label) byte \(index)", reason: reason)
  }

  private mutating func whitespace() {
    while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
  }

  private mutating func consume(_ byte: UInt8) -> Bool {
    if index < bytes.count && bytes[index] == byte { index += 1; return true }
    return false
  }

  private mutating func readValue(depth: Int) throws -> RouterPackJSON {
    guard depth <= Self.maximumDepth else { throw failure("JSON nesting exceeds 64 levels") }
    nodes += 1
    guard nodes <= 65_536 else { throw failure("JSON value count exceeds safety limit") }
    whitespace()
    guard index < bytes.count else { throw failure("unexpected end of JSON") }
    switch bytes[index] {
    case 123:
      index += 1
      whitespace()
      var result: [String: RouterPackJSON] = [:]
      if consume(125) { return .object(result) }
      while true {
        guard index < bytes.count && bytes[index] == 34 else { throw failure("object key must be a string") }
        let key: String = try readString()
        guard result[key] == nil else { throw failure("duplicate or Unicode-normalization-colliding object key") }
        whitespace()
        guard consume(58) else { throw failure("expected colon after object key") }
        result[key] = try readValue(depth: depth + 1)
        whitespace()
        if consume(125) { return .object(result) }
        guard consume(44) else { throw failure("expected comma or object end") }
        whitespace()
      }
    case 91:
      index += 1
      whitespace()
      var result: [RouterPackJSON] = []
      if consume(93) { return .array(result) }
      while true {
        result.append(try readValue(depth: depth + 1))
        whitespace()
        if consume(93) { return .array(result) }
        guard consume(44) else { throw failure("expected comma or array end") }
      }
    case 34: return .string(try readString())
    case 116: try literal("true"); return .bool(true)
    case 102: try literal("false"); return .bool(false)
    case 110: try literal("null"); return .null
    case 45, 48...57: return .number(try readNumber())
    default: throw failure("invalid JSON token; non-finite numbers are forbidden")
    }
  }

  private mutating func literal(_ text: String) throws {
    for byte: UInt8 in text.utf8 {
      guard consume(byte) else { throw failure("invalid JSON literal") }
    }
  }

  private mutating func readString() throws -> String {
    index += 1
    var result: [UInt8] = []
    while index < bytes.count {
      let byte: UInt8 = bytes[index]
      index += 1
      if byte == 34 { return String(decoding: result, as: UTF8.self) }
      guard byte >= 32 else { throw failure("unescaped control character in string") }
      if byte != 92 { result.append(byte); continue }
      guard index < bytes.count else { throw failure("unfinished JSON escape") }
      let escape: UInt8 = bytes[index]
      index += 1
      switch escape {
      case 34, 47, 92: result.append(escape)
      case 98: result.append(8)
      case 102: result.append(12)
      case 110: result.append(10)
      case 114: result.append(13)
      case 116: result.append(9)
      case 117:
        let high: UInt32 = try hexQuad()
        let scalar: UInt32
        if (0xd800...0xdbff).contains(high) {
          guard consume(92), consume(117) else { throw failure("unpaired high surrogate") }
          let low: UInt32 = try hexQuad()
          guard (0xdc00...0xdfff).contains(low) else { throw failure("invalid surrogate pair") }
          scalar = 0x10000 + ((high - 0xd800) << 10) + low - 0xdc00
        } else {
          guard !(0xdc00...0xdfff).contains(high) else { throw failure("unpaired low surrogate") }
          scalar = high
        }
        guard let unicode: UnicodeScalar = UnicodeScalar(scalar) else { throw failure("invalid Unicode scalar") }
        result.append(contentsOf: String(unicode).utf8)
      default: throw failure("invalid JSON string escape")
      }
    }
    throw failure("unterminated JSON string")
  }

  private mutating func hexQuad() throws -> UInt32 {
    var value: UInt32 = 0
    for _: Int in 0..<4 {
      guard index < bytes.count else { throw failure("unfinished Unicode escape") }
      let byte: UInt8 = bytes[index]
      index += 1
      let digit: UInt32
      switch byte {
      case 48...57: digit = UInt32(byte - 48)
      case 65...70: digit = UInt32(byte - 55)
      case 97...102: digit = UInt32(byte - 87)
      default: throw failure("invalid Unicode escape")
      }
      value = value * 16 + digit
    }
    return value
  }

  private mutating func readNumber() throws -> RouterPackJSONNumber {
    let start: Int = index
    _ = consume(45)
    if !consume(48) {
      guard index < bytes.count && (49...57).contains(bytes[index]) else { throw failure("invalid JSON number") }
      while index < bytes.count && (48...57).contains(bytes[index]) { index += 1 }
    }
    if consume(46) {
      let fractionStart: Int = index
      while index < bytes.count && (48...57).contains(bytes[index]) { index += 1 }
      guard index > fractionStart else { throw failure("fraction requires digits") }
    }
    if consume(101) || consume(69) {
      if !consume(43) { _ = consume(45) }
      let exponentStart: Int = index
      while index < bytes.count && (48...57).contains(bytes[index]) { index += 1 }
      guard index > exponentStart else { throw failure("exponent requires digits") }
    }
    do { return try RouterPackJSONNumber(String(decoding: bytes[start..<index], as: UTF8.self)) }
    catch { throw failure("number is non-finite or outside supported finite precision range") }
  }
}
