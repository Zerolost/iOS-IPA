import Foundation
import UIKit

// 本地 MCP 服务：Streamable HTTP（/mcp）+ 旧版 SSE（/sse + /messages）
final class MCPService: ObservableObject {
  @Published private(set) var isRunning: Bool = false
  @Published private(set) var isStarting: Bool = false
  @Published var bonjour: Bool = UserDefaults.standard.bool(forKey: "mcp.bonjour")
  @Published var lastCheck: String = ""
  @Published private(set) var startedAt: Date?
  @Published private(set) var requests: Int = 0
  @Published private(set) var toolCalls: Int = 0
  @Published private(set) var sessions: Int = 0
  @Published var port: Int = 8787
  @Published var token: String
  @Published var enabled: Bool
  @Published var logs: [String] = []
  @Published var lastError: String = ""

  private weak var engine: RouterEngine?
  private weak var config: ConfigStore?
  private let server: MCPHTTPServer = MCPHTTPServer()
  private var streamSessions: [String: MCPHTTPConnection] = [:]
  private var seenSessions: [String: Date] = [:]
  private let stateLock: NSLock = NSLock()
  private let lifecycle: MCPServiceLifecycle = MCPServiceLifecycle()
  private var pendingLogs: [String] = []
  private var pendingRequests: Int = 0
  private var pendingToolCalls: Int = 0
  private var flushScheduled: Bool = false

  private static let portKey: String = "mcp.port"
  private static let enableKey: String = "mcp.enabled"
  private static let tokenKey: String = "mcpToken"

  init() {
    let savedPort: Int = UserDefaults.standard.integer(forKey: Self.portKey)
    port = savedPort == 0 ? 8787 : savedPort
    if UserDefaults.standard.object(forKey: Self.enableKey) == nil {
      enabled = true
    } else {
      enabled = UserDefaults.standard.bool(forKey: Self.enableKey)
    }
    if let saved: String = KeychainStore.get(Self.tokenKey), saved.count >= 16 {
      token = saved
    } else {
      token = Self.randomToken()
      KeychainStore.set(token, account: Self.tokenKey)
    }
    server.onLog = { [weak self] line in self?.log(line) }
    server.onState = { [weak self] state, generation in
      guard let self else { return }
      DispatchQueue.main.async {
        _ = self.lifecycle.runIfCurrent(generation, cancelFallback: state == "ready") {
          switch state {
          case "ready":
            self.isRunning = true
            self.isStarting = false
            self.lastError = ""
          case "waiting":
            self.isStarting = false
            self.lastError = "监听被系统挂起：多为本地网络权限未授予，或端口被占用"
          case "failed":
            self.isStarting = false
            self.isRunning = false
          default:
            break
          }
        }
      }
    }
    server.onRequest = { [weak self] req, conn in self?.route(req, conn) }
  }

  func attach(engine: RouterEngine, config: ConfigStore) {
    self.engine = engine
    self.config = config
  }

  static func randomToken() -> String {
    var bytes: [UInt8] = Array(repeating: 0, count: 24)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    return bytes.map { String(format: "%02x", $0) }.joined()
  }

  func log(_ text: String) {
    let line: String = "\(Self.clock()) \(text)"
    stateLock.lock()
    pendingLogs.append(line)
    stateLock.unlock()
    requestFlush()
  }

  private func bumpRequest() {
    stateLock.lock()
    pendingRequests += 1
    stateLock.unlock()
    requestFlush()
  }

  private func bumpToolCall() {
    stateLock.lock()
    pendingToolCalls += 1
    stateLock.unlock()
    requestFlush()
  }

