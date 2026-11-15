import Foundation
import Security
import Combine

// 凭据只进 Keychain；配置在锁屏后仍需可读
enum KeychainStore {
  private static let service: String = "com.minis.telegramrouter"

  static func set(_ value: String, account: String) {
    guard let data: Data = value.data(using: .utf8) else { return }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
    ]
    SecItemDelete(query as CFDictionary)
    var attrs: [String: Any] = query
    attrs[kSecValueData as String] = data
    SecItemAdd(attrs as CFDictionary, nil)
  }

  static func get(_ account: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: kCFBooleanTrue as Any,
      kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
          let data: Data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }
}

@MainActor
final class ConfigStore: ObservableObject {
  @Published var config: RouterConfig = .empty {
    didSet { scheduleSave() }
  }
  @Published private(set) var isLoaded: Bool = false

  private let fileURL: URL
  private var saveTask: Task<Void, Never>?

  init() {
    let dir: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    fileURL = dir.appendingPathComponent("router-config.json")
    Task { await load() }
  }

  private func load() async {
    guard let data: Data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]) else {
      var initial: RouterConfig = .empty
      initial.botToken = KeychainStore.get("botToken") ?? ""
      initial.ai.apiKey = KeychainStore.get("aiKey") ?? ""
      config = initial
      isLoaded = true
      return
    }
    do {
      var decoded: RouterConfig = try JSONDecoder().decode(RouterConfig.self, from: data)
      decoded.botToken = KeychainStore.get("botToken") ?? decoded.botToken
      decoded.ai.apiKey = KeychainStore.get("aiKey") ?? decoded.ai.apiKey
      config = decoded
    } catch {
      config = .empty
    }
    isLoaded = true
  }

  private func scheduleSave() {
    saveTask?.cancel()
    saveTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(400))
      guard let self, !Task.isCancelled else { return }
      self.saveNow()
    }
  }

  func saveNow() {
    guard isLoaded else { return }
    var persist: RouterConfig = config
    KeychainStore.set(config.botToken, account: "botToken")
    KeychainStore.set(config.ai.apiKey, account: "aiKey")
    persist.botToken = ""
    persist.ai.apiKey = ""
    let target: URL = fileURL
    // 编码与写盘挪到后台，避免打字/滚动时卡主线程
    Task.detached(priority: .utility) {
      let encoder: JSONEncoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      guard let data: Data = try? encoder.encode(persist) else { return }
      do {
        try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      } catch {
        try? data.write(to: target, options: .atomic)
      }
    }
  }

  func exportConfig() -> URL? {
    saveNow()
    var out: RouterConfig = config
    out.botToken = ""
    out.ai.apiKey = ""
    let encoder: JSONEncoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let data: Data = try? encoder.encode(out) else { return nil }
    let url: URL = FileManager.default.temporaryDirectory.appendingPathComponent("telegramrouter-config.json")
    try? data.write(to: url, options: .atomic)
    return url
  }

  func importConfig(from data: Data) -> Bool {
    guard var decoded: RouterConfig = try? JSONDecoder().decode(RouterConfig.self, from: data) else { return false }
    decoded.botToken = config.botToken
    decoded.ai.apiKey = config.ai.apiKey
    config = decoded
    saveNow()
    return true
  }
}
