import Foundation

struct RepoStore: Codable, Identifiable, Hashable {
  var id: String = UUID().uuidString
  var name: String
  var owner: String
  var repo: String
  var branch: String = "main"
  var basePath: String = ""
  var enabled: Bool = true

  var slug: String { "\(owner)/\(repo)" }
  var tokenAccount: String { "repo.token.\(id)" }

  var summary: [String: Any] {
    [
      "name": name,
      "repo": slug,
      "branch": branch,
      "base_path": basePath,
      "enabled": enabled
    ]
  }
}

enum RepoInput {
  static func owner(_ raw: String) -> String {
    var s: String = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for prefix in ["https://github.com/", "http://github.com/", "github.com/"] {
      if s.hasPrefix(prefix) { s = String(s.dropFirst(prefix.count)) }
    }
    s = s.trimmingCharacters(in: CharacterSet(charactersIn: "/@ "))
    if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
    return s
  }

  static func repo(_ raw: String) -> String {
    var s: String = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasSuffix(".git") { s = String(s.dropLast(4)) }
    s = s.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
    return s
  }
}

enum StoreError: LocalizedError {
  case message(String)
  var errorDescription: String? {
    switch self {
    case .message(let m): return m
    }
  }
}

final class StorageRegistry: ObservableObject {
  static let shared: StorageRegistry = StorageRegistry()

  @Published private(set) var stores: [RepoStore] = []
  @Published private(set) var defaultName: String = ""

  private let lock: NSLock = NSLock()
  private static let storesKey: String = "mcp.stores"
  private static let defaultKey: String = "mcp.store.default"

  private init() {
    load()
  }

  private func load() {
    if let data = UserDefaults.standard.data(forKey: Self.storesKey),
       let list = try? JSONDecoder().decode([RepoStore].self, from: data) {
      stores = list
    }
    defaultName = UserDefaults.standard.string(forKey: Self.defaultKey) ?? (stores.first?.name ?? "")
  }

  private func persistLocked() {
    if let data = try? JSONEncoder().encode(stores) {
      UserDefaults.standard.set(data, forKey: Self.storesKey)
    }
    UserDefaults.standard.set(defaultName, forKey: Self.defaultKey)
  }

  func store(named name: String) -> RepoStore? {
    lock.lock(); defer { lock.unlock() }
    return stores.first { $0.name == name }
  }

  func active(named name: String?) throws -> RepoStore {
    lock.lock()
    let list: [RepoStore] = stores
    let def: String = defaultName
    lock.unlock()
    if let name, !name.isEmpty {
      guard let hit = list.first(where: { $0.name == name }) else {
        throw StoreError.message("找不到仓库: \(name)")
      }
      return hit
    }
    if let hit = list.first(where: { $0.name == def }) { return hit }
    if let first = list.first(where: { $0.enabled }) { return first }
    throw StoreError.message("还没有配置任何仓库")
  }

  func token(for store: RepoStore) -> String {
    KeychainStore.get(store.tokenAccount) ?? ""
  }

  @discardableResult
  func add(name: String, owner: String, repo: String, branch: String, basePath: String, token: String) throws -> RepoStore {
    let clean: String = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanOwner: String = RepoInput.owner(owner)
    let cleanRepo: String = RepoInput.repo(repo)
    guard !clean.isEmpty, !cleanOwner.isEmpty, !cleanRepo.isEmpty else {
      throw StoreError.message("name / owner / repo 不能为空")
    }
    lock.lock()
    if stores.contains(where: { $0.name == clean }) {
      lock.unlock()
      throw StoreError.message("同名仓库已存在: \(clean)")
    }
    var item: RepoStore = RepoStore(name: clean, owner: cleanOwner, repo: cleanRepo,
                                    branch: branch.isEmpty ? "main" : branch,
                                    basePath: basePath)
    item.enabled = true
    stores.append(item)
    if defaultName.isEmpty { defaultName = item.name }
    persistLocked()
    lock.unlock()
    KeychainStore.set(token, account: item.tokenAccount)
    return item
  }

  func update(name: String, newName: String? = nil, owner: String? = nil, repo: String? = nil,
              branch: String? = nil, basePath: String? = nil, token: String? = nil) throws {
    lock.lock()
    guard let idx: Int = stores.firstIndex(where: { $0.name == name }) else {
      lock.unlock()
      throw StoreError.message("找不到仓库: \(name)")
    }
    var item: RepoStore = stores[idx]
    if let newName, !newName.isEmpty, newName != item.name {
      if stores.contains(where: { $0.name == newName }) {
        lock.unlock()
        throw StoreError.message("同名仓库已存在: \(newName)")
      }
      item.name = newName
    }
    if let owner, !owner.isEmpty { item.owner = RepoInput.owner(owner) }
    if let repo, !repo.isEmpty { item.repo = RepoInput.repo(repo) }
    if let branch, !branch.isEmpty { item.branch = branch }
    if let basePath { item.basePath = basePath }
    stores[idx] = item
    if defaultName == name { defaultName = item.name }
    persistLocked()
    lock.unlock()
    if let token, !token.isEmpty { KeychainStore.set(token, account: item.tokenAccount) }
  }

