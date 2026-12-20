import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct AIChat {
  struct Turn: Sendable {
    let role: String
    let content: String
    let images: [String]

    init(role: String, content: String, images: [String] = []) {
      self.role = role
      self.content = content
      self.images = images
    }
  }

  struct Reply: Sendable {
    let text: String
    let model: String
    let latency: Double
    let usage: String
    let finishReason: String

    init(text: String, model: String, latency: Double, usage: String, finishReason: String = "") {
      self.text = text
      self.model = model
      self.latency = latency
      self.usage = usage
      self.finishReason = finishReason
    }
  }

  enum Outcome: Sendable {
    case ok(Reply)
    case failed(String)
  }

  static func endpoint(_ config: AIConfig) -> URL? {
    let base: String = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    guard !base.isEmpty, let url: URL = URL(string: base + "/chat/completions"),
          url.host != nil, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
          url.user == nil, url.password == nil else { return nil }
    return url
  }

  static func send(config: AIConfig, system: String, turns: [Turn]) async -> Outcome {
    await stream(config: config, system: system, turns: turns, onDelta: { (_: String) async in })
  }

  static func stream(config: AIConfig, system: String, turns: [Turn], onDelta: @escaping @Sendable (String) async -> Void) async -> Outcome {
    guard !config.apiKey.isEmpty else { return .failed("未配置 API Key，请到设置里填写") }
    guard let url: URL = endpoint(config) else { return .failed("Base URL 无效") }
    let started: Date = Date()
    let connection: AIStreamConnection = AIStreamConnection()
    do {
      let body: Data = try requestBody(config: config, system: system, turns: turns)
      var request: URLRequest = URLRequest(url: url)
      request.httpMethod = "POST"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
      request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
      request.httpBody = body
      request.timeoutInterval = Double(max(15, config.timeout))
      let reply: Reply = try await withTaskCancellationHandler(operation: {
        var parser: AIStreamSSEParser = AIStreamSSEParser()
        var accumulator: AIStreamAccumulator = AIStreamAccumulator()
        var status: Int = 0
        var isSSE: Bool = false
        var errorBody: Data = Data()
        for try await event: AIStreamNetworkEvent in connection.open(request) {
          try Task.checkCancellation()
          switch event {
          case .response(let code, let type):
            status = code
            isSSE = type.lowercased().contains("text/event-stream")
          case .data(let data):
            if !(200...299).contains(status) || !isSSE {
              errorBody.append(data.prefix(max(0, 16384 - errorBody.count)))
              if errorBody.count >= 16384 { throw AIStreamFailure(message: "HTTP \(status) · 提供商没有返回 SSE 流") }
              continue
            }
            let events: [String] = try parser.append(data)
            for payload: String in events {
              let delta: String = try accumulator.consume(payload)
              if !delta.isEmpty { await onDelta(delta) }
            }
            if accumulator.done { break }
          }
        }
        try Task.checkCancellation()
        guard (200...299).contains(status), isSSE else {
          let root: JSONValue? = try? JSONDecoder().decode(JSONValue.self, from: errorBody)
          let detail: String = root?.objectValue?["error"]?.objectValue?["message"]?.stringValue ?? "提供商必须支持 stream:true / text/event-stream"
          throw AIStreamFailure(message: "HTTP \(status) · \(String(detail.prefix(400)))")
        }
        for payload: String in try parser.finish() {
          let delta: String = try accumulator.consume(payload)
          if !delta.isEmpty { await onDelta(delta) }
        }
        try accumulator.validateEnd()
        return Reply(text: accumulator.text, model: accumulator.model.isEmpty ? config.model : accumulator.model,
          latency: Date().timeIntervalSince(started), usage: accumulator.usage, finishReason: accumulator.finishReason)
      }, onCancel: { connection.cancel() })
      connection.cancel()
      return .ok(reply)
    } catch is CancellationError {
      connection.cancel()
      return .failed("已取消")
    } catch {
      connection.cancel()
      if Task.isCancelled { return .failed("已取消") }
      let message: String = (error as? AIStreamFailure)?.message ?? "AI 流式连接失败，请检查网络或提供商"
      return .failed(message.replacingOccurrences(of: config.apiKey, with: "[redacted]"))
    }
  }

  static func requestBody(config: AIConfig, system: String, turns: [Turn]) throws -> Data {
    var messages: [JSONValue] = []
    if !system.isEmpty { messages.append(.object(["role": .string("system"), "content": .string(system)])) }
    var totalImageBytes: Int = 0
    for turn: Turn in turns {
      guard ["system", "user", "assistant"].contains(turn.role), turn.images.count <= 4 else {
        throw AIStreamFailure(message: "消息角色或图片数量无效")
      }
      var content: JSONValue = .string(turn.content)
      if !turn.images.isEmpty {
        var parts: [JSONValue] = [.object(["type": .string("text"), "text": .string(turn.content)])]
        for image: String in turn.images {
          guard image.hasPrefix("data:image/jpeg;base64,") || image.hasPrefix("data:image/png;base64,") || image.hasPrefix("data:image/webp;base64,"),
                image.utf8.count <= 2_800_000,
                let comma: String.Index = image.firstIndex(of: ","),
                Data(base64Encoded: String(image[image.index(after: comma)...])) != nil else {
            throw AIStreamFailure(message: "图片必须是经过限容的 image data URL")
          }
          totalImageBytes += image.utf8.count
          guard totalImageBytes <= 8_000_000 else { throw AIStreamFailure(message: "图片输入超过安全大小限制") }
          parts.append(.object(["type": .string("image_url"), "image_url": .object(["url": .string(image), "detail": .string("low")])]))
        }
        content = .array(parts)
      }
      messages.append(.object(["role": .string(turn.role), "content": content]))
    }
    let body: JSONValue = .object([
      "model": .string(config.model), "temperature": .double(config.temperature),
      "max_tokens": .int(Int64(max(64, min(16384, config.chatMaxTokens)))),
      "stream": .bool(true), "messages": .array(messages)
    ])
    return try JSONEncoder().encode(body)
  }

  static func listModels(config: AIConfig) async -> [String] {
    guard !config.apiKey.isEmpty, let url: URL = endpoint(config) else { return [] }
    let modelsURL: URL = url.deletingLastPathComponent().appendingPathComponent("models")
    var request: URLRequest = URLRequest(url: modelsURL)
    request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
    request.timeoutInterval = 15
    guard let (data, response) = try? await URLSession.shared.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200,
          let root: [String: JSONValue] = (try? JSONDecoder().decode(JSONValue.self, from: data))?.objectValue,
          let items: [JSONValue] = root["data"]?.arrayValue else { return [] }
    return items.compactMap { (item: JSONValue) -> String? in item.objectValue?["id"]?.stringValue }.sorted()
  }
}
