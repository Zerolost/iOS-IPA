import Foundation

// TDLib C 接口绑定（td_json_client.h）
@_silgen_name("td_json_client_create")
private func td_json_client_create() -> UnsafeMutableRawPointer?

@_silgen_name("td_json_client_send")
private func td_json_client_send(_ client: UnsafeMutableRawPointer?, _ request: UnsafePointer<CChar>?)

@_silgen_name("td_json_client_receive")
private func td_json_client_receive(_ client: UnsafeMutableRawPointer?, _ timeout: Double) -> UnsafePointer<CChar>?

@_silgen_name("td_json_client_execute")
private func td_json_client_execute(_ client: UnsafeMutableRawPointer?, _ request: UnsafePointer<CChar>?) -> UnsafePointer<CChar>?

@_silgen_name("td_json_client_destroy")
private func td_json_client_destroy(_ client: UnsafeMutableRawPointer?)

@_silgen_name("td_set_log_message_callback")
private func td_set_log_message_callback(_ maxVerbosity: Int32, _ callback: (@convention(c) (Int32, UnsafePointer<CChar>?) -> Void)?)

/// TDLib 底层通道：一个 client + 一个接收循环
final class TDLibClient: @unchecked Sendable {
  private let client: UnsafeMutableRawPointer?
  private var running: Bool = false
  private let queue: DispatchQueue = DispatchQueue(label: "tgrouter.tdlib.receive", qos: .utility)
  private let logLock: NSLock = NSLock()

  var onUpdate: ((JSONValue) -> Void)?
  var onAuth: ((String) -> Void)?
  var onConnection: ((String) -> Void)?

  init() {
    client = td_json_client_create()
    // 静音日志（tgfile 同款做法）
    td_set_log_message_callback(0) { _, _ in }
    send(["@type": .string("setLogVerbosityLevel"), "new_verbosity_level": .int(0)])
  }

  deinit {
    running = false
    if let client { td_json_client_destroy(client) }
  }

  func send(_ object: [String: JSONValue]) {
    guard let client, let data = try? JSONEncoder().encode(JSONValue.object(object)),
          let json = String(data: data, encoding: .utf8) else { return }
    json.withCString { ptr in td_json_client_send(client, ptr) }
  }

  func sendRaw(_ json: String) {
    guard let client else { return }
    json.withCString { ptr in td_json_client_send(client, ptr) }
  }

  func request(_ object: [String: JSONValue]) -> JSONValue? {
    guard let client, let data = try? JSONEncoder().encode(JSONValue.object(object)),
          let json = String(data: data, encoding: .utf8) else { return nil }
    let result: String? = json.withCString { ptr -> String? in
      guard let out = td_json_client_execute(client, ptr) else { return nil }
      return String(cString: out)
    }
    guard let result, let d = result.data(using: .utf8) else { return nil }
    return try? JSONDecoder().decode(JSONValue.self, from: d)
  }

  func start() {
    guard !running, client != nil else { return }
    running = true
    queue.async { [weak self] in
      while let self, self.running {
        let raw: String? = {
          guard let out = td_json_client_receive(self.client, 1.0) else { return nil }
          return String(cString: out)
        }()
        guard let raw, let data = raw.data(using: .utf8),
              let value: JSONValue = try? JSONDecoder().decode(JSONValue.self, from: data),
              let obj: [String: JSONValue] = value.objectValue else { continue }
        let type: String = obj["@type"]?.stringValue ?? ""
        switch type {
        case "updateAuthorizationState":
          let state: String = obj["authorization_state"]?.objectValue?["@type"]?.stringValue ?? ""
          self.onAuth?(state)
        case "updateConnectionState":
          let state: String = obj["state"]?.objectValue?["@type"]?.stringValue ?? ""
          self.onConnection?(state)
        default:
          break
        }
        self.onUpdate?(value)
      }
    }
  }

  func stop() {
    running = false
  }
}
