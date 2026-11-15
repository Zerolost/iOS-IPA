import Foundation
import Network

// 极简 HTTP/1.1 服务器。支持：
// - keep-alive（同一连接连续多个请求，客户端拉完 /v1/models 紧接着发 chat）
// - Expect: 100-continue（curl / 多数客户端 POST 大 body 时会先等 100）
// - chunked 请求体
// - chunked 流式响应（SSE）
// 只监听本机或局域网，不做 TLS。

final class HTTPServer {
  struct Request {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
    let keepAlive: Bool

    var json: [String: Any] {
      (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }

    func header(_ name: String) -> String? { headers[name.lowercased()] }
  }

  struct Response {
    var status: Int = 200
    var headers: [String: String] = [:]
    var body: Data = Data()
    var stream: ((@escaping (Data) -> Void, @escaping () -> Void) -> Void)?

    static func json(_ obj: Any, status: Int = 200) -> Response {
      var r = Response()
      r.status = status
      r.headers["Content-Type"] = "application/json; charset=utf-8"
      r.body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
      return r
    }

    static func text(_ s: String, status: Int = 200) -> Response {
      var r = Response()
      r.status = status
      r.headers["Content-Type"] = "text/plain; charset=utf-8"
      r.body = Data(s.utf8)
      return r
    }
  }

  private var listener: NWListener?
  private let queue = DispatchQueue(label: "devin.http", qos: .userInitiated)
  // 处理与网络读写分离：慢请求（chat 轮询）不能堵住 /v1/models
  private let worker = DispatchQueue(label: "devin.http.work", qos: .userInitiated, attributes: .concurrent)
  private let handler: (Request) -> Response
  private(set) var port: UInt16 = 0
  var onState: ((Bool) -> Void)?

  init(handler: @escaping (Request) -> Response) {
    self.handler = handler
  }

  func start(port: UInt16, loopbackOnly: Bool = true) throws {
    stop()
    let params = NWParameters.tcp
    params.allowLocalEndpointReuse = true
    if loopbackOnly {
      params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .init(rawValue: port)!)
    }
    let l = try NWListener(using: params)
    l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
    l.stateUpdateHandler = { [weak self] st in
      switch st {
      case .ready: self?.onState?(true)
      case .failed(let e):
        NSLog("[Devin] listener failed: \(e)")
        self?.onState?(false)
      default: break
      }
    }
    l.start(queue: queue)
    listener = l
    self.port = port
  }

  func stop() {
    listener?.cancel()
    listener = nil
  }

  // MARK: 连接

  private final class ConnState {
    var buffer = Data()
    var continued = false
    var busy = false
  }

  private var states: [ObjectIdentifier: ConnState] = [:]

  private func accept(_ conn: NWConnection) {
    conn.start(queue: queue)
    states[ObjectIdentifier(conn)] = ConnState()
    pump(conn)
  }