  // 400ms 合并一次发布，避免每个请求都重绘整页
  private func requestFlush() {
    stateLock.lock()
    let need: Bool = !flushScheduled
    flushScheduled = true
    stateLock.unlock()
    guard need else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
      self?.flush()
    }
  }

  private func flush() {
    stateLock.lock()
    let batch: [String] = pendingLogs
    pendingLogs.removeAll()
    let reqs: Int = pendingRequests
    pendingRequests = 0
    let calls: Int = pendingToolCalls
    pendingToolCalls = 0
    flushScheduled = false
    stateLock.unlock()

    if !batch.isEmpty {
      var list: [String] = logs
      list.insert(contentsOf: batch.reversed(), at: 0)
      if list.count > 200 { list = Array(list.prefix(200)) }
      logs = list
    }
    if reqs != 0 { requests += reqs }
    if calls != 0 { toolCalls += calls }
  }

  private static func clock() -> String {
    let f: DateFormatter = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f.string(from: Date())
  }

  // MARK: - 生命周期

  func startIfNeeded() {
    guard enabled else { return }
    start()
  }

  func start() {
    guard !isRunning else { return }
    guard port > 0 && port < 65536 else {
      lastError = "端口不合法"
      return
    }
    let generation: UInt64 = lifecycle.beginStart()
    isStarting = true
    do {
      // 默认不注册 Bonjour：广播会触发本地网络授权，未通过时监听一直 waiting；
      // 纯 TCP 用 IP 直连不需要授权。
      try server.start(port: UInt16(port), bonjour: bonjour ? "TelegramRouter-MCP" : nil, lifecycleGeneration: generation)
      startedAt = Date()
      lastError = ""
      log("服务启动 http://127.0.0.1:\(port)/mcp")
      scheduleLoopbackFallback(generation: generation)
    } catch {
      isRunning = false
      lastError = error.localizedDescription
      log("启动失败: \(error.localizedDescription)")
    }
  }

  // 全接口监听 3 秒没 ready 就退回仅 127.0.0.1，优先保证本机可用
  private func scheduleLoopbackFallback(generation: UInt64) {
    lifecycle.scheduleFallback(for: generation) { [weak self] in
      guard let self, !self.isRunning,
        let fallbackGeneration: UInt64 = self.lifecycle.beginFallback(for: generation) else { return }
      self.log("全接口未就绪，回退到 127.0.0.1")
      do {
        try self.server.start(port: UInt16(self.port), bonjour: nil, lifecycleGeneration: fallbackGeneration, loopbackOnly: true)
      } catch {
        self.isStarting = false
        self.lastError = error.localizedDescription
        self.log("回环监听失败: \(error.localizedDescription)")
      }
    }
  }

  func stop() {
    lifecycle.stop()
    server.stop()
    isRunning = false
    isStarting = false
    startedAt = nil
    log("服务已停止")
  }

  func toggle() {
    if isRunning { stop() } else { start() }
    enabled = isRunning
    UserDefaults.standard.set(enabled, forKey: Self.enableKey)
  }

  func setPort(_ value: Int) {
    guard value > 0 && value < 65536 else { return }
    port = value
    UserDefaults.standard.set(value, forKey: Self.portKey)
    if isRunning {
      stop()
      start()
    }
  }

  func setBonjour(_ value: Bool) {
    bonjour = value
    UserDefaults.standard.set(value, forKey: "mcp.bonjour")
    if isRunning || isStarting {
      stop()
      start()
    }
  }

  // App 内自检：直接从进程里打自己的 127.0.0.1
  func selfCheck() async -> String {
    guard let url = URL(string: "http://127.0.0.1:\(port)/healthz") else { return "URL 无效" }
    var req: URLRequest = URLRequest(url: url)
    req.timeoutInterval = 4
    do {
      let (data, resp) = try await URLSession.shared.data(for: req)
      let code: Int = (resp as? HTTPURLResponse)?.statusCode ?? 0
      return "HTTP \(code) · \(String(data: data, encoding: .utf8) ?? "")"
    } catch {
      return "失败: \(error.localizedDescription)"
    }
  }

  func regenerateToken() {
    token = Self.randomToken()
    KeychainStore.set(token, account: Self.tokenKey)
    log("已重置访问令牌")
  }

  func endpoints() -> [String] {
    var list: [String] = ["http://127.0.0.1:\(port)/mcp"]
    for ip in Self.localIPs() where !ip.hasPrefix("127.") {
      list.append("http://\(ip):\(port)/mcp")
    }
    return list
  }

  static func localIPs() -> [String] {
    var results: [String] = []
    var addrs: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
    defer { freeifaddrs(addrs) }
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let cur = cursor {
      let ifa: ifaddrs = cur.pointee
      if let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
        var host: [CChar] = Array(repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
          let ip: String = String(cString: host)
          if !ip.isEmpty && ip != "0.0.0.0" { results.append(ip) }
        }
      }
      cursor = ifa.ifa_next
    }
    return results
  }

  // MARK: - HTTP 路由

  private func route(_ req: MCPHTTPRequest, _ conn: MCPHTTPConnection) {
    bumpRequest()

    if req.path == "/healthz" {
      conn.sendJSON([
        "ok": true,
        "service": "telegram-router-mcp",
        "port": port,
        "uptime": startedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0,
        "tools": MCPToolRegistry.shared.tools.count,
        "sandbox": SandboxFS.shared.handleCount
      ])
      return
    }

    guard authorized(req) else {
      conn.sendJSON([
        "jsonrpc": "2.0",
        "id": NSNull(),
        "error": ["code": -32001, "message": "unauthorized: 缺少或错误的 Bearer token"]
      ], status: 401, headers: ["WWW-Authenticate": "Bearer"], closeAfter: true)
      log("拒绝未授权请求 \(req.path)")
      return
    }

    if req.path == "/" || req.path == "/index.html" {
      conn.send(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(Self.landingHTML().utf8))
      return
    }

    switch (req.method, req.path) {
    case ("POST", "/mcp"):
      handleJSON(req, conn, stream: nil)
    case ("GET", "/mcp"):
      openStream(conn, path: "/mcp")
    case ("DELETE", "/mcp"):
      conn.send(status: 204, headers: [:], body: Data())
    case ("GET", "/sse"):
      openStream(conn, path: "/sse")
    case ("POST", "/messages"):
      let sid: String = req.query["sessionId"] ?? ""
      handleJSON(req, conn, stream: streamSessions[sid]) { ok in
        conn.sendJSON(["ok": ok], status: ok ? 202 : 404)
      }
    default:
      conn.send(status: 404, headers: ["Content-Type": "application/json"], body: Data("{\"error\":\"not found\"}".utf8))
    }
  }

  private func authorized(_ req: MCPHTTPRequest) -> Bool {
    guard let key: String = req.key else { return false }
    return key == token
  }

  private func openStream(_ conn: MCPHTTPConnection, path: String) {
    let sid: String = UUID().uuidString
    stateLock.lock()
    streamSessions[sid] = conn
    seenSessions[sid] = Date()
    let count: Int = streamSessions.count
    stateLock.unlock()
    DispatchQueue.main.async { self.sessions = count }

    conn.beginSSE(headers: ["Mcp-Session-Id": sid])
    if path == "/sse" {
      conn.sendEvent(event: "endpoint", data: "/messages?sessionId=\(sid)&token=\(token)")
    } else {
      conn.sendComment("connected \(sid)")
    }
    conn.onClose = { [weak self] in
      guard let self else { return }
      self.stateLock.lock()
      self.streamSessions.removeValue(forKey: sid)
      self.seenSessions.removeValue(forKey: sid)
      let left: Int = self.streamSessions.count
      self.stateLock.unlock()
      DispatchQueue.main.async { self.sessions = left }
    }
    log("SSE 连接建立 \(path) \(sid.prefix(8))")
  }

  private func reply(_ conn: MCPHTTPConnection, _ body: [String: Any], sid: String?, stream: MCPHTTPConnection?) {
    var headers: [String: String] = ["Content-Type": "application/json; charset=utf-8"]
    if let sid { headers["Mcp-Session-Id"] = sid }
    if let stream {
      if let data = try? JSONSerialization.data(withJSONObject: body), let text = String(data: data, encoding: .utf8) {
        stream.sendEvent(event: "message", data: text)
      }
      return
    }
    guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes]) else {
      conn.send(status: 500, headers: [:], body: Data("{}".utf8))
      return
    }
    var h: [String: String] = ["Content-Type": "application/json; charset=utf-8"]
    if let sid { h["Mcp-Session-Id"] = sid }
    conn.send(status: 200, headers: h, body: data)
  }

  private func handleJSON(_ req: MCPHTTPRequest, _ conn: MCPHTTPConnection, stream: MCPHTTPConnection?, done: ((Bool) -> Void)? = nil) {
    guard let obj: Any = try? JSONSerialization.jsonObject(with: req.body) else {
      conn.sendJSON([
        "jsonrpc": "2.0", "id": NSNull(),
        "error": ["code": -32700, "message": "parse error"]
      ], status: 400, closeAfter: true)
      return
    }
    var sid: String? = req.header("mcp-session-id")
    if sid == nil, let s = stream {
      stateLock.lock()
      sid = streamSessions.first(where: { $0.value === s })?.key
      stateLock.unlock()
    }

    if let batch = obj as? [[String: Any]] {
      Task {
        var out: [[String: Any]] = []
        for item in batch {
          if let resp = await self.dispatch(item, sessionId: &sid) { out.append(resp) }
        }
        if out.isEmpty {
          done?(true)
          if stream == nil { conn.send(status: 202, headers: [:], body: Data()) }
        } else {
          done?(true)
          if let stream, let data = try? JSONSerialization.data(withJSONObject: out), let text = String(data: data, encoding: .utf8) {
            stream.sendEvent(event: "message", data: text)
          } else {
            self.reply(conn, ["batch": out], sid: sid, stream: nil)
          }
        }
      }
      return
    }

    guard let msg = obj as? [String: Any] else {
      conn.sendJSON(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "invalid request"]], status: 400, closeAfter: true)
      return
    }

    Task {
      let response: [String: Any]? = await self.dispatch(msg, sessionId: &sid)
      done?(response != nil)
      if let response {
        self.reply(conn, response, sid: sid, stream: stream)
      } else if stream == nil {
        conn.send(status: 202, headers: [:], body: Data())
      }
    }
  }

  // MARK: - JSON-RPC

  private func dispatch(_ msg: [String: Any], sessionId: inout String?) async -> [String: Any]? {
    let id: Any? = msg["id"]
    let method: String = msg["method"] as? String ?? ""
    let isNotification: Bool = id == nil || id is NSNull

    if method == "initialize" {
      let sid: String = sessionId ?? UUID().uuidString
      sessionId = sid
      stateLock.lock(); seenSessions[sid] = Date(); stateLock.unlock()
      let requested: String = (msg["params"] as? [String: Any])?["protocolVersion"] as? String ?? "2025-06-18"
      let supported: [String] = ["2025-06-18", "2025-03-26", "2024-11-05"]
      let version: String = supported.contains(requested) ? requested : "2025-06-18"
      log("initialize \(requested) -> \(version) \(sid.prefix(8))")
      return [
        "jsonrpc": "2.0",
        "id": id ?? NSNull(),
        "result": [
          "protocolVersion": version,
          "capabilities": [
            "tools": ["listChanged": false],
            "logging": [:]
          ],
          "serverInfo": [
            "name": "telegram-router-mcp",
            "title": "喜鹊路由 · 本机 MCP",
            "version": "1.0.0"
          ],
          "instructions": "本机 MCP 服务：可读写沙盒容器（worse_query 逃逸）、读取 App Group、控制静音保活、调用 Telegram 路由。所有文件类工具默认只能访问容器根路径之下。"
        ]
      ]
    }

    if isNotification {
      if method == "notifications/initialized" { log("client initialized") }
      return nil
    }

    switch method {
    case "ping":
      return ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [:]]
    case "tools/list":
      return ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": ["tools": MCPToolRegistry.shared.toolJSON]]
    case "tools/call":
      let params: [String: Any] = msg["params"] as? [String: Any] ?? [:]
      let name: String = params["name"] as? String ?? ""
      let args: [String: Any] = params["arguments"] as? [String: Any] ?? [:]
      do {
        let output: Any = try await MCPToolRegistry.shared.call(name, args: args, service: self)
        self.bumpToolCall()
        let text: String = MCPToolRegistry.pretty(output)
        return [
          "jsonrpc": "2.0",
          "id": id ?? NSNull(),
          "result": [
            "content": [["type": "text", "text": text]],
            "isError": false
          ]
        ]
      } catch {
        return [
          "jsonrpc": "2.0",
          "id": id ?? NSNull(),
          "result": [
            "content": [["type": "text", "text": "错误: \(error.localizedDescription)"]],
            "isError": true
          ]
        ]
      }
    case "resources/list":
      return ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": ["resources": []]]
    case "prompts/list":
      return ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": ["prompts": []]]
    case "logging/setLevel":
      return ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": [:]]
    case "completion/complete":
      return ["jsonrpc": "2.0", "id": id ?? NSNull(), "result": ["completion": ["values": [], "total": 0, "hasMore": false]]]
    default:
      return [
        "jsonrpc": "2.0",
        "id": id ?? NSNull(),
        "error": ["code": -32601, "message": "Method not found: \(method)"]
      ]
    }
  }

  // MARK: - 供工具使用

  func engineRef() -> RouterEngine? { engine }
  func configRef() -> ConfigStore? { config }

  static func landingHTML() -> String {
    return """
    <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
    <title>喜鹊路由 MCP</title><style>
    body{font:15px -apple-system,sans-serif;margin:0;padding:28px;background:#0b0d12;color:#e8ecf4}
    .card{background:rgba(255,255,255,.06);border:1px solid rgba(255,255,255,.12);border-radius:20px;padding:18px;margin-bottom:14px}
    code{background:rgba(255,255,255,.08);padding:2px 6px;border-radius:6px}
    h1{font-size:20px;margin:0 0 6px}p{color:#9aa4b8;margin:6px 0}
    </style></head><body>
    <div class="card"><h1>喜鹊路由 · 本机 MCP</h1>
    <p>端点 <code>/mcp</code>（Streamable HTTP）、<code>/sse</code>（旧版 SSE）、<code>/healthz</code></p>
    <p>请求需带 <code>Authorization: Bearer &lt;token&gt;</code>，令牌在 App 的「MCP」页。</p></div>
    </body></html>
    """
  }
}
