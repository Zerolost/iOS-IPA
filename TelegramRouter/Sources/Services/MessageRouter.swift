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
    var enabledByID: [String: Int] = [:]
    if !rules.isEmpty {
      enabledByID.reserveCapacity(destinations.count)
      for index: Int in destinations.indices where destinations[index].enabled {
        let id: String = destinations[index].id
        if enabledByID[id] == nil { enabledByID[id] = index }
      }
    }

    for rule: Rule in rules where rule.enabled {
      guard let index: Int = enabledByID[rule.destinationId] else { continue }
      if let best: Match = best {
        let upperScore: Double = 1000 + Double(rule.priority) * 10 + Double(rule.pattern.utf8.count) / 100
        if upperScore <= best.score { continue }
      }
      let hit: Bool
      if rule.isRegex {
        hit = (try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]))
          .map { $0.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil } ?? false
      } else {
        hit = !rule.pattern.isEmpty && lower.contains(rule.pattern.lowercased())
      }
      guard hit else { continue }
      let score: Double = 1000 + Double(rule.priority) * 10 + Double(rule.pattern.count) / 100
      best = Match(destination: destinations[index], score: score, reason: "规则「\(rule.name)」命中", source: "规则")
    }
    if best != nil { return best }

    let hash: Bool = lower.utf8.contains(UInt8(ascii: "#"))
    let at: Bool = lower.utf8.contains(UInt8(ascii: "@"))
    let bracket: Bool = lower.utf8.contains(UInt8(ascii: "["))
    for dest: Destination in destinations where dest.enabled {
      var score: Double = 0
      var hits: [String] = []
      for alias: String in dest.aliases where !alias.isEmpty {
        if lower.contains(alias.lowercased()) {
          score += 60
          if hits.count < 4 { hits.append(alias) }
        }
      }
      for keyword: String in dest.keywords where !keyword.isEmpty {
        if lower.contains(keyword.lowercased()) {
          score += 20
          if hits.count < 4 { hits.append(keyword) }
        }
      }
      if hash {
        let tag: String = "#\(dest.name)"
        if lower.contains(tag.lowercased()) {
          score += 200
          if hits.count < 4 { hits.append(tag) }
        }
      }
      if at {
        let tag: String = "@\(dest.name)"
        if lower.contains(tag.lowercased()) {
          score += 200
          if hits.count < 4 { hits.append(tag) }
        }
      }
      if bracket {
        let tag: String = "[\(dest.name)]"
        if lower.contains(tag.lowercased()) {
          score += 200
          if hits.count < 4 { hits.append(tag) }
        }
      }
      if score > 0, best == nil || score > best!.score {
        best = Match(destination: dest, score: score, reason: "关键词命中: \(hits.joined(separator: "、"))", source: "关键词")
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