  private func pump(_ conn: NWConnection) {
    guard let st = states[ObjectIdentifier(conn)], !st.busy else { return }
    if let parsed = Self.parse(st.buffer) {
      st.busy = true
      st.buffer = parsed.rest
      handle(conn, parsed.request)
      return
    }
    // 客户端在等 100 Continue 时不会发 body，先回一个再继续收
    if !st.continued, Self.needsContinue(st.buffer) {
      st.continued = true
      conn.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                completion: .contentProcessed { _ in })
    }
    conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] chunk, _, done, err in
      guard let self, let st = self.states[ObjectIdentifier(conn)] else { return }
      if err != nil { self.close(conn); return }
      if let chunk { st.buffer.append(chunk) }
      if done && st.buffer.isEmpty && !st.busy { self.close(conn); return }
      if st.buffer.count > (12 << 20) { self.close(conn); return }
      self.pump(conn)
    }
  }

  private func close(_ conn: NWConnection) {
    states.removeValue(forKey: ObjectIdentifier(conn))
    conn.cancel()
  }

  private func handle(_ conn: NWConnection, _ req: Request) {
    worker.async {
      let resp = self.handler(req)
      self.queue.async { self.send(conn, resp, req: req) }
    }
  }

  private static func needsContinue(_ data: Data) -> Bool {
    guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return false }
    let head = String(decoding: data[data.startIndex..<sep.lowerBound], as: UTF8.self).lowercased()
    return head.contains("expect: 100-continue")
  }

  // MARK: 解析

  private struct Parsed {
    let request: Request
    let rest: Data
  }

  private static func parse(_ data: Data) -> Parsed? {
    guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let head = String(decoding: data[data.startIndex..<sep.lowerBound], as: UTF8.self)
    var lines = head.components(separatedBy: "\r\n")
    guard let first = lines.first else { return nil }
    lines.removeFirst()
    let parts = first.split(separator: " ")
    guard parts.count >= 2 else { return nil }

    var headers: [String: String] = [:]
    for line in lines {
      guard let i = line.firstIndex(of: ":") else { continue }
      let k = line[line.startIndex..<i].trimmingCharacters(in: .whitespaces).lowercased()
      let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
      headers[k] = v
    }

    let bodyStart = sep.upperBound
    var body = Data()
    var consumedEnd = bodyStart

    if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
      guard let r = decodeChunked(data, from: bodyStart) else { return nil }
      body = r.body
      consumedEnd = r.end
    } else if let cl = headers["content-length"], let n = Int(cl) {
      let available = data.distance(from: bodyStart, to: data.endIndex)
      guard available >= n else { return nil }
      consumedEnd = data.index(bodyStart, offsetBy: n)
      body = data.subdata(in: bodyStart..<consumedEnd)
    }

    var rest = Data()
    if consumedEnd < data.endIndex { rest = data.subdata(in: consumedEnd..<data.endIndex) }

    let target = String(parts[1])
    var path = target
    var query: [String: String] = [:]
    if let q = target.firstIndex(of: "?") {
      path = String(target[target.startIndex..<q])
      for pair in String(target[target.index(after: q)...]).split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1)
        if kv.count == 2 {
          query[String(kv[0]).removingPercentEncoding ?? String(kv[0])] =
            String(kv[1]).removingPercentEncoding ?? String(kv[1])
        } else if kv.count == 1 {
          query[String(kv[0])] = ""
        }
      }
    }

    let connHeader = (headers["connection"] ?? "").lowercased()
    let keepAlive = connHeader.contains("keep-alive") || (!connHeader.contains("close") && parts[0] != "HTTP/1.0")

    let req = Request(method: String(parts[0]), path: path, query: query,
                      headers: headers, body: body, keepAlive: keepAlive)
    return Parsed(request: req, rest: rest)
  }

  // chunked 请求体：<hex size>\r\n<data>\r\n ... 0\r\n\r\n
  private static func decodeChunked(_ data: Data, from start: Data.Index) -> (body: Data, end: Data.Index)? {
    var cursor = start
    var out = Data()
    while cursor < data.endIndex {
      guard let lineEnd = data.range(of: Data("\r\n".utf8), in: cursor..<data.endIndex) else { return nil }
      let line = String(decoding: data[cursor..<lineEnd.lowerBound], as: UTF8.self)
      let hex = line.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
      guard let size = Int(hex, radix: 16) else { return nil }
      cursor = lineEnd.upperBound
      if size == 0 {
        // 末尾可能有 trailer，找到空行
        if let end = data.range(of: Data("\r\n".utf8), in: cursor..<data.endIndex) {
          return (out, end.upperBound)
        }
        return (out, cursor)
      }
      let need = data.distance(from: cursor, to: data.endIndex)
      guard need >= size + 2 else { return nil }
      let chunkEnd = data.index(cursor, offsetBy: size)
      out.append(data.subdata(in: cursor..<chunkEnd))
      cursor = data.index(chunkEnd, offsetBy: 2)  // 跳过 \r\n
    }
    return nil
  }

  // MARK: 发送

  private func send(_ conn: NWConnection, _ resp: Response, req: Request) {
    var head = "HTTP/1.1 \(resp.status) \(Self.reason(resp.status))\r\n"
    var headers = resp.headers
    headers["Access-Control-Allow-Origin"] = "*"
    headers["Access-Control-Allow-Headers"] = "*"
    headers["Access-Control-Allow-Methods"] = "GET, POST, HEAD, OPTIONS"
    headers["Connection"] = req.keepAlive ? "keep-alive" : "close"

    if let stream = resp.stream {
      headers["Content-Type"] = headers["Content-Type"] ?? "text/event-stream; charset=utf-8"
      headers["Cache-Control"] = "no-cache"
      headers["Transfer-Encoding"] = "chunked"
      for (k, v) in headers { head += "\(k): \(v)\r\n" }
      head += "\r\n"
      conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
      stream({ chunk in
        guard !chunk.isEmpty else { return }
        var out = Data("\(String(chunk.count, radix: 16))\r\n".utf8)
        out.append(chunk)
        out.append(Data("\r\n".utf8))
        conn.send(content: out, completion: .contentProcessed { _ in })
      }, { [weak self] in
        conn.send(content: Data("0\r\n\r\n".utf8), isComplete: true,
                  completion: .contentProcessed { _ in
          self?.states[ObjectIdentifier(conn)]?.busy = false
          conn.cancel()
          self?.states.removeValue(forKey: ObjectIdentifier(conn))
        })
      })
      return
    }

    headers["Content-Length"] = "\(resp.body.count)"
    for (k, v) in headers { head += "\(k): \(v)\r\n" }
    head += "\r\n"
    var out = Data(head.utf8)
    if req.method != "HEAD" { out.append(resp.body) }

    conn.send(content: out, isComplete: !req.keepAlive, completion: .contentProcessed { [weak self] _ in
      guard let self, let st = self.states[ObjectIdentifier(conn)] else { return }
      st.busy = false
      if req.keepAlive {
        // 同一连接上可能还有下一个请求
        self.pump(conn)
      } else {
        self.close(conn)
      }
    })
  }

  private static func reason(_ code: Int) -> String {
    switch code {
    case 200: return "OK"
    case 201: return "Created"
    case 204: return "No Content"
    case 400: return "Bad Request"
    case 401: return "Unauthorized"
    case 403: return "Forbidden"
    case 404: return "Not Found"
    case 405: return "Method Not Allowed"
    case 429: return "Too Many Requests"
    case 500: return "Internal Server Error"
    case 502: return "Bad Gateway"
    case 504: return "Gateway Timeout"
    default: return "OK"
    }
  }
}
