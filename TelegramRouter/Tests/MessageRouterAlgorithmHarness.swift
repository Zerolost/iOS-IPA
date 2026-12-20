import Foundation
import Dispatch

enum AIClassifier {
  struct Candidate: Sendable {
    let id: String
    let label: String
    let aliases: [String]
    let keywords: [String]
  }
}

@main struct MessageRouterAlgorithmHarness {
  static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw HarnessFailure(message: message) }
  }

  static func main() throws {
    try correctnessChecks()
    if CommandLine.arguments.contains("--benchmark") { benchmark() }
    print("MessageRouterAlgorithmHarness PASS: duplicate IDs, disabled precedence, stable ties, Unicode, concurrent calls")
  }

  static func correctnessChecks() throws {
    let router: MessageRouter = MessageRouter()
    let duplicateFirst: Destination = Destination(id: "same", name: "first", chatId: 1, aliases: [], keywords: [], enabled: true)
    let duplicateSecond: Destination = Destination(id: "same", name: "second", chatId: 2, aliases: [], keywords: [], enabled: true)
    let duplicateRule: Rule = Rule(name: "duplicate", pattern: "signal", isRegex: false, destinationId: "same", priority: 0, enabled: true)
    let duplicateMatch: MessageRouter.Match? = router.localMatch(text: "signal", destinations: [duplicateFirst, duplicateSecond], rules: [duplicateRule])
    try require(duplicateMatch?.destination.name == "first", "duplicate destination IDs preserve first-match order")

    let disabledFirst: Destination = Destination(id: "same", name: "disabled", chatId: 3, aliases: [], keywords: [], enabled: false)
    let enabledLater: Destination = Destination(id: "same", name: "later", chatId: 4, aliases: [], keywords: [], enabled: true)
    try require(router.localMatch(text: "signal", destinations: [disabledFirst, enabledLater], rules: [duplicateRule])?.destination.name == "later", "disabled duplicate is skipped and later enabled duplicate remains eligible")

    let a: Destination = Destination(id: "a", name: "A", chatId: 5, aliases: [], keywords: [], enabled: true)
    let b: Destination = Destination(id: "b", name: "B", chatId: 6, aliases: [], keywords: [], enabled: true)
    let firstTie: Rule = Rule(name: "first", pattern: "same", isRegex: false, destinationId: "a", priority: 2, enabled: true)
    let secondTie: Rule = Rule(name: "second", pattern: "same", isRegex: false, destinationId: "b", priority: 2, enabled: true)
    let tieMatch: MessageRouter.Match? = router.localMatch(text: "SAME signal", destinations: [a, b], rules: [firstTie, secondTie])
    try require(tieMatch?.destination.id == "a", "equal scores retain first rule order")

    let unicodeDestination: Destination = Destination(id: "unicode", name: "unicode", chatId: 7, aliases: ["猫", "ÉCLAIR"], keywords: [], enabled: true)
    let unicodeMatch: MessageRouter.Match? = router.localMatch(text: "🐈猫和éclair🧪", destinations: [unicodeDestination], rules: [])
    try require(unicodeMatch?.destination.id == "unicode", "Unicode aliases retain case-insensitive substring matching")

    let concurrencyRules: [Rule] = (0..<64).map { index in
      Rule(name: "r\(index)", pattern: "token-\(index)", isRegex: false, destinationId: "d\(index)", priority: index, enabled: true)
    }
    let concurrencyDestinations: [Destination] = (0..<64).map { index in
      Destination(id: "d\(index)", name: "d\(index)", chatId: Int64(index + 10), aliases: [], keywords: [], enabled: true)
    }
    let successes: Int = LockedCounter.run(iterations: 256) { index in
      let expected: String = "d\(index % 64)"
      let result: MessageRouter.Match? = router.localMatch(text: "prefix token-\(index % 64) suffix", destinations: concurrencyDestinations, rules: concurrencyRules)
      return result?.destination.id == expected
    }
    try require(successes == 256, "parallel immutable routing calls return deterministic matches")
  }

  static func benchmark() {
    let count: Int = 512
    let destinations: [Destination] = (0..<count).map { index in
      Destination(id: "dest-\(index)", name: "dest-\(index)", chatId: Int64(index + 10), aliases: [], keywords: [], enabled: true)
    }
    let rules: [Rule] = (0..<count).map { index in
      Rule(name: "rule-\(index)", pattern: "needle-\(index)", isRegex: false, destinationId: "dest-\(index)", priority: 0, enabled: true)
    }
    let texts: [String] = (0..<32).map { "ordinary-message-\($0)" }
    let router: MessageRouter = MessageRouter()
    for _ in 0..<2 { _ = runBatch(router: router, destinations: destinations, rules: rules, texts: texts) }
    var samples: [Double] = []
    for _ in 0..<9 {
      let start: UInt64 = DispatchTime.now().uptimeNanoseconds
      let checksum: Int = runBatch(router: router, destinations: destinations, rules: rules, texts: texts)
      let end: UInt64 = DispatchTime.now().uptimeNanoseconds
      precondition(checksum == 0)
      samples.append(Double(end - start) / 1_000_000.0)
    }
    let sorted: [Double] = samples.sorted()
    let median: Double = sorted[sorted.count / 2]
    let p95: Double = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
    print(String(format: "benchmark: optimized=%@ workload=512 destinations+512 rules x 32 texts, warmup=2, samples=9, median=%.3f ms, p95=%.3f ms, min=%.3f ms, max=%.3f ms", "swiftc -O", median, p95, sorted[0], sorted[sorted.count - 1]))
  }

  static func runBatch(router: MessageRouter, destinations: [Destination], rules: [Rule], texts: [String]) -> Int {
    var checksum: Int = 0
    for text in texts {
      if let match: MessageRouter.Match = router.localMatch(text: text, destinations: destinations, rules: rules) {
        checksum += match.destination.id.utf8.count
      }
    }
    return checksum
  }
}

struct HarnessFailure: Error, CustomStringConvertible {
  let message: String
  var description: String { message }
}

enum LockedCounter {
  static func run(iterations: Int, operation: @escaping (Int) -> Bool) -> Int {
    let lock: NSLock = NSLock()
    var result: Int = 0
    DispatchQueue.concurrentPerform(iterations: iterations) { index in
      if operation(index) {
        lock.lock()
        result += 1
        lock.unlock()
      }
    }
    return result
  }
}