  func remove(name: String) {
    lock.lock()
    guard let idx: Int = stores.firstIndex(where: { $0.name == name }) else {
      lock.unlock()
      return
    }
    let account: String = stores[idx].tokenAccount
    stores.remove(at: idx)
    if defaultName == name { defaultName = stores.first?.name ?? "" }
    persistLocked()
    lock.unlock()
    KeychainStore.set("", account: account)
  }

  func setDefault(name: String) throws {
    lock.lock()
    guard stores.contains(where: { $0.name == name }) else {
      lock.unlock()
      throw StoreError.message("找不到仓库: \(name)")
    }
    defaultName = name
    persistLocked()
    lock.unlock()
  }

  func snapshot() -> [[String: Any]] {
    lock.lock()
    let list: [RepoStore] = stores
    let def: String = defaultName
    lock.unlock()
    return list.map { s in
      var d = s.summary
      d["default"] = s.name == def
      d["has_token"] = !token(for: s).isEmpty
      return d
    }
  }
}

// GitHub Contents API：一个仓库 = 一个存储后端
final class GitHubStorage {
  static let shared: GitHubStorage = GitHubStorage()
  private let session: URLSession = URLSession(configuration: .ephemeral)

  private func joined(_ store: RepoStore, _ path: String) -> String {
    let base = store.basePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    let p = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    if base.isEmpty { return p }
    if p.isEmpty { return base }
    return "\(base)/\(p)"
  }

  private func url(_ store: RepoStore, path: String) throws -> URL {
    let encoded = joined(store, path)
      .split(separator: "/", omittingEmptySubsequences: true)
      .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
      .joined(separator: "/")
    var comps = URLComponents(string: "https://api.github.com/repos/\(store.owner)/\(store.repo)/contents/\(encoded)")
    if !store.branch.isEmpty {
      comps?.queryItems = [URLQueryItem(name: "ref", value: store.branch)]
    }
    guard let u = comps?.url else { throw StoreError.message("仓库地址无效") }
    return u
  }

  private func req(_ store: RepoStore, method: String, url: URL, body: [String: Any]? = nil, token: String) -> URLRequest {
    var r = URLRequest(url: url)
    r.httpMethod = method
    r.timeoutInterval = 20
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    r.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
    r.setValue("TelegramRouter-MCP", forHTTPHeaderField: "User-Agent")
    if let body, method != "GET" {
      r.setValue("application/json", forHTTPHeaderField: "Content-Type")
      r.httpBody = try? JSONSerialization.data(withJSONObject: body)
    }
    return r
  }

  private func send(_ request: URLRequest) async throws -> (Any?, Int) {
    let (data, resp) = try await session.data(for: request)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    let obj = try? JSONSerialization.jsonObject(with: data)
    if code >= 400 {
      let msg = (obj as? [String: Any])?["message"] as? String ?? String(data: data, encoding: .utf8) ?? "HTTP \(code)"
      switch code {
      case 401:
        throw StoreError.message("401 token 无效或已过期，重新生成 PAT")
      case 403:
        throw StoreError.message("403 权限不足或限流：fine-grained PAT 需要 Contents: Read and write")
      case 404:
        throw StoreError.message("404 仓库不存在，或 token 没勾选该仓库（fine-grained PAT 必须包含此仓库）")
      default:
        throw StoreError.message("GitHub \(code): \(msg)")
      }
    }
    return (obj, code)
  }

  func test(_ store: RepoStore, token: String) async throws -> [String: Any] {
    guard !token.isEmpty else { throw StoreError.message("仓库 \(store.name) 没有配置 token") }
    let u = URL(string: "https://api.github.com/repos/\(store.owner)/\(store.repo)")!
    let (obj, _) = try await send(req(store, method: "GET", url: u, token: token))
    let d = obj as? [String: Any] ?? [:]
    let perms = d["permissions"] as? [String: Any] ?? [:]
    return [
      "repo": store.slug,
      "branch": store.branch,
      "private": d["private"] as? Bool ?? false,
      "default_branch": d["default_branch"] as? String ?? "",
      "can_push": perms["push"] as? Bool ?? false
    ]
  }

  func list(_ store: RepoStore, path: String, token: String) async throws -> [String: Any] {
    let (obj, _) = try await send(req(store, method: "GET", url: try url(store, path: path), token: token))
    if let arr = obj as? [[String: Any]] {
      let items: [[String: Any]] = arr.map { e in
        [
          "name": e["name"] as? String ?? "",
          "path": e["path"] as? String ?? "",
          "type": e["type"] as? String ?? "",
          "size": e["size"] as? Int ?? 0,
          "sha": e["sha"] as? String ?? ""
        ]
      }
      return ["store": store.name, "path": path, "count": items.count, "entries": items]
    }
    if let one = obj as? [String: Any] {
      return [
        "store": store.name,
        "path": one["path"] as? String ?? path,
        "count": 1,
        "entries": [[
          "name": one["name"] as? String ?? "",
          "path": one["path"] as? String ?? path,
          "type": one["type"] as? String ?? "file",
          "size": one["size"] as? Int ?? 0,
          "sha": one["sha"] as? String ?? ""
        ]]
      ]
    }
    throw StoreError.message("无法解析目录返回")
  }

