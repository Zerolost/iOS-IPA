import Foundation

// Devin 上游。两条 lane：
//  web    —— 网页登录态（Bearer + x-cog-org-id），走 /sessions，不需要官方 API Key
//  apiKey —— 官方 v1（Bearer apk_...），走 /v1/sessions
// 两者都是「建任务 → 轮询」，差别只在路径与请求体。

enum AuthLane {
  case web, apiKey
}

final class DevinClient {
  let lane: AuthLane
  let token: String
  let org: String
  var base = URL(string: "https://api.devin.ai")!
  // 从网页抓包学到的指纹头，尽量让上游看到的是正常网页客户端
  var extraHeaders: [String: String] = [:]

  init(lane: AuthLane, token: String, org: String = "") {
    self.lane = lane
    self.token = token
    self.org = org
  }

  static func current() -> DevinClient? {
    let s = AuthStore.shared
    if s.hasWeb {
      let c = DevinClient(lane: .web, token: s.webToken, org: s.orgId)
      c.extraHeaders = ProxyService.shared.learnedHeaders
      return c
    }
    if s.hasKey { return DevinClient(lane: .apiKey, token: s.apiKey) }
    return nil
  }

  private var session: URLSession {
    let c = URLSessionConfiguration.ephemeral
    c.timeoutIntervalForRequest = 60
    c.timeoutIntervalForResource = 3600
    return URLSession(configuration: c)
  }

  private func make(_ path: String, method: String = "GET", body: [String: Any]? = nil) -> URLRequest {
    var r = URLRequest(url: base.appendingPathComponent(path))
    r.httpMethod = method
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    if lane == .web {
      r.setValue(org, forHTTPHeaderField: "x-cog-org-id")
      r.setValue("web", forHTTPHeaderField: "x-cog-client")
      r.setValue("https://app.devin.ai", forHTTPHeaderField: "Origin")
      r.setValue("https://app.devin.ai/", forHTTPHeaderField: "Referer")
      for (k, v) in extraHeaders where !k.isEmpty {
        r.setValue(v, forHTTPHeaderField: k)
      }
    }
    if let body { r.httpBody = try? JSONSerialization.data(withJSONObject: body) }
    return r
  }

