import Foundation

enum AppGroupRegistry {
  // 证书里带的 5 个组，运行时取第一个可用的
  static let candidates: [String] = [
    "group.9e357262a457fc58.4",
    "group.9e357262a457fc58.3",
    "group.9e357262a457fc58.2",
    "group.9e357262a457fc58.5",
    "group.9e357262a457fc58.1"
  ]

  static var activeGroup: String? {
    for id in candidates where FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) != nil {
      return id
    }
    return nil
  }

  static var containerURL: URL? {
    guard let id: String = activeGroup else { return nil }
    return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
  }

  static var table: [[String: Any]] {
    candidates.map { id in
      let url: URL? = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
      return [
        "group": id,
        "available": url != nil,
        "path": url?.path ?? ""
      ]
    }
  }
}

struct SandboxError: LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

// 沙盒逃逸文件层：为目录申请 sandbox extension 后按普通 POSIX 访问
final class SandboxFS {
  static let shared: SandboxFS = SandboxFS()

  // worse_query README 列出的可访问根路径
  static let escapeRoots: [String] = [
    "/var/mobile/Containers/Data/Application",
    "/var/mobile/Containers/Shared/AppGroup",
    "/var/mobile/Containers/Data/InternalDaemon",
    "/var/mobile/Containers/Data/PluginKitPlugin",
    "/var/containers/Data/System",
    "/var/containers/Shared/SystemGroup"
  ]

  private let lock: NSLock = NSLock()
  private var handles: [String: Int64] = [:]
  private var order: [String] = []
  private var failures: [String: String] = [:]
  private(set) var handleCount: Int = 0

  var ownPaths: [String] {
    var list: [String] = [NSHomeDirectory()]
    if let g: URL = AppGroupRegistry.containerURL { list.append(g.path) }
    list.append(FileManager.default.temporaryDirectory.path)
    return list
  }

  func isOwn(_ path: String) -> Bool {
    let p: String = normalize(path)
    return ownPaths.contains { p == $0 || p.hasPrefix($0 + "/") }
  }

  func normalize(_ path: String) -> String {
    var p: String = path
    if p == "~" { p = NSHomeDirectory() }
    if p.hasPrefix("~/") { p = NSHomeDirectory() + String(p.dropFirst(1)) }
    if p.hasPrefix("/private/var") { p = String(p.dropFirst("/private".count)) }
    return (p as NSString).standardizingPath
  }

  func root(for path: String) -> String? {
    let p: String = normalize(path)
    return Self.escapeRoots.first { p == $0 || p.hasPrefix($0 + "/") }
  }

  func describe(_ code: Int64) -> String {
    switch code {
    case -1: return "App Group 不可用（签名没带 com.apple.security.application-groups）"
    case -2: return "containermanager 符号缺失或系统不支持"
    case -3: return "container_query_create 失败"
    case -4: return "symlink 创建失败"
    case -5: return "containermanagerd 拒绝查询"
    case -6: return "内核拒绝签发 sandbox extension"
    case -255: return "目标路径不存在（create_dir=false）"
    default: return "未知错误 \(code)"
    }
  }

  // 为路径所在目录申请扩展；同一目录复用
  @discardableResult
  func acquire(forPath path: String) -> Int64 {
    let p: String = normalize(path)
    var isDir: ObjCBool = false
    let exists: Bool = FileManager.default.fileExists(atPath: p, isDirectory: &isDir)
    let target: String = (exists && isDir.boolValue) ? p : (p as NSString).deletingLastPathComponent
    return acquireRaw(target)
  }

  @discardableResult
  func acquireRaw(_ path: String) -> Int64 {
    lock.lock()
    defer { lock.unlock() }
    if let h: Int64 = handles[path] { return h }
    guard let group: String = AppGroupRegistry.activeGroup else {
      failures[path] = describe(-1)
      return -1
    }
    var h: Int64 = worse_query(path, group, false, false)
    if h < 0 { h = worse_query(path, group, true, false) }
    if h >= 0 {
      handles[path] = h
      order.append(path)
      handleCount = handles.count
      failures.removeValue(forKey: path)
      // 句柄上限，超出释放最早的
      while order.count > 96 {
        let old: String = order.removeFirst()
        if let v: Int64 = handles.removeValue(forKey: old) { worse_query_release(v) }
      }
      handleCount = handles.count
    } else {
      failures[path] = describe(h)
    }
    return h
  }

  func ensure(_ path: String) throws {
    let p: String = normalize(path)
    if isOwn(p) { return }
    guard root(for: p) != nil else {
      throw SandboxError(message: "路径不在可逃逸范围：\(p)")
    }
    // 1) 已授权祖先直接复用：extension 对目录是递归的，重复申请子路径会被内核拒
    lock.lock()
    let hit: String? = handles.keys.first { p == $0 || p.hasPrefix($0 + "/") }
    lock.unlock()
    if hit != nil { return }

    // 2) 从最近的已存在目录逐级往上试
    var probe: String = p
    var isDir: ObjCBool = false
    if !FileManager.default.fileExists(atPath: probe, isDirectory: &isDir) || !isDir.boolValue {
      probe = (probe as NSString).deletingLastPathComponent
    }
    while !FileManager.default.fileExists(atPath: probe, isDirectory: &isDir) || !isDir.boolValue {
      let up: String = (probe as NSString).deletingLastPathComponent
      if up == probe || up == "/" { break }
      probe = up
    }

    var last: Int64 = -255
    var cursor: String = probe
    while true {
      last = acquireRaw(cursor)
      if last >= 0 { return }
      let up: String = (cursor as NSString).deletingLastPathComponent
      if up == cursor || up == "/" || root(for: up) != root(for: p) { break }
      cursor = up
    }
    throw SandboxError(message: "沙盒逃逸失败：\(failures[cursor] ?? describe(last))")
  }

  func releaseAll() {
    lock.lock()
    defer { lock.unlock() }
    for (_, h) in handles { worse_query_release(h) }
    handles.removeAll()
    order.removeAll()
    handleCount = 0
  }

  func status() -> [[String: Any]] {
    Self.escapeRoots.map { r in
      let exists: Bool = FileManager.default.fileExists(atPath: r)
      var handle: Int64 = -999
      var error: String = ""
      if exists {
        handle = acquireRaw(r)
        if handle < 0 { error = failures[r] ?? describe(handle) }
      }
      return [
        "root": r,
        "exists": exists,
        "granted": handle >= 0,
        "error": error
      ]
    }
  }

  func accessSummary() -> [String: Any] {
    [
      "active_group": AppGroupRegistry.activeGroup ?? "",
      "group_path": AppGroupRegistry.containerURL?.path ?? "",
      "handles": handleCount,
      "roots": status()
    ]
  }
}
