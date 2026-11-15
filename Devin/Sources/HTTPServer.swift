import Foundation
import Network

// 极简 HTTP/1.1 服务器：只跑在 127.0.0.1，给本机客户端当 OpenAI 兼容端点用。
// 支持 Content-Length 请求体、chunked 流式响应、CORS 预检。

final class HTTPServer {
  struct Request {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    var json: [String: Any] {
      (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
    }

    func header(_ name: String) -> String? {
      headers[name.lowercased()]
    }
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

  private func accept(_ conn: NWConnection) {
    conn.start(queue: queue)
    read(conn, buffer: Data())
  }

  private func read(_ conn: NWConnection, buffer: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] chunk, _, done, err in
      guard let self else { return }
      if err != nil || done {
        conn.cancel(); return
      }
      var buf = buffer
      if let chunk { buf.append(chunk) }
      if let request = Self.parse(buf) {
        let resp = self.handler(request)
        self.send(conn, resp)
      } else if buf.count > 8 << 20 {
        conn.cancel()
      } else {
        self.read(conn, buffer: buf)
      }
    }
  }

  // 只解析完整请求；不完整返回 nil 继续读
  private static func parse(_ data: Data) -> Request? {
    guard let sep = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
    let head = String(decoding: data[data.startIndex..<sep.lowerBound], as: UTF8.self)
    let lines = head.components(separatedBy: "\r\n")
    guard let first = lines.first else { return nil }
    let parts = first.split(separator: " ")
    guard parts.count >= 2 else { return nil }

    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let i = line.firstIndex(of: ":") else { continue }
      let k = line[line.startIndex..<i].trimmingCharacters(in: .whitespaces).lowercased()
      let v = line[line.index(after: i)...].trimmingCharacters(in: .whitespaces)
      headers[k] = v
    }

    let bodyStart = sep.upperBound
    let available = data.distance(from: bodyStart, to: data.endIndex)
    var body = Data()
    if let cl = headers["content-length"], let n = Int(cl) {
      guard available >= n else { return nil }
      body = data.subdata(in: bodyStart..<data.index(bodyStart, offsetBy: n))
    }

    let target = String(parts[1])
    var path = target
    var query: [String: String] = [:]
    if let q = target.firstIndex(of: "?") {
      path = String(target[target.startIndex..<q])
      let qs = String(target[target.index(after: q)...])
      for pair in qs.split(separator: "&") {
        let kv = pair.split(separator: "=", maxSplits: 1)
        if kv.count == 2 {
          query[String(kv[0]).removingPercentEncoding ?? String(kv[0])] =
            String(kv[1]).removingPercentEncoding ?? String(kv[1])
        } else if kv.count == 1 {
          query[String(kv[0])] = ""
        }
      }
    }
    return Request(method: String(parts[0]), path: path, query: query, headers: headers, body: body)
  }

  private func send(_ conn: NWConnection, _ resp: Response) {
    var head = "HTTP/1.1 \(resp.status) \(Self.reason(resp.status))\r\n"
    var headers = resp.headers
    headers["Access-Control-Allow-Origin"] = "*"
    headers["Access-Control-Allow-Headers"] = "*"
    headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
    headers["Connection"] = "close"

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
      }, {
        conn.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in conn.cancel() })
      })
      return
    }

    headers["Content-Length"] = "\(resp.body.count)"
    for (k, v) in headers { head += "\(k): \(v)\r\n" }
    head += "\r\n"
    var out = Data(head.utf8)
    out.append(resp.body)
    conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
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