  struct UpstreamError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { "上游 \(status)：\(message)" }
  }

  @discardableResult
  private func send(_ req: URLRequest) async throws -> [String: Any] {
    let (data, resp) = try await session.data(for: req)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    guard (200..<300).contains(code) else {
      let detail = (obj["detail"] as? String)
        ?? (obj["error"] as? String)
        ?? String(decoding: data.prefix(200), as: UTF8.self)
      throw UpstreamError(status: code, message: detail)
    }
    return obj
  }

  // 探活：/sessions 只允许 POST，用带 {id} 的 GET 端点判断凭据
  func verify() async throws -> [String: Any] {
    if lane == .web {
      do {
        return try await send(make("/sessions/folder"))
      } catch let e as UpstreamError where e.status == 401 || e.status == 403 {
        // 有些账号该端点不可用，退到 organizations
        return try await send(make("/organizations"))
      }
    }
    return try await send(make("/v1/sessions?limit=1"))
  }

  struct Org {
    let id: String
    let name: String
  }

  // 账号下的组织列表
  func organizations() async throws -> [Org] {
    let obj = try await send(make("/organizations"))
    let list = (obj["organizations"] as? [[String: Any]])
      ?? (obj["items"] as? [[String: Any]])
      ?? (obj["orgs"] as? [[String: Any]])
      ?? (obj.values.compactMap { $0 as? [[String: Any]] }.first)
      ?? []
    var out: [Org] = []
    for o in list {
      let id = (o["org_id"] as? String) ?? (o["id"] as? String) ?? ""
      guard !id.isEmpty else { continue }
      let name = (o["name"] as? String) ?? (o["display_name"] as? String) ?? id
      out.append(Org(id: id, name: name))
    }
    return out
  }

  // org 缺失时取第一个
  func discoverOrg() async throws -> String {
    try await organizations().first?.id ?? ""
  }

  // 把上游错误翻成人话
  static func friendly(_ message: String, status: Int) -> String {
    let m = message.lowercased()
    if m.contains("out_of_quota") || m.contains("out of quota") {
      return "Devin 组织额度不足（out_of_quota）：该组织已用完 ACU，请到 app.devin.ai 查看用量或升级订阅；若有其它组织可在首页切换"
    }
    if m.contains("billing") {
      return "Devin 计费异常：\(message)"
    }
    if status == 401 || status == 403 {
      return "凭据被拒绝（HTTP \(status)）：\(message)"
    }
    return "上游 \(status)：\(message)"
  }

  // devin_id 由客户端生成（网页版也这么做），因此创建后可立即轮询
  func startTask(prompt: String) async throws -> String {
    switch lane {
    case .web:
      let id = UUID().uuidString.lowercased()
      let body = Self.webBody(devinID: id, prompt: prompt, variant: Self.variant)
      let created = try await send(make("/sessions", method: "POST", body: body))
      return (created["devin_id"] as? String)
        ?? (created["session_id"] as? String)
        ?? id

    case .apiKey:
      let created = try await send(make("/v1/sessions", method: "POST",
                                       body: ["prompt": prompt, "idempotent": true]))
      guard let sid = created["session_id"] as? String ?? created["sessionId"] as? String else {
        throw UpstreamError(status: 502, message: "响应里没有 session_id")
      }
      return sid
    }
  }

  // 网页版创建 session 的请求体。platform 决定走「网页订阅」还是「API 计费」，
  // 缺 platform 会被判成 API session → out_of_quota。
  static var variant: Int {
    get {
      if UserDefaults.standard.object(forKey: "devin.bodyVariant") == nil { return 3 }
      return UserDefaults.standard.integer(forKey: "devin.bodyVariant")
    }
    set { UserDefaults.standard.set(newValue, forKey: "devin.bodyVariant") }
  }

  static func webBody(devinID: String, prompt: String, variant v: Int) -> [String: Any] {
    var args: [String: Any] = [
      "planning_mode": "automatic",
      "planner_type": "fast",
    ]
    var body: [String: Any] = [
      "devin_id": devinID,
      "user_message": prompt,
      "snapshot_id": NSNull(),
      "username": "user",
    ]
    if v >= 1 { args["platform"] = "web" }
    if v >= 2 { body["platform_explicitly_set"] = true }
    if v >= 3 { args["devin_mode"] = "normal" }
    if v >= 4 { args["skip_planning"] = false }
    body["additional_args"] = args
    return body
  }

  // 探测用：允许任意路径与请求体
  func rawPost(_ path: String, body: [String: Any]) async throws -> [String: Any] {
    try await send(make(path, method: "POST", body: body))
  }

  func detail(_ id: String) async throws -> [String: Any] {
    switch lane {
    case .web: return try await send(make("/sessions/\(id)"))
    case .apiKey: return try await send(make("/v1/sessions/\(id)"))
    }
  }

  // 轮询到终态；onTick 供 SSE 推增量
  func wait(_ id: String, timeout: TimeInterval,
            onTick: (([String: Any]) -> Void)? = nil) async throws -> [String: Any] {
    let deadline = Date().addingTimeInterval(timeout)
    var last: [String: Any] = [:]
    while Date() < deadline {
      if Task.isCancelled { break }
      let s = try await detail(id)
      last = s
      onTick?(s)
      if Self.isTerminal(s) { return s }
      try await Task.sleep(nanoseconds: 2_500_000_000)
    }
    return last
  }

  static func status(_ s: [String: Any]) -> String {
    (s["status_enum"] as? String)
      ?? (s["statusEnum"] as? String)
      ?? (s["status"] as? String)
      ?? (s["status_detail"] as? String)
      ?? ""
  }

  static func isTerminal(_ s: [String: Any]) -> Bool {
    let st = status(s).lowercased()
    if ["finished", "blocked", "expired", "stopped", "error", "exit", "done", "completed"].contains(st) { return true }
    if let d = s["status_detail"] as? String {
      return ["finished", "waiting_for_user", "waiting_for_approval", "error"].contains(d.lowercased())
    }
    return false
  }

  // MARK: 文本抽取（不锁定单一字段名，网页版结构可能变）

  static func text(_ s: [String: Any]) -> String {
    if let t = s["latest_message"] as? String, !t.isEmpty { return t }
    for key in ["messages", "logs", "events", "items"] {
      if let arr = s[key] as? [[String: Any]] {
        let picked = arr.compactMap { m -> String? in
          guard let t = m["message"] as? String ?? m["content"] as? String,
                !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
          let type = ((m["type"] as? String) ?? (m["event"] as? String) ?? "").lowercased()
          if type.contains("user") { return nil }
          return t
        }
        if let last = picked.last { return last }
      }
    }
    if let out = s["structured_output"] as? [String: Any],
       let data = try? JSONSerialization.data(withJSONObject: out),
       let str = String(data: data, encoding: .utf8) { return str }
    return ""
  }

  static func allText(_ s: [String: Any]) -> String {
    for key in ["messages", "logs", "events"] {
      if let arr = s[key] as? [[String: Any]] {
        let parts = arr.compactMap { $0["message"] as? String ?? $0["content"] as? String }
        if !parts.isEmpty { return parts.joined(separator: "\n") }
      }
    }
    return text(s)
  }
}

