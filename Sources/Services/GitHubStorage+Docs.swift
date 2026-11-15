import Foundation

extension GitHubStorage {
  /// 读取仓库根目录的 README（大小写不敏感），找不到再退回 README.md
  func readme(_ store: RepoStore, token: String) async throws -> (path: String, text: String) {
    var candidate: String = "README.md"
    if let listing = try? await list(store, path: "", token: token),
       let entries = listing["entries"] as? [[String: Any]] {
      for entry in entries {
        let name: String = (entry["name"] as? String) ?? ""
        if name.lowercased() == "readme.md" {
          candidate = (entry["path"] as? String) ?? candidate
          break
        }
      }
    }
    let doc = try await read(store, path: candidate, token: token)
    let text: String = (doc["content"] as? String) ?? ""
    return (candidate, text)
  }
}
