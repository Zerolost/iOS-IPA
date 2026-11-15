import Foundation

struct MessageRouter {
  struct Match: Sendable {
    let destination: Destination
    let score: Double
    let reason: String
    let source: String
  }

  func localMatch(text: String, destinations: [Destination], rules: [Rule]) -> Match? {
    let lower: String = text.lowercased()
    var best: Match?

    for rule: Rule in rules where rule.enabled {
      guard let dest: Destination = destinations.first(where: { $0.id == rule.destinationId && $0.enabled }) else { continue }
      let hit: Bool
      if rule.isRegex {
        hit = (try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]))
          .map { $0.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil } ?? false
      } else {
        hit = !rule.pattern.isEmpty && lower.contains(rule.pattern.lowercased())
      }
      guard hit else { continue }
      let score: Double = 1000 + Double(rule.priority) * 10 + Double(rule.pattern.count) / 100
      if best == nil || score > best!.score {
        best = Match(destination: dest, score: score, reason: "规则「\(rule.name)」命中", source: "规则")
      }
    }
    if best != nil { return best }

    for dest: Destination in destinations where dest.enabled {
      var score: Double = 0
      var hits: [String] = []
      for alias: String in dest.aliases where !alias.isEmpty {
        if lower.contains(alias.lowercased()) {
          score += 60
          hits.append(alias)
        }
      }
      for kw: String in dest.keywords where !kw.isEmpty {
        if lower.contains(kw.lowercased()) {
          score += 20
          hits.append(kw)
        }
      }
      // 显式前缀 #目标 / @目标 / [目标]
      for tag: String in ["#\(dest.name)", "@\(dest.name)", "[\(dest.name)]"] {
        if lower.contains(tag.lowercased()) { score += 200; hits.append(tag) }
      }
      if score > 0, best == nil || score > best!.score {
        best = Match(destination: dest, score: score, reason: "关键词命中: \(hits.prefix(4).joined(separator: "、"))", source: "关键词")
      }
    }
    return best
  }

  func candidates(_ destinations: [Destination]) -> [AIClassifier.Candidate] {
    destinations.filter(\.enabled).map {
      AIClassifier.Candidate(id: $0.id, label: $0.routeLabel, aliases: $0.aliases, keywords: $0.keywords)
    }
  }

  func fallback(_ destinations: [Destination]) -> Destination? {
    destinations.first(where: { $0.enabled && $0.name.localizedCaseInsensitiveContains("默认") })
      ?? destinations.first(where: { $0.enabled && $0.aliases.contains(where: { $0 == "*" || $0 == "默认" }) })
  }
}
