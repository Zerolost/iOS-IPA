import Foundation
import Network

// CI 冒烟：编译并跑真实 HTTP/1.1，验证连接对象不会被提前释放
@main
struct MCPHTTPHarness {
  static func main() async {
    guard let port: UInt16 = UInt16(ProcessInfo.processInfo.environment["MCP_TEST_PORT"] ?? "18787") else {
      print("FAIL: bad port"); exit(1)
    }
    let server: MCPHTTPServer = MCPHTTPServer()
    server.onRequest = { req, conn in
      conn.sendJSON([
        "ok": true,
        "method": req.method,
        "path": req.path,
        "body_bytes": req.body.count,
        "query": req.query
      ])
    }
    do {
      try server.start(port: port, bonjour: nil)
    } catch {
      print("FAIL start: \(error.localizedDescription)")
      exit(1)
    }
    try? await Task.sleep(nanoseconds: 1_500_000_000)

    guard let base: URL = URL(string: "http://127.0.0.1:\(port)") else { exit(1) }

    var get: URLRequest = URLRequest(url: base.appendingPathComponent("healthz"))
    get.timeoutInterval = 5
    do {
      let (data, resp) = try await URLSession.shared.data(for: get)
      let code: Int = (resp as? HTTPURLResponse)?.statusCode ?? 0
      let text: String = String(data: data, encoding: .utf8) ?? ""
      print("GET  -> \(code) \(text)")
      guard code == 200, text.contains("\"ok\"") else { print("FAIL GET"); exit(1) }
    } catch {
      print("FAIL GET: \(error.localizedDescription)")
      exit(1)
    }

    var post: URLRequest = URLRequest(url: base.appendingPathComponent("mcp"))
    post.httpMethod = "POST"
    post.setValue("application/json", forHTTPHeaderField: "Content-Type")
    post.httpBody = Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8)
    post.timeoutInterval = 5
    do {
      let (data, resp) = try await URLSession.shared.data(for: post)
      let code: Int = (resp as? HTTPURLResponse)?.statusCode ?? 0
      let text: String = String(data: data, encoding: .utf8) ?? ""
      print("POST -> \(code) \(text)")
      guard code == 200, text.contains("body_bytes"), text.contains("40") else { print("FAIL POST"); exit(1) }
    } catch {
      print("FAIL POST: \(error.localizedDescription)")
      exit(1)
    }

    server.stop()
    print("PASS")
  }
}