// MARK: - OpenAI 兼容层

enum OpenAIBridge {
  static let modelID = "devin"

  static func models() -> [String: Any] {
    [
      "object": "list",
      "data": [[
        "id": modelID,
        "object": "model",
        "created": Int(Date().timeIntervalSince1970),
        "owned_by": "cognition",
      ]],
    ]
  }

  static func prompt(from messages: [[String: Any]]) -> String {
    var system: [String] = []
    var parts: [String] = []
    for m in messages {
      let role = (m["role"] as? String) ?? "user"
      let text = contentText(m["content"])
      guard !text.isEmpty else { continue }
      if role == "system" { system.append(text) }
      else if role == "assistant" { parts.append("[上一轮助手] \(text)") }
      else { parts.append(text) }
    }
    var out = ""
    if !system.isEmpty { out += system.joined(separator: "\n\n") + "\n\n" }
    out += parts.joined(separator: "\n\n")
    return out.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func contentText(_ content: Any?) -> String {
    if let s = content as? String { return s }
    if let arr = content as? [[String: Any]] {
      return arr.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }
        .joined(separator: "\n")
    }
    return ""
  }

  static func completion(_ text: String, prompt: String, sessionID: String) -> [String: Any] {
    [
      "id": "chatcmpl-\(sessionID)",
      "object": "chat.completion",
      "created": Int(Date().timeIntervalSince1970),
      "model": modelID,
      "choices": [[
        "index": 0,
        "message": ["role": "assistant", "content": text],
        "finish_reason": "stop",
      ]],
      "usage": [
        "prompt_tokens": max(1, prompt.count / 4),
        "completion_tokens": max(1, text.count / 4),
        "total_tokens": max(2, (prompt.count + text.count) / 4),
      ],
      "devin_session_id": sessionID,
    ]
  }

  static func chunk(_ text: String, done: Bool, id: String) -> Data {
    var delta: [String: Any] = [:]
    if !text.isEmpty { delta["content"] = text }
    let obj: [String: Any] = [
      "id": id,
      "object": "chat.completion.chunk",
      "created": Int(Date().timeIntervalSince1970),
      "model": modelID,
      "choices": [[
        "index": 0,
        "delta": done ? [:] : delta,
        "finish_reason": done ? "stop" : NSNull(),
      ]],
    ]
    let json = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    var out = Data("data: ".utf8)
    out.append(json)
    out.append(Data("\n\n".utf8))
    if done { out.append(Data("data: [DONE]\n\n".utf8)) }
    return out
  }
}
