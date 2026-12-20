import Foundation
import Network

struct MCPHTTPRequest {
  let method: String
  let path: String
  let query: [String: String]
  let headers: [String: String]
  let body: Data

  var key: String? {
    if let raw: String = headers["authorization"], raw.lowercased().hasPrefix("bearer ") {
      return String(raw.dropFirst(7)).trimmingCharacters(in: .whitespaces)
    }
    if let v: String = headers["x-mcp-key"] { return v }
    return query["token"]
  }

  func header(_ name: String) -> String? { headers[name.lowercased()] }
}

// 极简 HTTP/1.1 连接：keep-alive、Content-Length、SSE chunked
final class MCPHTTPConnection {
  private let conn: NWConnection
  private let queue: DispatchQueue
  private var buffer: Data = Data()
  private var closed: Bool = false
  private var sseMode: Bool = false
  private var ping: DispatchSourceTimer?

  var onRequest: ((MCPHTTPRequest, MCPHTTPConnection) -> Void)?
  var onClose: (() -> Void)?
  // 由 server 持有，保证连接对象活到 socket 结束
  var onDispose: (() -> Void)?

  init(conn: NWConnection, queue: DispatchQueue) {
    self.conn = conn
    self.queue = queue
  }

  func start() {
    conn.stateUpdateHandler = { [weak self] state in
      switch state {
      case .failed, .cancelled:
        self?.shutdown()
      default:
        break
      }
    }
    conn.start(queue: queue)
    receive()
  }

  private func receive() {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] data, _, isComplete, error in
      guard let self else { return }
      if let data, !data.isEmpty {
        self.buffer.append(data)
        self.drain()
      }
      if error != nil || isComplete {
        self.shutdown()
        return
      }
      if !self.closed { self.receive() }
    }
  }

  private func drain() {
    let sep: Data = Data("\r\n\r\n".utf8)
    while true {
      guard let range: Range<Data.Index> = buffer.range(of: sep) else { return }
      let headEnd: Int = buffer.distance(from: buffer.startIndex, to: range.upperBound)
      guard let head: String = String(data: buffer.subdata(in: 0..<(headEnd - 4)), encoding: .utf8) else {
        close(status: 400, text: "bad request")
        return
      }
      var lines: [String] = head.components(separatedBy: "\r\n")
      guard !lines.isEmpty else { return }
      let first: [Substring] = lines.removeFirst().split(separator: " ")
      guard first.count >= 2 else {
        close(status: 400, text: "bad request line")
        return
      }
      let method: String = String(first[0]).uppercased()
      let target: String = String(first[1])
      var headers: [String: String] = [:]
      for line in lines {
        guard let idx: String.Index = line.firstIndex(of: ":") else { continue }
        let k: String = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
        let v: String = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
        headers[k] = v
      }
      let length: Int = Int(headers["content-length"] ?? "0") ?? 0
      let total: Int = headEnd + length
      if buffer.count < total { return }
      let body: Data = buffer.subdata(in: headEnd..<total)
      buffer = buffer.subdata(in: total..<buffer.count)

      var path: String = target
      var query: [String: String] = [:]
      if let q: String.Index = target.firstIndex(of: "?") {
        path = String(target[..<q])
        let raw: String = String(target[target.index(after: q)...])
        for pair in raw.split(separator: "&") {
          let kv: [Substring] = pair.split(separator: "=", maxSplits: 1)
          let k: String = String(kv[0]).removingPercentEncoding ?? String(kv[0])
          let v: String = kv.count > 1 ? (String(kv[1]).removingPercentEncoding ?? String(kv[1])) : ""
          query[k] = v
        }
      }
      if path.count > 1 && path.hasSuffix("/") { path = String(path.dropLast()) }
      let req: MCPHTTPRequest = MCPHTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
      if method == "OPTIONS" {
        send(status: 204, headers: corsHeaders(), body: Data())
        continue
      }
      onRequest?(req, self)
    }
  }

  func corsHeaders() -> [String: String] {
    [
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Headers": "content-type, authorization, mcp-session-id, mcp-protocol-version, x-mcp-key",
      "Access-Control-Allow-Methods": "GET, POST, DELETE, OPTIONS",
      "Access-Control-Expose-Headers": "mcp-session-id"
    ]
  }

  func send(status: Int, headers: [String: String] = [:], body: Data, closeAfter: Bool = false) {
    var h: [String: String] = corsHeaders()
    for (k, v) in headers { h[k] = v }
    h["Content-Length"] = "\(body.count)"
    h["Server"] = "TelegramRouterMCP/1.0"
    h["Connection"] = closeAfter ? "close" : "keep-alive"
    var head: String = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
    for (k, v) in h { head += "\(k): \(v)\r\n" }
    head += "\r\n"
    var out: Data = Data(head.utf8)
    out.append(body)
    if closeAfter {
      conn.send(content: out, completion: .contentProcessed { [weak self] _ in self?.shutdown() })
    } else {
      conn.send(content: out, completion: .contentProcessed { _ in })
    }
  }

  func sendJSON(_ object: Any, status: Int = 200, headers: [String: String] = [:], closeAfter: Bool = false) {
    let data: Data = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    var h: [String: String] = ["Content-Type": "application/json; charset=utf-8"]
    for (k, v) in headers { h[k] = v }
    send(status: status, headers: h, body: data, closeAfter: closeAfter)
  }

  func sendText(_ text: String, status: Int = 200, closeAfter: Bool = false) {
    send(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8), closeAfter: closeAfter)
  }

  func beginSSE(headers: [String: String] = [:]) {
    var h: [String: String] = corsHeaders()
    for (k, v) in headers { h[k] = v }
    h["Content-Type"] = "text/event-stream; charset=utf-8"
    h["Cache-Control"] = "no-cache, no-transform"
    h["Connection"] = "keep-alive"
    h["X-Accel-Buffering"] = "no"
    h["Transfer-Encoding"] = "chunked"
    var head: String = "HTTP/1.1 200 OK\r\n"
    for (k, v) in h { head += "\(k): \(v)\r\n" }
    head += "\r\n"
    sseMode = true
    conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
    let timer: DispatchSourceTimer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + 20, repeating: 20)
    timer.setEventHandler { [weak self] in self?.sendComment("ping") }
    timer.resume()
    ping = timer
  }

  private func writeChunk(_ data: Data) {
    guard !closed, sseMode else { return }
    var out: Data = Data((String(data.count, radix: 16) + "\r\n").utf8)
    out.append(data)
    out.append(Data("\r\n".utf8))
    conn.send(content: out, completion: .contentProcessed { _ in })
  }

  func sendEvent(event: String? = nil, data: String) {
    var s: String = ""
    if let event { s += "event: \(event)\n" }
    for line in data.split(separator: "\n", omittingEmptySubsequences: false) {
      s += "data: \(line)\n"
    }
    s += "\n"
    writeChunk(Data(s.utf8))
  }

  func sendComment(_ text: String) {
    writeChunk(Data(": \(text)\n\n".utf8))
  }

  func close(status: Int, text: String) {
    send(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(text.utf8), closeAfter: true)
  }

  func shutdown() {
    if closed { return }
    closed = true
    ping?.cancel()
    ping = nil
    if sseMode {
      conn.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { [weak self] _ in self?.conn.cancel() })
      sseMode = false
    } else {
      conn.cancel()
    }
    onDispose?()
    onDispose = nil
    onClose?()
    onClose = nil
  }

  private static func reason(_ code: Int) -> String {
    switch code {
    case 200: return "OK"
    case 202: return "Accepted"
    case 204: return "No Content"
    case 400: return "Bad Request"
    case 401: return "Unauthorized"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 413: return "Payload Too Large"
    case 500: return "Internal Server Error"
    default: return "OK"
    }
  }
}

