import Foundation

// 服务编排：本地 OpenAI 端点 → Devin 上游（网页登录态优先）。

final class ProxyService {
  static let shared = ProxyService()

  struct LogLine: Identifiable {
    let id = UUID()
    let time = Date()
    let text: String
    let failed: Bool
  }

  private(set) var running = false
  private(set) var port: UInt16 = 8788
  private var server: HTTPServer?
  private var log: [LogLine] = []
  private let logQueue = DispatchQueue(label: "devin.log")

  var onChange: (() -> Void)?

  private let kPort = "devin.port"
  private let kTimeout = "devin.timeout"
  private let kLocalToken = "devin.localToken"
  private let kRequire = "devin.requireLocalToken"
  private let kAllowLAN = "devin.allowLAN"

  var timeout: Double {
    get {
      let v = UserDefaults.standard.double(forKey: kTimeout)
      return v > 0 ? v : 900
    }
    set { UserDefaults.standard.set(newValue, forKey: kTimeout) }
  }

  // 本地访问令牌：给客户端填 API Key 用，只在本机生效，与 Devin 上游凭据无关
  var localToken: String {
    get {
      if let t = UserDefaults.standard.string(forKey: kLocalToken), !t.isEmpty { return t }
      let t = "sk-devin-" + Self.randomToken()
      UserDefaults.standard.set(t, forKey: kLocalToken)
      return t
    }
    set { UserDefaults.standard.set(newValue, forKey: kLocalToken) }
  }

  var requireLocalToken: Bool {
    get {
      if UserDefaults.standard.object(forKey: kRequire) == nil { return true }
      return UserDefaults.standard.bool(forKey: kRequire)
    }
    set { UserDefaults.standard.set(newValue, forKey: kRequire) }
  }

  private static func randomToken() -> String {
    let chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    return String((0..<32).map { _ in chars.randomElement()! })
  }

  func regenerateToken() {
    localToken = "sk-devin-" + Self.randomToken()
    DispatchQueue.main.async { self.onChange?() }
  }

  var preferredPort: UInt16 {
    get {
      let v = UserDefaults.standard.integer(forKey: kPort)
      return v > 0 ? UInt16(clamping: v) : 8788
    }
    set { UserDefaults.standard.set(Int(newValue), forKey: kPort) }
  }

  var allowLAN: Bool {
    get { UserDefaults.standard.bool(forKey: kAllowLAN) }
    set { UserDefaults.standard.set(newValue, forKey: kAllowLAN) }
  }

  var endpoint: String {
    allowLAN ? "http://\(Self.localIP()):\(port)/v1" : "http://127.0.0.1:\(port)/v1"
  }

