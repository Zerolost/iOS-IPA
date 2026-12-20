import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct AIStreamFailure: Error, LocalizedError, Sendable {
  let message: String
  var errorDescription: String? { message }
}

struct AIStreamSSEParser {
  private var pending: Data = Data()
  private var eventLines: [String] = []
  private var eventBytes: Int = 0
  private var skipLF: Bool = false
  private var firstLine: Bool = true
  let maximumEventBytes: Int

  init(maximumEventBytes: Int = 262144) {
    self.maximumEventBytes = maximumEventBytes
  }

  mutating func append(_ data: Data) throws -> [String] {
    var events: [String] = []
    for byte: UInt8 in data {
      if skipLF {
        skipLF = false
        if byte == 10 { continue }
      }
      if byte == 10 || byte == 13 {
        try consumeLine(into: &events)
        skipLF = byte == 13
      } else {
        pending.append(byte)
        if pending.count + eventBytes > maximumEventBytes {
          throw AIStreamFailure(message: "SSE 事件超过安全大小限制")
        }
      }
    }
    return events
  }

  mutating func finish() throws -> [String] {
    var events: [String] = []
    if !pending.isEmpty { try consumeLine(into: &events) }
    if !eventLines.isEmpty {
      events.append(eventLines.joined(separator: "\n"))
      eventLines = []
      eventBytes = 0
    }
    return events
  }

  private mutating func consumeLine(into events: inout [String]) throws {
    guard var line: String = String(data: pending, encoding: .utf8) else {
      throw AIStreamFailure(message: "SSE 含无效 UTF-8")
    }
    pending.removeAll(keepingCapacity: true)
    if firstLine {
      firstLine = false
      if line.hasPrefix("\u{FEFF}") { line.removeFirst() }
    }
    if line.isEmpty {
      if !eventLines.isEmpty { events.append(eventLines.joined(separator: "\n")) }
      eventLines = []
      eventBytes = 0
      return
    }
    if line.hasPrefix(":") { return }
    if line == "data" || line.hasPrefix("data:") {
      var value: String = line == "data" ? "" : String(line.dropFirst(5))
      if value.hasPrefix(" ") { value.removeFirst() }
      eventBytes += value.utf8.count + 1
      guard eventBytes <= maximumEventBytes else {
        throw AIStreamFailure(message: "SSE 事件超过安全大小限制")
      }
      eventLines.append(value)
    }
  }
}

struct AIStreamAccumulator {
  private(set) var text: String = ""
  private(set) var model: String = ""
  private(set) var usage: String = ""
  private(set) var finishReason: String = ""
  private(set) var done: Bool = false
  let maximumResponseBytes: Int

  init(maximumResponseBytes: Int = 524288) {
    self.maximumResponseBytes = maximumResponseBytes
  }

  mutating func consume(_ payload: String) throws -> String {
    guard !done else { return "" }
    if payload.trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" {
      done = true
      return ""
    }
    guard let data: Data = payload.data(using: .utf8),
          let root: [String: JSONValue] = try JSONDecoder().decode(JSONValue.self, from: data).objectValue else {
      throw AIStreamFailure(message: "SSE 数据不是有效的 JSON 对象")
    }
    if let error: JSONValue = root["error"], error != .null {
      let detail: String = error.objectValue?["message"]?.stringValue ?? error.stringValue ?? "提供商返回错误"
      throw AIStreamFailure(message: "AI 提供商错误: \(String(detail.prefix(400)))")
    }
    if let value: String = root["model"]?.stringValue { model = value }
    if let value: [String: JSONValue] = root["usage"]?.objectValue {
      usage = "\(value["prompt_tokens"]?.intValue ?? 0) → \(value["completion_tokens"]?.intValue ?? 0) tokens"
    }
    guard let choice: [String: JSONValue] = root["choices"]?.arrayValue?.first?.objectValue else { return "" }
    if let reason: String = choice["finish_reason"]?.stringValue { finishReason = reason }
    let content: JSONValue? = choice["delta"]?.objectValue?["content"]
    let delta: String
    if case .string(let value) = content {
      delta = value
    } else if case .array(let parts) = content {
      delta = parts.compactMap { (part: JSONValue) -> String? in
        guard let object: [String: JSONValue] = part.objectValue,
              object["type"]?.stringValue == "text" else { return nil }
        return object["text"]?.stringValue
      }.joined()
    } else {
      delta = ""
    }
    guard text.utf8.count + delta.utf8.count <= maximumResponseBytes else {
      throw AIStreamFailure(message: "AI 响应超过安全大小限制")
    }
    text += delta
    return delta
  }

  func validateEnd() throws {
    guard done || !finishReason.isEmpty else {
      throw AIStreamFailure(message: "AI 流提前断开，未收到 [DONE] 或 finish_reason")
    }
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw AIStreamFailure(message: "AI 流没有文本内容")
    }
    if finishReason == "content_filter" || finishReason == "error" {
      throw AIStreamFailure(message: "AI 响应未完成: \(finishReason)")
    }
  }
}

