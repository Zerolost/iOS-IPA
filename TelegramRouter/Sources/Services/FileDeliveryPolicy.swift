import Foundation

struct FileDeliveryPolicy {
  enum Mode: Sendable {
    case dryRun
    case requireConfirmation
    case send
  }

  struct Plan: Sendable {
    let destination: Destination
    let decision: RouteDecision
    let mode: Mode
  }

  static func plan(fileName: String, caption: String?, config: RouterConfig, classifier: MessageRouter) -> Plan? {
    let enabled: [Destination] = config.destinations.filter(\.enabled)
    guard !enabled.isEmpty else { return nil }
    let text: String = [caption, fileName]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .joined(separator: "\n")
    let match: MessageRouter.Match? = classifier.localMatch(text: text, destinations: enabled, rules: config.rules)
    let destination: Destination = match?.destination
      ?? classifier.fallback(enabled)
      ?? enabled[0]
    let decision: RouteDecision = match.map {
      RouteDecision(destinationId: $0.destination.id, confidence: min(0.99, 0.6 + $0.score / 1000), reason: $0.reason, source: $0.source)
    } ?? RouteDecision(
      destinationId: destination.id, confidence: 0.3, reason: "文件未命中规则，使用默认目标", source: "文件兜底")
    let mode: Mode = config.dryRun ? .dryRun : (config.requireConfirm ? .requireConfirmation : .send)
    return Plan(destination: destination, decision: decision, mode: mode)
  }
}
