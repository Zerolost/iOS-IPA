import Foundation

// 个人账号通道：登录 / 发送 / 公开频道读取。全部走 TDLib，含防封措施。
@MainActor
final class MTProtoAccount: ObservableObject {
  enum AuthStage: String {
    case idle, waitParams, waitPhone, waitCode, waitPassword, ready, closed, error
  }

  @Published private(set) var stage: AuthStage = .idle
  @Published private(set) var connection: String = "未连接"
  @Published private(set) var me: String = ""
  @Published private(set) var lastError: String = ""
  @Published private(set) var codeHint: String = ""

  private var client: TDLibClient?
  private var config: MTProtoConfig = MTProtoConfig()
  private var workDir: URL
  private var pendingPhone: String = ""

  init() {
    workDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("tdlib", isDirectory: true)
    try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
  }

  var isReady: Bool { stage == .ready }

  // MARK: - 生命周期

  func start(_ cfg: MTProtoConfig) {
    config = cfg
    guard cfg.enabled, !cfg.apiId.isEmpty, !cfg.apiHash.isEmpty else {
      stage = .idle
      return
    }
    if client == nil {
      let c: TDLibClient = TDLibClient()
      c.onAuth = { [weak self] state in
        Task { @MainActor in self?.handleAuth(state) }
      }
      c.onConnection = { [weak self] state in
        Task { @MainActor in self?.connection = state }
      }
      c.onUpdate = { [weak self] value in
        Task { @MainActor in self?.handleUpdate(value) }
      }
      client = c
      c.start()
    }
  }

  func stop() {
    client?.stop()
    client = nil
    stage = .idle
    me = ""
  }

  private func handleAuth(_ state: String) {
    switch state {
    case "authorizationStateWaitTdlibParameters":
      stage = .waitParams
      sendParams()
    case "authorizationStateWaitPhoneNumber":
      stage = .waitPhone
      if !pendingPhone.isEmpty {
        let phone: String = pendingPhone
        pendingPhone = ""
        submitPhone(phone)
      }
    case "authorizationStateWaitCode":
      stage = .waitCode
      codeHint = "验证码已发送到 Telegram 或短信"
    case "authorizationStateWaitPassword":
      stage = .waitPassword
      codeHint = "该账号开启了两步验证，请输入密码"
    case "authorizationStateReady":
      stage = .ready
      codeHint = ""
      requestMe()
    case "authorizationStateClosed":
      stage = .closed
      me = ""
    default:
      break
    }
  }

  private func sendParams() {
    let dbPath: String = workDir.appendingPathComponent("db").path
    let filesPath: String = workDir.appendingPathComponent("files").path
    let key: String = KeychainStore.get("tdlibDatabaseKey") ?? Self.newDatabaseKey()
    if KeychainStore.get("tdlibDatabaseKey") == nil {
      KeychainStore.set(key, account: "tdlibDatabaseKey")
    }

    var params: [String: JSONValue] = [
      "@type": .string("setTdlibParameters"),
      "api_id": .int(Int64(config.apiId.trimmingCharacters(in: .whitespaces)) ?? 0),
      "api_hash": .string(config.apiHash.trimmingCharacters(in: .whitespaces)),
      "database_directory": .string(dbPath),
      "files_directory": .string(filesPath),
      "database_encryption_key": .string(key),
      "use_message_database": .bool(true),
      "use_secret_chats": .bool(false),
      "use_file_database": .bool(true),
      "use_chat_info_database": .bool(true),
      "system_language_code": .string("zh-hans"),
      "device_model": .string("iPhone"),
      "system_version": .string("iOS 26"),
      "application_version": .string("1.0.0"),
      "enable_storage_optimizer": .bool(true),
      "ignore_file_names": .bool(false)
    ]
    if config.proxyEnabled, !config.proxyServer.isEmpty {
      params["proxy"] = .object(proxyObject())
    }
    client?.send(params)
  }

  private func proxyObject() -> [String: JSONValue] {
    let type: String = config.proxyType
    var obj: [String: JSONValue] = [
      "@type": .string("proxy"),
      "server": .string(config.proxyServer),
      "port": .int(Int64(config.proxyPort)),
      "enable": .bool(true)
    ]
    switch type {
    case "mtproto":
      obj["type"] = .object([
        "@type": .string("proxyTypeMtproto"),
        "secret": .string(config.proxySecret)
      ])
    case "http":
      obj["type"] = .object([
        "@type": .string("proxyTypeHttp"),
        "username": .string(""),
        "password": .string(""),
        "http_only": .bool(false)
      ])
    default:
      obj["type"] = .object([
        "@type": .string("proxyTypeSocks5"),
        "username": .string(""),
        "password": .string("")
      ])
    }
    return obj
  }

  static func newDatabaseKey() -> String {
    var bytes: [UInt8] = (0..<32).map { _ in UInt8.random(in: 0...255) }
    let hex: String = bytes.map { String(format: "%02x", $0) }.joined()
    bytes = []
    return hex
  }

  // MARK: - 登录交互

  func login(phone: String) {
    pendingPhone = phone
    if stage == .waitPhone {
      submitPhone(phone)
    } else if stage == .idle || stage == .closed {
      start(config)
    }
  }