enum AIStreamNetworkEvent: Sendable {
  case response(Int, String)
  case data(Data)
}

final class AIStreamConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let lock: NSLock = NSLock()
  private var session: URLSession?
  private var task: URLSessionDataTask?
  private var continuation: AsyncThrowingStream<AIStreamNetworkEvent, Error>.Continuation?
  private var cancelled: Bool = false

  func open(_ request: URLRequest) -> AsyncThrowingStream<AIStreamNetworkEvent, Error> {
    AsyncThrowingStream(bufferingPolicy: .bufferingOldest(64)) { (continuation: AsyncThrowingStream<AIStreamNetworkEvent, Error>.Continuation) in
      lock.lock()
      if cancelled {
        lock.unlock()
        continuation.finish(throwing: CancellationError())
        return
      }
      self.continuation = continuation
      let configuration: URLSessionConfiguration = .ephemeral
      configuration.urlCache = nil
      configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
      configuration.timeoutIntervalForRequest = request.timeoutInterval
      configuration.timeoutIntervalForResource = max(120, request.timeoutInterval * 4)
      let queue: OperationQueue = OperationQueue()
      queue.maxConcurrentOperationCount = 1
      let session: URLSession = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
      self.session = session
      let task: URLSessionDataTask = session.dataTask(with: request)
      self.task = task
      lock.unlock()
      continuation.onTermination = { @Sendable [weak self] (termination: AsyncThrowingStream<AIStreamNetworkEvent, Error>.Continuation.Termination) in
        self?.cancel()
      }
      task.resume()
    }
  }

  func cancel() {
    lock.lock()
    cancelled = true
    let task: URLSessionDataTask? = self.task
    let continuation: AsyncThrowingStream<AIStreamNetworkEvent, Error>.Continuation? = self.continuation
    self.continuation = nil
    lock.unlock()
    task?.cancel()
    continuation?.finish(throwing: CancellationError())
  }

  private func yield(_ event: AIStreamNetworkEvent) {
    lock.lock()
    let continuation: AsyncThrowingStream<AIStreamNetworkEvent, Error>.Continuation? = self.continuation
    lock.unlock()
    if case .dropped = continuation?.yield(event) {
      continuation?.finish(throwing: AIStreamFailure(message: "流式消费者过慢，已停止而非丢弃内容"))
      cancel()
    }
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
    let http: HTTPURLResponse? = response as? HTTPURLResponse
    yield(.response(http?.statusCode ?? 0, http?.value(forHTTPHeaderField: "Content-Type") ?? ""))
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    yield(.data(data))
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    lock.lock()
    let continuation: AsyncThrowingStream<AIStreamNetworkEvent, Error>.Continuation? = self.continuation
    self.continuation = nil
    self.task = nil
    self.session = nil
    lock.unlock()
    if let error: Error { continuation?.finish(throwing: error) } else { continuation?.finish() }
    session.finishTasksAndInvalidate()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
    let original: URL? = task.originalRequest?.url
    let target: URL? = request.url
    let safe: Bool = original?.scheme == target?.scheme && original?.host == target?.host && original?.port == target?.port
    completionHandler(safe ? request : nil)
  }
}
