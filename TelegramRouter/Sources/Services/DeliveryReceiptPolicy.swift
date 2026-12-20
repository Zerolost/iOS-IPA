import Foundation

struct DeliveryReceiptValidator {
  enum Error: LocalizedError {
    case incomplete(expected: Int, actual: Int)
    case invalid

    var errorDescription: String? {
      switch self {
      case .incomplete(let expected, let actual): return "确认回执不完整（需要 \(expected) 条，收到 \(actual) 条）；已保留待人工核对，未自动重发。"
      case .invalid: return "确认回执含未知、重复或无效消息 ID；已保留待人工核对，未自动重发。"
      }
    }
  }

  static func messageIDs(from result: JSONValue, expectedCount: Int) throws -> [Int] {
    guard expectedCount > 0 else { throw Error.invalid }
    let values: [JSONValue]
    if expectedCount == 1 {
      values = [result]
    } else {
      guard let array: [JSONValue] = result.arrayValue else { throw Error.incomplete(expected: expectedCount, actual: 0) }
      values = array
    }
    guard values.count == expectedCount else {
      throw Error.incomplete(expected: expectedCount, actual: values.count)
    }
    let ids: [Int] = values.compactMap { value in
      guard case .int(let raw)? = value.objectValue?["message_id"], let id: Int = Int(exactly: raw), id > 0 else { return nil }
      return id
    }
    guard ids.count == expectedCount, Set(ids).count == ids.count else { throw Error.invalid }
    return ids
  }
}
