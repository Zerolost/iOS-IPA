import Foundation
import UIKit
import UserNotifications

// 扩展工具：剪贴板、URL、通知、搜索、复制、磁盘、跨仓库复制、HTTP
enum MCPExtraTools {
  private static func f(_ type: String, _ desc: String, _ extra: [String: Any] = [:]) -> [String: Any] {
    var d: [String: Any] = ["type": type, "description": desc]
    for (k, v) in extra { d[k] = v }
    return d
  }

  private static func sc(_ props: [String: Any], required: [String] = []) -> [String: Any] {
    var d: [String: Any] = ["type": "object", "properties": props]
    if !required.isEmpty { d["required"] = required }
    return d
  }

  private static func str(_ args: [String: Any], _ key: String) throws -> String {
    guard let v: String = args[key] as? String, !v.isEmpty else {
      throw SandboxError(message: "缺少参数: \(key)")
    }
    return v
  }

  static func make() -> [MCPTool] {
    [
      MCPTool(info: MCPToolInfo(
        name: "clipboard", title: "剪贴板", summary: "读/写系统剪贴板文本",
        schema: sc([
          "action": f("string", "get 或 set", ["enum": ["get", "set"]]),
          "text": f("string", "set 时的内容")
        ], required: ["action"])
      ), handler: { _, args in
        let action: String = (args["action"] as? String) ?? "get"
        if action == "set" {
          let text: String = (args["text"] as? String) ?? ""
          await MainActor.run { UIPasteboard.general.string = text }
          return ["ok": true, "bytes": text.utf8.count]
        }
        let value: String = await MainActor.run { UIPasteboard.general.string ?? "" }
        return ["text": value, "length": value.count]
      }),

      MCPTool(info: MCPToolInfo(
        name: "open_url", title: "打开链接", summary: "用系统打开 URL / App scheme",
        schema: sc(["url": f("string", "https:// 或 app scheme")], required: ["url"])
      ), handler: { _, args in
        let raw: String = try str(args, "url")
        let opened: Bool = await MainActor.run {
          guard let url: URL = URL(string: raw) else { return false }
          UIApplication.shared.open(url)
          return true
        }
        return ["opened": opened, "url": raw]
      }),

      MCPTool(info: MCPToolInfo(
        name: "notify", title: "本地通知", summary: "发一条带声音的本地通知",
        schema: sc([
          "title": f("string", "标题"),
          "body": f("string", "正文")
        ], required: ["title"])
      ), handler: { _, args in
        let title: String = try str(args, "title")
        let body: String = (args["body"] as? String) ?? ""
        let center: UNUserNotificationCenter = UNUserNotificationCenter.current()
        let granted: Bool = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        guard granted else { throw SandboxError(message: "通知权限未授予") }
        let content: UNMutableNotificationContent = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request: UNNotificationRequest = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try await center.add(request)
        return ["sent": true, "title": title]
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_search", title: "搜索文件", summary: "按文件名或内容递归搜索（限容器）",
        schema: sc([
          "path": f("string", "起始目录"),
          "name": f("string", "文件名包含，忽略大小写"),
          "contains": f("string", "文件内容包含"),
          "limit": f("integer", "最多返回条数，默认 50")
        ], required: ["path"])
      ), handler: { _, args in
        try FSSearch.run(path: try str(args, "path"),
                         name: (args["name"] as? String) ?? "",
                         contains: (args["contains"] as? String) ?? "",
                         limit: min(max((args["limit"] as? Int) ?? 50, 1), 300))
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_copy", title: "复制文件", summary: "文件或目录复制/覆盖",
        schema: sc([
          "from": f("string", "源路径"),
          "to": f("string", "目标路径"),
          "overwrite": f("boolean", "已存在时覆盖，默认 false")
        ], required: ["from", "to"])
      ), handler: { _, args in
        try FSSearch.copy(from: try str(args, "from"), to: try str(args, "to"),
                          overwrite: (args["overwrite"] as? Bool) ?? false)
      }),

      MCPTool(info: MCPToolInfo(
        name: "disk_usage", title: "目录占用", summary: "按子目录统计大小，倒序",
        schema: sc([
          "path": f("string", "目录"),
          "top": f("integer", "返回前 N 项，默认 10")
        ], required: ["path"])
      ), handler: { _, args in
        try FSSearch.du(path: try str(args, "path"), top: min(max((args["top"] as? Int) ?? 10, 1), 50))
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_copy", title: "跨仓库复制", summary: "仓库之间或仓库到本地容器复制文件",
        schema: sc([
          "from_store": f("string", "源仓库别名"),
          "from_path": f("string", "源路径"),
          "to_store": f("string", "目标仓库别名；local 表示写入本地容器"),
          "to_path": f("string", "目标路径；local 时必须是绝对路径"),
          "message": f("string", "commit message")
        ], required: ["from_store", "from_path", "to_store", "to_path"])
      ), handler: { _, args in
        let fromName: String = try str(args, "from_store")
        let fromPath: String = try str(args, "from_path")
        let toName: String = try str(args, "to_store")
        let toPath: String = try str(args, "to_path")
        let message: String = (args["message"] as? String) ?? "mcp: copy \(fromPath)"
        let source: RepoStore = try StorageRegistry.shared.active(named: fromName)
        let sourceToken: String = StorageRegistry.shared.token(for: source)
        let read: [String: Any] = try await GitHubStorage.shared.read(source, path: fromPath, token: sourceToken)
        let text: String = (read["content"] as? String) ?? ""
        let encoding: String = (read["encoding"] as? String) ?? "utf8"
        let data: Data = encoding == "base64" ? (Data(base64Encoded: text) ?? Data()) : Data(text.utf8)
        if toName == "local" || toName.isEmpty {
          let target: String = SandboxFS.shared.normalize(toPath)
          try SandboxFS.shared.ensure(target)
          try data.write(to: URL(fileURLWithPath: target), options: .atomic)
          return ["ok": true, "target": target, "bytes": data.count]
        }
        let dest: RepoStore = try StorageRegistry.shared.active(named: toName)
        let destToken: String = StorageRegistry.shared.token(for: dest)
        let written: [String: Any] = try await GitHubStorage.shared.write(dest, path: toPath, data: data, message: message, token: destToken)
        return ["ok": true, "source": read["path"] ?? fromPath, "target": written]
      }),

      MCPTool(info: MCPToolInfo(
        name: "http_request", title: "HTTP 请求", summary: "通用 HTTP 调用，返回状态/头/正文",
        schema: sc([
          "url": f("string", "完整 URL"),
          "method": f("string", "GET/POST/PUT/DELETE，默认 GET"),
          "headers": f("object", "请求头对象"),
          "body": f("string", "请求体"),
          "timeout": f("integer", "超时秒数，默认 15")
        ], required: ["url"])
      ), handler: { _, args in
        try await HTTPTool.run(args)
      })
    ]
  }
}

