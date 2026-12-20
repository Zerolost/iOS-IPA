import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct AIClassifier {
  struct Candidate: Sendable {
    let id: String
    let label: String
    let aliases: [String]
    let keywords: [String]
  }

  static func classify(text: String, config: AIConfig, candidates: [Candidate]) async -> RouteDecision? {
    guard config.enabled, !config.apiKey.isEmpty, !candidates.isEmpty,
          let url: URL = URL(string: config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions") else {
      return nil
    }
    let catalog: String = candidates.map { c in
      let hints: [String] = (c.aliases + c.keywords).filter { !$0.isEmpty }
      return "- id=\(c.id) | \(c.label)" + (hints.isEmpty ? "" : " | 线索: \(hints.joined(separator: ", "))")
    }.joined(separator: "\n")

    let user: String = """
    待投递内容：
    ---
    \(String(text.prefix(4000)))
    ---

    可选目标：
    \(catalog)

    根据内容选出最合适的 1 个目标。只返回 JSON。
    """

    let body: JSONValue = .obj([
      ("model", .string(config.model)),
      ("temperature", .double(config.temperature)),
      ("messages", .array([
        .object(["role": .string("system"), "content": .string(config.systemPrompt)]),
        .object(["role": .string("user"), "content": .string(user)])
      ]))
    ])
    let encoder: JSONEncoder = JSONEncoder()
    guard let httpBody: Data = try? encoder.encode(body) else { return nil }
    var req: URLRequest = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
    req.httpBody = httpBody
    req.timeoutInterval = Double(max(5, config.timeout))

    do {
      let (data, response) = try await URLSession.shared.data(for: req)
      guard let http: HTTPURLResponse = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
      guard let root: [String: JSONValue] = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue,
            let choices: [JSONValue] = root["choices"]?.arrayValue,
            let content: String = choices.first?.objectValue?["message"]?.objectValue?["content"]?.stringValue else { return nil }
      return parse(content, validIds: Set(candidates.map(\.id)))
    } catch {
      return nil
    }
  }

  static func parse(_ raw: String, validIds: Set<String>) -> RouteDecision? {
    let cleaned: String = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "```json", with: "")
      .replacingOccurrences(of: "```", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let start: String.Index = cleaned.firstIndex(of: "{"),
          let end: String.Index = cleaned.lastIndex(of: "}"), start <= end,
          let data: Data = String(cleaned[start...end]).data(using: .utf8),
          let obj: [String: JSONValue] = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue else { return nil }
    let id: String? = obj["destination_id"]?.stringValue ?? obj["id"]?.stringValue
    let confidence: Double = obj["confidence"]?.doubleValue ?? (obj["confidence"]?.intValue.map(Double.init) ?? 0)
    let reason: String = obj["reason"]?.stringValue ?? "AI 判定"
    guard let id, validIds.contains(id) else { return nil }
    return RouteDecision(destinationId: id, confidence: confidence, reason: reason, source: "AI")
  }
}
