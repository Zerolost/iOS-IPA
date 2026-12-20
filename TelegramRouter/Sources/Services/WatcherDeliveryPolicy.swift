import Foundation

struct WatcherDeliveryPolicy {
  static func committedCursor(start: Int, freshMessageIds: [Int], delivered: (Int) -> Bool) -> Int {
    var cursor: Int = start
    for messageId in freshMessageIds.sorted() where messageId > cursor {
      guard delivered(messageId) else { break }
      cursor = messageId
    }
    return cursor
  }

  static func isCurrent(generation: Int, expected: Int) -> Bool {
    generation == expected
  }
}