enum FSSearch {
  static func run(path: String, name: String, contains: String, limit: Int) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let root: String = fs.normalize(path)
    try fs.ensure(root)
    guard FileManager.default.fileExists(atPath: root) else {
      throw SandboxError(message: "路径不存在: \(root)")
    }
    var matches: [[String: Any]] = []
    var scanned: Int = 0
    let needle: String = name.lowercased()
    let textNeedle: String = contains

    func walk(_ dir: String, _ depth: Int) {
      guard depth <= 8, matches.count < limit, scanned < 4000 else { return }
      let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.sorted() ?? []
      for item in names {
        guard matches.count < limit, scanned < 4000 else { return }
        let full: String = (dir as NSString).appendingPathComponent(item)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else { continue }
        scanned += 1
        var hit: Bool = needle.isEmpty
        if !needle.isEmpty && item.lowercased().contains(needle) { hit = true }
        if isDir.boolValue {
          if hit && !needle.isEmpty { matches.append(["path": full, "dir": true, "size": 0]) }
          walk(full, depth + 1)
          continue
        }
        let attrs: [FileAttributeKey: Any] = (try? FileManager.default.attributesOfItem(atPath: full)) ?? [:]
        let size: Int = (attrs[.size] as? NSNumber)?.intValue ?? 0
        if !textNeedle.isEmpty && size > 0 && size < 262144 {
          if let data = try? Data(contentsOf: URL(fileURLWithPath: full)),
             let text = String(data: data, encoding: .utf8),
             text.contains(textNeedle) {
            hit = true
          }
        }
        if hit && (needle.isEmpty ? textNeedle.isEmpty : true) { hit = true }
        if hit && !(needle.isEmpty && textNeedle.isEmpty) {
          matches.append(["path": full, "dir": false, "size": size])
        }
      }
    }
    walk(root, 1)
    return ["root": root, "scanned": scanned, "count": matches.count, "matches": matches]
  }

  static func copy(from: String, to: String, overwrite: Bool) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let a: String = fs.normalize(from)
    let b: String = fs.normalize(to)
    try fs.ensure(a)
    try fs.ensure((b as NSString).deletingLastPathComponent)
    guard FileManager.default.fileExists(atPath: a) else {
      throw SandboxError(message: "源不存在: \(a)")
    }
    if FileManager.default.fileExists(atPath: b) {
      guard overwrite else { throw SandboxError(message: "目标已存在（overwrite=false）: \(b)") }
      try FileManager.default.removeItem(atPath: b)
    }
    try FileManager.default.copyItem(atPath: a, toPath: b)
    return ["ok": true, "from": a, "to": b]
  }

  static func du(path: String, top: Int) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let root: String = fs.normalize(path)
    try fs.ensure(root)
    guard FileManager.default.fileExists(atPath: root) else {
      throw SandboxError(message: "路径不存在: \(root)")
    }
    var rows: [[String: Any]] = []
    let children: [String] = (try? FileManager.default.contentsOfDirectory(atPath: root))?.sorted() ?? []
    for child in children {
      let full: String = (root as NSString).appendingPathComponent(child)
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else { continue }
      var total: Int64 = 0
      if isDir.boolValue {
        total = sizeOf(full, depth: 0)
      } else {
        let attrs: [FileAttributeKey: Any] = (try? FileManager.default.attributesOfItem(atPath: full)) ?? [:]
        total = (attrs[.size] as? NSNumber)?.int64Value ?? 0
      }
      rows.append(["name": child, "path": full, "dir": isDir.boolValue, "bytes": total])
    }
    rows.sort { (($0["bytes"] as? Int64) ?? 0) > (($1["bytes"] as? Int64) ?? 0) }
    let picked: [[String: Any]] = Array(rows.prefix(top))
    let sum: Int64 = rows.reduce(0) { $0 + (($1["bytes"] as? Int64) ?? 0) }
    return ["root": root, "total_bytes": sum, "items": picked]
  }

  private static func sizeOf(_ dir: String, depth: Int) -> Int64 {
    guard depth <= 6 else { return 0 }
    var total: Int64 = 0
    let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
    for name in names {
      let full: String = (dir as NSString).appendingPathComponent(name)
      var isDir: ObjCBool = false
      guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else { continue }
      if isDir.boolValue {
        total += sizeOf(full, depth: depth + 1)
      } else {
        let attrs: [FileAttributeKey: Any] = (try? FileManager.default.attributesOfItem(atPath: full)) ?? [:]
        total += (attrs[.size] as? NSNumber)?.int64Value ?? 0
      }
    }
    return total
  }
}

