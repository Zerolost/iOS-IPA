import Foundation

enum JSONValue: Codable, Hashable, Sendable {
  case string(String)
  case int(Int64)
  case double(Double)
  case bool(Bool)
  case null
  case array([JSONValue])
  case object([String: JSONValue])

  init(from decoder: Decoder) throws {
    let c: SingleValueDecodingContainer = try decoder.singleValueContainer()
    if c.decodeNil() {
      self = .null
    } else if let v: Bool = try? c.decode(Bool.self) {
      self = .bool(v)
    } else if let v: Int64 = try? c.decode(Int64.self) {
      self = .int(v)
    } else if let v: Double = try? c.decode(Double.self) {
      self = .double(v)
    } else if let v: String = try? c.decode(String.self) {
      self = .string(v)
    } else if let v: [JSONValue] = try? c.decode([JSONValue].self) {
      self = .array(v)
    } else if let v: [String: JSONValue] = try? c.decode([String: JSONValue].self) {
      self = .object(v)
    } else {
      throw DecodingError.typeMismatch(JSONValue.self, .init(codingPath: decoder.codingPath, debugDescription: "unsupported JSON"))
    }
  }

  func encode(to encoder: Encoder) throws {
    var c: SingleValueEncodingContainer = encoder.singleValueContainer()
    switch self {
    case .string(let v): try c.encode(v)
    case .int(let v): try c.encode(v)
    case .double(let v): try c.encode(v)
    case .bool(let v): try c.encode(v)
    case .null: try c.encodeNil()
    case .array(let v): try c.encode(v)
    case .object(let v): try c.encode(v)
    }
  }

  var stringValue: String? {
    switch self {
    case .string(let v): return v
    case .int(let v): return String(v)
    case .double(let v): return String(v)
    case .bool(let v): return v ? "true" : "false"
    default: return nil
    }
  }

  var doubleValue: Double? {
    switch self {
    case .double(let v): return v
    case .int(let v): return Double(v)
    case .string(let v): return Double(v)
    default: return nil
    }
  }

  var intValue: Int64? {
    switch self {
    case .int(let v): return v
    case .double(let v): return Int64(v)
    case .string(let v): return Int64(v)
    default: return nil
    }
  }

  var boolValue: Bool? {
    switch self {
    case .bool(let v): return v
    case .int(let v): return v != 0
    case .string(let v): return (v as NSString).boolValue
    default: return nil
    }
  }

  var objectValue: [String: JSONValue]? {
    if case .object(let v) = self { return v }
    return nil
  }

  var arrayValue: [JSONValue]? {
    if case .array(let v) = self { return v }
    return nil
  }

  static func obj(_ pairs: [(String, JSONValue?)]) -> JSONValue {
    var d: [String: JSONValue] = [:]
    for (k, v) in pairs where v != nil { d[k] = v }
    return .object(d)
  }
}