  // Wi-Fi 地址，局域网客户端用
  static func localIP() -> String {
    var addr = "127.0.0.1"
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return addr }
    defer { freeifaddrs(ifaddr) }
    for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
      let i = p.pointee
      guard i.ifa_addr?.pointee.sa_family == UInt8(AF_INET) else { continue }
      let name = String(cString: i.ifa_name)
      guard name == "en0" else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      if getnameinfo(i.ifa_addr, socklen_t(i.ifa_addr.pointee.sa_len),
                     &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
        addr = String(cString: host)
      }
    }
    return addr
  }
  var logs: [LogLine] { logQueue.sync { log } }

  private func note(_ text: String, failed: Bool = false) {
    logQueue.sync {
      log.append(LogLine(text: text, failed: failed))
      if log.count > 200 { log.removeFirst(log.count - 200) }
    }
    DispatchQueue.main.async { self.onChange?() }
  }

  // MARK: 生命周期

  func start() {
    guard !running else { return }
    bind(preferredPort)
  }

  private func bind(_ tryPort: UInt16) {
    let s = HTTPServer { [weak self] req in
      guard let self else { return .json(["error": "gone"], status: 500) }
      return self.route(req)
    }
    s.onState = { [weak self] ok in
      guard let self else { return }
      if ok {
        self.port = tryPort
        self.running = true
        self.note("监听 \(self.endpoint)")
      } else if tryPort == self.preferredPort {
        self.note("端口 \(tryPort) 占用，换端口重试", failed: true)
        self.bind(UInt16.random(in: 18800...18899))
        return
      } else {
        self.running = false
        self.note("启动失败：无可用端口", failed: true)
      }
      DispatchQueue.main.async { self.onChange?() }
    }
    do {
      try s.start(port: tryPort, loopbackOnly: !allowLAN)
      server = s
    } catch {
      running = false
      note("启动失败：\(error.localizedDescription)", failed: true)
    }
  }

  // 自检：从 App 内直接打自己的端点，区分「服务问题」和「客户端配置问题」
  func selfTest() {
    let url = URL(string: "http://127.0.0.1:\(port)/v1/models")!
    var req = URLRequest(url: url)
    req.timeoutInterval = 8
    if requireLocalToken { req.setValue("Bearer \(localToken)", forHTTPHeaderField: "Authorization") }
    note("自检 → \(url.absoluteString)")
    URLSession.shared.dataTask(with: req) { data, resp, err in
      if let err {
        self.note("自检失败：\(err.localizedDescription)", failed: true)
        return
      }
      let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
      let body = data.map { String(decoding: $0.prefix(160), as: UTF8.self) } ?? ""
      self.note("自检 \(code) \(body)", failed: code != 200)
    }.resume()
  }

  private(set) var orgs: [DevinClient.Org] = []

  func loadOrgs() async -> [DevinClient.Org] {
    guard let c = DevinClient.current(), c.lane == .web else { return [] }
    let list = (try? await c.organizations()) ?? []
    orgs = list
    DispatchQueue.main.async { self.onChange?() }
    return list
  }

  func selectOrg(_ id: String) {
    AuthStore.shared.orgId = id
    note("切换组织 \(id)")
    DispatchQueue.main.async { self.onChange?() }
  }

  // 网页抓包记录，最多留 6 条
  private var traces: [[String: Any]] = []

  func recordTrace(_ d: [String: Any]) {
    let req = (d["req"] as? [String: Any]) ?? [:]
    let url = (req["url"] as? String) ?? ""
    guard !url.isEmpty else { return }
    let method = (req["method"] as? String) ?? "GET"
    let status = (d["status"] as? Int) ?? 0
    let headers = (req["headers"] as? [String: Any]) ?? [:]
    let hk = headers.keys.sorted().joined(separator: ",")
    let body = (req["body"] as? String) ?? ""
    let resp = (d["resp"] as? String) ?? ""

    traces.append(d)
    if traces.count > 6 { traces.removeFirst(traces.count - 6) }

    var path = url
    if let r = url.range(of: "api.devin.ai") { path = String(url[r.upperBound...]) }
    note("网页 \(method) \(path) → \(status)")
    if !hk.isEmpty { note("  头: \(hk.prefix(150))") }
    if !body.isEmpty { note("  体: \(body.prefix(160))") }
    if !resp.isEmpty { note("  返: \(resp.prefix(220))", failed: status >= 400) }
  }

  // 把网页抓到的头套到原生请求上（补 x-cog-* 等指纹头）
  private(set) var learnedHeaders: [String: String] = [:]

  func absorbHeaders() {
    var best: [String: String] = [:]
    for t in traces.reversed() {
      guard let req = t["req"] as? [String: Any],
            let h = req["headers"] as? [String: Any] else { continue }
      for (k, v) in h {
        let kk = k.lowercased()
        if kk.hasPrefix("x-cog-") || kk == "user-agent" || kk == "origin" || kk == "referer" {
          if let sv = v as? String, !sv.isEmpty { best[kk] = sv }
        }
      }
      if !best.isEmpty { break }
    }
    if !best.isEmpty {
      learnedHeaders = best
      note("已学习网页头：\(best.keys.sorted().joined(separator: ","))")
    } else {
      note("没抓到网页请求，先在网页里随便发一条消息", failed: true)
    }
  }

  // 依次尝试不同请求体，找出不报 out_of_quota 的那一种
  func probeBodies() async -> String {
    guard let c = DevinClient.current(), c.lane == .web else {
      return "需要网页登录态"
    }
    var report: [String] = []
    for v in 1...4 {
      let id = UUID().uuidString.lowercased()
      let body = DevinClient.webBody(devinID: id, prompt: "hi", variant: v)
      do {
        _ = try await c.rawPost("/sessions", body: body)
        DevinClient.variant = v
        report.append("变体 \(v)：200 ✓ 采用")
        note("探测：变体 \(v) 成功，已设为默认")
        return report.joined(separator: "\n")
      } catch let e as DevinClient.UpstreamError {
        report.append("变体 \(v)：\(e.status) \(e.message.prefix(80))")
        note("探测：变体 \(v) → \(e.status) \(e.message.prefix(60))", failed: true)
      } catch {
        report.append("变体 \(v)：\(error.localizedDescription)")
      }
      try? await Task.sleep(nanoseconds: 800_000_000)
    }
    return report.joined(separator: "\n")
  }

  func logVerify(_ result: String) {
    note("验证：\(result)", failed: !result.contains("可用"))
  }

  func stop() {
    server?.stop()
    server = nil
    running = false
    note("已停止")
    DispatchQueue.main.async { self.onChange?() }
  }

  // 网页通道缺 org 时自动补，避免「有 token 但用不了」
  private func ensureClient() async -> DevinClient? {
    guard var c = DevinClient.current() else { return nil }
    if c.lane == .web && c.org.isEmpty {
      if let org = try? await c.discoverOrg(), !org.isEmpty {
        AuthStore.shared.orgId = org
        note("自动发现 org \(org.prefix(8))")
        c = DevinClient(lane: .web, token: c.token, org: org)
      }
    }
    return c
  }

  func verify() async -> String {
    guard let c = await ensureClient() else {
      return "未登录：点「登录 devin.ai」登录，或填官方 API Key"
    }
    do {
      _ = try await c.verify()
      let lane = c.lane == .web ? "网页登录态" : "API Key"
      return "\(lane)可用" + (c.lane == .web ? " · org \(c.org.prefix(8))" : "")
    } catch let e as DevinClient.UpstreamError {
      switch e.status {
      case 401, 403:
        return "凭据无效（HTTP \(e.status)）：\(e.message)"
      case 404:
        return "端点不存在（404），可能是账号或区域差异"
      case 405:
        return "请求方法不被允许（405）"
      default:
        return "验证失败 HTTP \(e.status)：\(e.message)"
      }
    } catch {
      return "验证失败：\(error.localizedDescription)"
    }
  }

  // MARK: 路由

  private func route(_ req: HTTPServer.Request) -> HTTPServer.Response {
    if req.method == "OPTIONS" { return .json([:], status: 204) }
    // HEAD 当 GET 处理，只是不返回 body
    let method = req.method == "HEAD" ? "GET" : req.method

    let path = req.path.hasSuffix("/") && req.path.count > 1 ? String(req.path.dropLast()) : req.path
    let isModels = path == "/v1/models" || path == "/models"
    if !isModels { note("\(req.method) \(path)") }

    if path == "/health" {
      let c = DevinClient.current()
      return .json(["ok": c != nil, "service": "devin2api", "lane": c?.lane == .web ? "web" : "none"])
    }

    if requireLocalToken && !isModels {
      let auth = req.header("authorization") ?? ""
      let given = auth.lowercased().hasPrefix("bearer ") ? String(auth.dropFirst(7)) : auth
      let alt = req.header("x-api-key") ?? ""
      if given != localToken && alt != localToken {
        return .json(["error": ["message": "本地 API Key 不正确，请使用 App 首页显示的 sk-devin-… 密钥", "type": "invalid_api_key"]], status: 401)
      }
    }

    switch (method, path) {
    case ("GET", "/"), ("GET", "/health"):
      let c = DevinClient.current()
      return .json([
        "ok": c != nil,
        "service": "devin2api",
        "endpoint": endpoint,
        "lane": c?.lane == .web ? "web-session" : (c?.lane == .apiKey ? "api-key" : "none"),
        "model": OpenAIBridge.modelID,
      ])
    case ("GET", "/v1/models"), ("GET", "/models"):
      note("→ /v1/models 返回 1 个模型")
      return .json(OpenAIBridge.models())
    case ("POST", "/v1/chat/completions"), ("POST", "/chat/completions"):
      return chat(req)
    case (_, let p) where p.hasPrefix("/v1/sessions/") || p.hasPrefix("/v1/tasks/"):
      let id = p.split(separator: "/").last.map(String.init) ?? ""
      return passthrough(id: id)
    default:
      return .json(["error": ["message": "not found: \(req.path)", "type": "invalid_request_error"]], status: 404)
    }
  }

  private func passthrough(id: String) -> HTTPServer.Response {
    guard AuthStore.shared.ready else {
      return .json(["error": "no credential"], status: 401)
    }
    let sem = DispatchSemaphore(value: 0)
    var payload: [String: Any] = [:]
    var code = 200
    Task {
      do {
        guard let client = await self.ensureClient() else {
          throw DevinClient.UpstreamError(status: 401, message: "未登录")
        }
        payload = try await client.detail(id)
      } catch {
        code = 502
        payload = ["error": error.localizedDescription]
      }
      sem.signal()
    }
    _ = sem.wait(timeout: .now() + 40)
    return .json(payload, status: code)
  }

  private func chat(_ req: HTTPServer.Request) -> HTTPServer.Response {
    let body = req.json
    guard let messages = body["messages"] as? [[String: Any]] else {
      return .json(["error": ["message": "messages is required", "type": "invalid_request_error"]], status: 400)
    }
    let prompt = OpenAIBridge.prompt(from: messages)
    guard !prompt.isEmpty else {
      return .json(["error": ["message": "empty prompt", "type": "invalid_request_error"]], status: 400)
    }
    let wantStream = (body["stream"] as? Bool) ?? false
    let timeout = self.timeout
    let authReady = AuthStore.shared.ready
    guard authReady else {
      return .json(["error": ["message": "未登录：先打开 App 登录 devin.ai，或填 API Key", "type": "auth_error"]], status: 401)
    }
    note("→ \(prompt.count > 60 ? String(prompt.prefix(60)) + "…" : prompt)")

    if !wantStream {
      let sem = DispatchSemaphore(value: 0)
      var result: HTTPServer.Response = .json([:], status: 500)
      Task {
        do {
          guard let client = await self.ensureClient() else {
            throw DevinClient.UpstreamError(status: 401, message: "未登录")
          }
          let id = try await client.startTask(prompt: prompt)
          self.note("session \(id.prefix(12)) 已建，轮询中")
          let done = try await client.wait(id, timeout: timeout)
          let text = DevinClient.text(done)
          let st = DevinClient.status(done)
          self.note("← \(st.isEmpty ? "unknown" : st) · \(text.count) 字", failed: text.isEmpty)
          var payload = OpenAIBridge.completion(
            text.isEmpty ? "（Devin 未返回文本，状态：\(st.isEmpty ? "未知" : st)）" : text,
            prompt: prompt, sessionID: id)
          payload["devin_session_id"] = id
          result = .json(payload)
        } catch let e as DevinClient.UpstreamError {
          let msg = DevinClient.friendly(e.message, status: e.status)
          self.note("✗ \(msg)", failed: true)
          result = .json(["error": ["message": msg, "type": "upstream_error"]], status: 502)
        } catch {
          self.note("✗ \(error.localizedDescription)", failed: true)
          result = .json(["error": ["message": error.localizedDescription, "type": "upstream_error"]], status: 502)
        }
        sem.signal()
      }
      _ = sem.wait(timeout: .now() + timeout + 30)
      return result
    }

    var resp = HTTPServer.Response()
    resp.headers["Content-Type"] = "text/event-stream; charset=utf-8"
    resp.stream = { write, finish in
      Task {
        var streamID = "chatcmpl-\(UUID().uuidString.prefix(24))"
        write(OpenAIBridge.chunk("", done: false, id: streamID))
        do {
          guard let client = await self.ensureClient() else {
            throw DevinClient.UpstreamError(status: 401, message: "未登录")
          }
          let sid = try await client.startTask(prompt: prompt)
          streamID = "chatcmpl-\(sid)"
          self.note("session \(sid.prefix(12)) 已建（流式）")
          var sent = 0
          _ = try await client.wait(sid, timeout: timeout) { s in
            let all = DevinClient.allText(s)
            if all.count > sent {
              let start = all.index(all.startIndex, offsetBy: sent)
              sent = all.count
              write(OpenAIBridge.chunk(String(all[start...]), done: false, id: streamID))
            }
          }
          let finalState = try await client.detail(sid)
          let full = DevinClient.text(finalState)
          if full.count > sent {
            let start = full.index(full.startIndex, offsetBy: sent)
            write(OpenAIBridge.chunk(String(full[start...]), done: false, id: streamID))
          }
          self.note("← 流式完成")
        } catch {
          self.note("✗ \(error.localizedDescription)", failed: true)
          write(OpenAIBridge.chunk("错误：\(error.localizedDescription)", done: false, id: streamID))
        }
        write(OpenAIBridge.chunk("", done: true, id: streamID))
        finish()
      }
    }
    return resp
  }
}
