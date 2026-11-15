import Foundation

// OpenAI 兼容对话，用于模型可行性测试
struct AIChat {
  struct Turn: Sendable {
    let role: String
    let content: String
  }

  struct Reply: Sendable {
    let text: String
    let model: String
    let latency: Double
    let usage: String
  }

  // String 不遵循 Error，用显式结果类型
  enum Outcome: Sendable {
    case ok(Reply)
    case failed(String)
  }

  static func endpoint(_ config: AIConfig) -> URL? {
    let base: String = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard !base.isEmpty else { return nil }
    return URL(string: base + "/chat/completions")
  }

  static func send(config: AIConfig, system: String, turns: [Turn]) async -> Outcome {
    guard !config.apiKey.isEmpty else { return .failed("未配置 API Key，请到设置里填写") }
    guard let url: URL = endpoint(config) else { return .failed("Base URL 无效") }
    let started: Date = Date()

    var messages: [JSONValue] = []
    if !system.isEmpty {
      messages.append(.object(["role": .string("system"), "content": .string(system)]))
    }
    for t in turns {
      messages.append(.object(["role": .string(t.role), "content": .string(t.content)]))
    }
    let body: JSONValue = .obj([
      ("model", .string(config.model)),
      ("temperature", .double(config.temperature)),
      ("max_tokens", .int(Int64(max(64, config.chatMaxTokens)))),
      ("messages", .array(messages))
    ])

    guard let httpBody: Data = try? JSONEncoder().encode(body) else { return .failed("请求构造失败") }
    var req: URLRequest = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
    req.httpBody = httpBody
    req.timeoutInterval = Double(max(15, config.timeout))

    do {
      let (data, response) = try await URLSession.shared.data(for: req)
      let latency: Double = Date().timeIntervalSince(started)
      let status: Int = (response as? HTTPURLResponse)?.statusCode ?? 0
      let root: [String: JSONValue]? = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue

      guard (200...299).contains(status) else {
        let detail: String = root?["error"]?.objectValue?["message"]?.stringValue
          ?? String(data: data.prefix(300), encoding: .utf8) ?? ""
        return .failed("HTTP \(status) · \(detail)")
      }
      guard let choices: [JSONValue] = root?["choices"]?.arrayValue,
            let message: [String: JSONValue] = choices.first?.objectValue?["message"]?.objectValue,
            let content: String = message["content"]?.stringValue,
            !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return .failed("响应里没有内容，可能是模型名错误或该端点不支持 /chat/completions")
      }

      var usageText: String = ""
      if let usage: [String: JSONValue] = root?["usage"]?.objectValue {
        let p: Int64 = usage["prompt_tokens"]?.intValue ?? 0
        let c: Int64 = usage["completion_tokens"]?.intValue ?? 0
        usageText = "\(p) → \(c) tokens"
      }
      let modelName: String = root?["model"]?.stringValue ?? config.model
      return .ok(Reply(text: content, model: modelName, latency: latency, usage: usageText))
    } catch {
      return .failed("网络错误: \(error.localizedDescription)")
    }
  }

  // 拉模型列表，用于测试端点是否可用
  static func listModels(config: AIConfig) async -> [String] {
    guard !config.apiKey.isEmpty, let url: URL = endpoint(config) else { return [] }
    let modelsURL: URL = url.deletingLastPathComponent().appendingPathComponent("models")
    var req: URLRequest = URLRequest(url: modelsURL)
    req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
    req.timeoutInterval = 15
    guard let (data, response) = try? await URLSession.shared.data(for: req),
          (response as? HTTPURLResponse)?.statusCode == 200,
          let root: [String: JSONValue] = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue,
          let items: [JSONValue] = root["data"]?.arrayValue else { return [] }
    return items.compactMap { $0.objectValue?["id"]?.stringValue }.sorted()
  }
}