  func read(_ store: RepoStore, path: String, token: String) async throws -> [String: Any] {
    let (obj, _) = try await send(req(store, method: "GET", url: try url(store, path: path), token: token))
    guard let d = obj as? [String: Any], let b64 = d["content"] as? String else {
      throw StoreError.message("路径不是文件: \(path)")
    }
    let cleaned = b64.replacingOccurrences(of: "\n", with: "")
    guard let data = Data(base64Encoded: cleaned) else {
      throw StoreError.message("base64 解码失败（文件可能超过 1MB）")
    }
    var out: [String: Any] = [
      "store": store.name,
      "path": d["path"] as? String ?? path,
      "size": data.count,
      "sha": d["sha"] as? String ?? ""
    ]
    if let text = String(data: data, encoding: .utf8) {
      out["content"] = text
      out["encoding"] = "utf8"
    } else {
      out["content"] = data.base64EncodedString()
      out["encoding"] = "base64"
    }
    return out
  }

  private func remoteSha(_ store: RepoStore, path: String, token: String) async -> String? {
    guard let u = try? url(store, path: path),
          let (obj, code) = try? await send(req(store, method: "GET", url: u, token: token)),
          code == 200,
          let d = obj as? [String: Any],
          let sha = d["sha"] as? String else { return nil }
    return sha
  }

  func write(_ store: RepoStore, path: String, data: Data, message: String, token: String) async throws -> [String: Any] {
    guard !token.isEmpty else { throw StoreError.message("仓库 \(store.name) 没有配置 token") }
    let sha = await remoteSha(store, path: path, token: token)
    var body: [String: Any] = [
      "message": message,
      "content": data.base64EncodedString()
    ]
    if !store.branch.isEmpty { body["branch"] = store.branch }
    if let sha { body["sha"] = sha }
    let (obj, _) = try await send(req(store, method: "PUT", url: try url(store, path: path), body: body, token: token))
    let commit = (obj as? [String: Any])?["commit"] as? [String: Any]
    return [
      "store": store.name,
      "path": path,
      "bytes": data.count,
      "created": sha == nil,
      "sha": ((obj as? [String: Any])?["content"] as? [String: Any])?["sha"] as? String ?? "",
      "commit": commit?["sha"] as? String ?? ""
    ]
  }

  func branches(_ store: RepoStore, token: String) async throws -> [String: Any] {
    guard !token.isEmpty else { throw StoreError.message("仓库 \(store.name) 没有配置 token") }
    var comps = URLComponents(string: "https://api.github.com/repos/\(store.owner)/\(store.repo)/branches")
    comps?.queryItems = [URLQueryItem(name: "per_page", value: "100")]
    guard let u = comps?.url else { throw StoreError.message("仓库地址无效") }
    let (obj, _) = try await send(req(store, method: "GET", url: u, token: token))
    let list: [[String: Any]] = (obj as? [[String: Any]]) ?? []
    let names: [String] = list.compactMap { $0["name"] as? String }
    return ["repo": store.slug, "count": names.count, "branches": names]
  }

  // 递归文件树 + 子串过滤，不下载 blob
  func search(_ store: RepoStore, query: String, limit: Int, token: String) async throws -> [String: Any] {
    guard !token.isEmpty else { throw StoreError.message("仓库 \(store.name) 没有配置 token") }
    guard let u = URL(string: "https://api.github.com/repos/\(store.owner)/\(store.repo)/git/trees/\(store.branch)?recursive=1") else {
      throw StoreError.message("仓库地址无效")
    }
    let (obj, _) = try await send(req(store, method: "GET", url: u, token: token))
    let tree: [[String: Any]] = ((obj as? [String: Any])?["tree"] as? [[String: Any]]) ?? []
    let needle: String = query.lowercased()
    var hits: [[String: Any]] = []
    for node in tree {
      guard hits.count < limit else { break }
      guard let path = node["path"] as? String else { continue }
      if !needle.isEmpty && !path.lowercased().contains(needle) { continue }
      hits.append([
        "path": path,
        "type": node["type"] as? String ?? "",
        "size": node["size"] as? Int ?? 0
      ])
    }
    return ["repo": store.slug, "branch": store.branch, "count": hits.count, "files": hits]
  }

  func delete(_ store: RepoStore, path: String, message: String, token: String) async throws -> [String: Any] {
    guard let sha = await remoteSha(store, path: path, token: token) else {
      throw StoreError.message("文件不存在: \(path)")
    }
    var body: [String: Any] = ["message": message, "sha": sha]
    if !store.branch.isEmpty { body["branch"] = store.branch }
    let (_, _) = try await send(req(store, method: "DELETE", url: try url(store, path: path), body: body, token: token))
    return ["store": store.name, "path": path, "deleted": true]
  }
}