enum HTTPTool {
  static func run(_ args: [String: Any]) async throws -> [String: Any] {
    guard let raw: String = args["url"] as? String, !raw.isEmpty else {
      throw SandboxError(message: "缺少参数: url")
    }
    guard let url: URL = URL(string: raw) else {
      throw SandboxError(message: "URL 无效")
    }
    var request: URLRequest = URLRequest(url: url)
    request.httpMethod = (args["method"] as? String)?.uppercased() ?? "GET"
    request.timeoutInterval = Double(min(max((args["timeout"] as? Int) ?? 15, 1), 60))
    if let headers = args["headers"] as? [String: Any] {
      for (k, v) in headers { request.setValue(String(describing: v), forHTTPHeaderField: k) }
    }
    if let body = args["body"] as? String, !body.isEmpty {
      request.httpBody = Data(body.utf8)
    }
    let (data, resp) = try await URLSession.shared.data(for: request)
    let http: HTTPURLResponse? = resp as? HTTPURLResponse
    let text: String = String(data: data.prefix(65536), encoding: .utf8) ?? "<\(data.count) bytes>"
    return [
      "status": http?.statusCode ?? 0,
      "content_type": http?.value(forHTTPHeaderField: "Content-Type") ?? "",
      "bytes": data.count,
      "body": text
    ]
  }
}