  private func submitPhone(_ phone: String) {
    client?.send([
      "@type": .string("setAuthenticationPhoneNumber"),
      "phone_number": .string(phone),
      "settings": .object([
        "@type": .string("phoneNumberAuthenticationSettings"),
        "allow_flash_call": .bool(false),
        "is_current_phone_number": .bool(true),
        "allow_sms_retriever_api": .bool(false)
      ])
    ])
  }

  func submitCode(_ code: String) {
    client?.send([
      "@type": .string("checkAuthenticationCode"),
      "code": .string(code.trimmingCharacters(in: .whitespaces))
    ])
  }

  func submitPassword(_ password: String) {
    client?.send([
      "@type": .string("checkAuthenticationPassword"),
      "password": .string(password)
    ])
  }

  // 论坛话题列表：TDLib getForumTopics，Bot API 没有对应能力
  func forumTopics(chatId: Int64, limit: Int = 100) async -> [(id: Int64, name: String)] {
    guard let client, isReady else { return [] }
    var out: [(Int64, String)] = []
    var offset: Int64 = 0
    for _ in 0..<5 {
      let request: [String: JSONValue] = [
        "@type": .string("getForumTopics"),
        "chat_id": .int(chatId),
        "query": .string(""),
        "offset_date": .int(0),
        "offset_message_id": .int(0),
        "offset_message_thread_id": .int(offset),
        "limit": .int(Int64(limit))
      ]
      guard let resp: JSONValue = await client.call(request),
            let topics: [JSONValue] = resp.objectValue?["topics"]?.objectValue?["topics"]?.arrayValue else { break }
      if topics.isEmpty { break }
      for topic in topics {
        guard let info: [String: JSONValue] = topic.objectValue?["info"]?.objectValue else { continue }
        let tid: Int64 = info["message_thread_id"]?.intValue ?? 0
        let name: String = info["name"]?.stringValue ?? ""
        if tid > 0, !name.isEmpty { out.append((tid, name)) }
        offset = max(offset, tid)
      }
      if topics.count < limit { break }
    }
    return out
  }

  func logout() {
    client?.send(["@type": .string("logOut")])
    stage = .idle
    me = ""
  }

  // 限速队列发送：成功则回馈闸门，失败按类型退避
  private var sendQueue: [(obj: [String: JSONValue], key: String)] = []
  private var sending: Bool = false

  func queueForSend(_ obj: [String: JSONValue], gateKey: String) {
    sendQueue.append((obj, gateKey))
    drainSendQueue()
  }

  private func drainSendQueue() {
    guard !sending, !sendQueue.isEmpty, let client else { return }
    sending = true
    let item: (obj: [String: JSONValue], key: String) = sendQueue.removeFirst()
    let type: String = item.obj["@type"]?.stringValue ?? ""
    // 用临时标记记录本次发送，收到 error / update 时配对
    pendingSendKey = item.key
    client.send(item.obj)
    lastSendAt = Date()
    // 15 秒内未收到错误视为成功
    Task { @MainActor in
      try? await Task.sleep(for: .seconds(15))
      if self.pendingSendKey == item.key, Date().timeIntervalSince(self.lastSendAt) >= 14.5 {
        await AdaptiveSendGate.shared.reportSuccess(key: item.key)
        self.pendingSendKey = ""
      }
      self.sending = false
      self.drainSendQueue()
    }
    _ = type
  }

  private var lastSendAt: Date = .distantPast
  private var pendingSendKey: String = ""

  private func requestMe() {
    guard let r: JSONValue = client?.request(["@type": .string("getMe")]),
          let obj: [String: JSONValue] = r.objectValue else { return }
    let name: String = [obj["first_name"]?.stringValue, obj["last_name"]?.stringValue]
      .compactMap { $0 }.joined(separator: " ")
    let user: String = obj["username"]?.stringValue ?? ""
    me = user.isEmpty ? name : "\(name) @\(user)"
  }

  private func handleUpdate(_ value: JSONValue) {
    guard let obj: [String: JSONValue] = value.objectValue else { return }
    // 错误回包：把关键风控错误透出
    if obj["@type"]?.stringValue == "error" {
      let code: Int64 = obj["code"]?.intValue ?? 0
      let msg: String = obj["message"]?.stringValue ?? ""
      lastError = "\(msg)"
      if msg.contains("FLOOD_WAIT") || code == 429 {
        let retry: Int = Self.parseRetry(msg)
        let key: String = pendingSendKey
        pendingSendKey = ""
        Task {
          if key.isEmpty {
            await AdaptiveSendGate.shared.reportFlood(key: "mtproto", retryAfter: retry)
          } else {
            await AdaptiveSendGate.shared.reportFlood(key: key, retryAfter: retry)
          }
        }
      } else {
        let key: String = pendingSendKey
        pendingSendKey = ""
        if !key.isEmpty {
          Task { await AdaptiveSendGate.shared.reportFailure(key: key) }
        }
      }
    }
  }

  static func parseRetry(_ msg: String) -> Int {
    // "Too Many Requests: retry after 42" / "FLOOD_WAIT_42"
    if let r = msg.range(of: "FLOOD_WAIT_") {
      let tail: String = String(msg[r.upperBound...])
      let digits: String = String(tail.prefix { $0.isNumber })
      return Int(digits) ?? 30
    }
    if let r = msg.range(of: "retry after ") {
      let tail: String = String(msg[r.upperBound...])
      let digits: String = String(tail.prefix { $0.isNumber })
      return Int(digits) ?? 30
    }
    return 30
  }
}