final class MCPHTTPServer {
  private let queue: DispatchQueue = DispatchQueue(label: "com.minis.telegramrouter.mcp.http", qos: .utility)
  private let queueKey: DispatchSpecificKey<Void> = DispatchSpecificKey<Void>()
  private var listener: NWListener?
  private var active: [ObjectIdentifier: MCPHTTPConnection] = [:]
  private(set) var port: UInt16 = 0

  var onRequest: ((MCPHTTPRequest, MCPHTTPConnection) -> Void)?
  var onLog: ((String) -> Void)?
  var onState: ((String, UInt64) -> Void)?

  init() {
    queue.setSpecific(key: queueKey, value: ())
  }

  func start(port: UInt16, bonjour: String?, lifecycleGeneration: UInt64, loopbackOnly: Bool = false) throws {
    stop()
    let params: NWParameters = NWParameters.tcp
    params.allowLocalEndpointReuse = true
    guard let nwPort: NWEndpoint.Port = NWEndpoint.Port(rawValue: port) else {
      throw NSError(domain: "MCP", code: 1, userInfo: [NSLocalizedDescriptionKey: "端口无效: \(port)"])
    }
    if loopbackOnly {
      params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: nwPort)
    }
    let l: NWListener
    do {
      l = try NWListener(using: params, on: nwPort)
    } catch {
      throw NSError(domain: "MCP", code: 2, userInfo: [NSLocalizedDescriptionKey: "监听 \(port) 失败: \(error.localizedDescription)"])
    }
    if let bonjour, !bonjour.isEmpty {
      l.service = NWListener.Service(name: bonjour, type: "_mcp._tcp")
    }
    l.stateUpdateHandler = { [weak self] state in
      switch state {
      case .ready:
        self?.onLog?("监听已就绪 :\(port)")
        self?.onState?("ready", lifecycleGeneration)
      case .waiting(let err):
        // 常见：本地网络权限未授予 / 端口被占
        self?.onLog?("监听等待: \(err.localizedDescription)")
        self?.onState?("waiting", lifecycleGeneration)
      case .failed(let err):
        self?.onLog?("监听失败: \(err.localizedDescription)")
        self?.onState?("failed", lifecycleGeneration)
      default:
        break
      }
    }
    l.newConnectionHandler = { [weak self] conn in
      guard let self else { return }
      let c: MCPHTTPConnection = MCPHTTPConnection(conn: conn, queue: self.queue)
      c.onRequest = self.onRequest
      // 必须强持有：否则 handler 返回后对象释放，socket 只完成握手不处理数据
      self.active[ObjectIdentifier(c)] = c
      c.onDispose = { [weak self, weak c] in
        guard let self, let c else { return }
        self.active.removeValue(forKey: ObjectIdentifier(c))
      }
      c.start()
    }
    l.start(queue: queue)
    listener = l
    self.port = port
  }

  func stop() {
    let block: () -> Void = { [weak self] in
      guard let self else { return }
      self.listener?.cancel()
      self.listener = nil
      let list: [MCPHTTPConnection] = Array(self.active.values)
      self.active.removeAll()
      for c in list { c.shutdown() }
      self.port = 0
    }
    if DispatchQueue.getSpecific(key: queueKey) != nil {
      block()
    } else {
      queue.sync(execute: block)
    }
  }
}
