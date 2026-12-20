import Foundation
import UIKit
import Vision
import ImageIO
import CryptoKit

// 第二批工具：视觉 / 文件摘要 / 网络 / 路由控制 / 仓库检索
enum MCPExtraTools2 {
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
        name: "vision_ocr", title: "图片文字识别", summary: "Vision 离线 OCR，支持中英",
        schema: sc([
          "path": f("string", "图片绝对路径"),
          "languages": f("array", "识别语言，默认 zh-Hans/en-US", ["items": ["type": "string"]]),
          "accurate": f("boolean", "精确模式，默认 true")
        ], required: ["path"])
      ), handler: { _, args in
        try VisionTool.ocr(path: try str(args, "path"),
                            languages: (args["languages"] as? [String]) ?? ["zh-Hans", "en-US"],
                            accurate: (args["accurate"] as? Bool) ?? true)
      }),

      MCPTool(info: MCPToolInfo(
        name: "image_info", title: "图片信息", summary: "尺寸、格式、方向、EXIF 摘要",
        schema: sc(["path": f("string", "图片绝对路径")], required: ["path"])
      ), handler: { _, args in
        try VisionTool.info(path: try str(args, "path"))
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_hash", title: "文件摘要", summary: "流式计算 SHA256，大文件不吃内存",
        schema: sc(["path": f("string", "文件绝对路径")], required: ["path"])
      ), handler: { _, args in
        try FileDigest.sha256(path: try str(args, "path"))
      }),

      MCPTool(info: MCPToolInfo(
        name: "network_info", title: "网络信息", summary: "所有网卡的 IPv4/IPv6 与接口名",
        schema: sc([:])
      ), handler: { _, _ in
        NetworkInfo.snapshot()
      }),

      MCPTool(info: MCPToolInfo(
        name: "http_download", title: "下载文件", summary: "下载 URL 到容器内路径，限 64MB",
        schema: sc([
          "url": f("string", "下载地址"),
          "path": f("string", "保存的绝对路径"),
          "headers": f("object", "额外请求头")
        ], required: ["url", "path"])
      ), handler: { _, args in
        try await NetworkInfo.download(url: try str(args, "url"),
                                       path: try str(args, "path"),
                                       headers: (args["headers"] as? [String: Any]) ?? [:])
      }),

      MCPTool(info: MCPToolInfo(
        name: "router_topics_sync", title: "同步话题", summary: "用个人账号拉取真实话题名并写入目标",
        schema: sc(["chat_id": f("integer", "论坛群 chat_id")], required: ["chat_id"])
      ), handler: { service, args in
        let chatId: Int64 = (args["chat_id"] as? Int64) ?? Int64((args["chat_id"] as? Int) ?? 0)
        guard chatId != 0 else { throw SandboxError(message: "chat_id 无效") }
        guard let engine = service.engineRef(), let store = service.configRef() else {
          throw SandboxError(message: "引擎未就绪")
        }
        let account = await MainActor.run { engine.account }
        guard let account, await MainActor.run(body: { account.isReady }) else {
          throw SandboxError(message: "个人账号未登录（设置 → 个人账号）")
        }
        let list: [(id: Int64, name: String)] = await account.forumTopics(chatId: chatId)
        guard !list.isEmpty else { return ["synced": 0, "message": "没有取到话题"] }
        return await MainActor.run { () -> [String: Any] in
          var cfg: RouterConfig = store.config
          var added: Int = 0
          var renamed: Int = 0
          for item in list {
            if let idx = cfg.destinations.firstIndex(where: {
              $0.chatId == chatId && $0.kind == .forumTopic && $0.threadId == item.id
            }) {
              if cfg.destinations[idx].name != item.name {
                cfg.destinations[idx].name = item.name
                cfg.destinations[idx].aliases = Array(Set(cfg.destinations[idx].aliases + [item.name]))
                renamed += 1
              }
            } else {
              cfg.destinations.append(Destination(
                name: item.name, chatId: chatId, chatTitle: "",
                kind: .forumTopic, threadId: item.id, aliases: [item.name], keywords: []))
              added += 1
            }
          }
          store.config = cfg
          store.saveNow()
          return ["added": added, "renamed": renamed, "total": list.count] as [String: Any]
        }
      }),

      MCPTool(info: MCPToolInfo(
        name: "router_bind", title: "绑定目标", summary: "按 chat_id/thread_id 新建或更新目标",
        schema: sc([
          "chat_id": f("integer", "目标 chat_id"),
          "thread_id": f("integer", "话题 id，可空"),
          "name": f("string", "目标名称"),
          "chat_title": f("string", "群标题，可空"),
          "kind": f("string", "chat / forumTopic / general，默认按 thread_id 推断")
        ], required: ["chat_id", "name"])
      ), handler: { service, args in
        let chatId: Int64 = (args["chat_id"] as? Int64) ?? Int64((args["chat_id"] as? Int) ?? 0)
        let threadId: Int64 = (args["thread_id"] as? Int64) ?? Int64((args["thread_id"] as? Int) ?? 0)
        let name: String = try str(args, "name")
        let title: String = (args["chat_title"] as? String) ?? ""
        guard chatId != 0 else { throw SandboxError(message: "chat_id 无效") }
        guard let store = service.configRef() else { throw SandboxError(message: "配置未就绪") }
        let kindRaw: String = (args["kind"] as? String) ?? (threadId == 0 ? "chat" : "forumTopic")
        let kind: TargetKind = TargetKind(rawValue: kindRaw) ?? (threadId == 0 ? .chat : .forumTopic)
        return await MainActor.run { () -> [String: Any] in
          var cfg: RouterConfig = store.config
          let dest = Destination(name: name, chatId: chatId, chatTitle: title, kind: kind,
                                 threadId: threadId == 0 ? nil : threadId,
                                 aliases: [name], keywords: [])
          cfg.destinations.removeAll { $0.chatId == chatId && $0.kind == kind && $0.threadId == dest.threadId }
          cfg.destinations.append(dest)
          store.config = cfg
          store.saveNow()
          return ["bound": true, "route": dest.routeLabel, "id": dest.id] as [String: Any]
        }
      }),

      MCPTool(info: MCPToolInfo(
        name: "router_control", title: "引擎控制", summary: "启动/停止/查询路由引擎",
        schema: sc(["action": f("string", "start / stop / status", ["enum": ["start", "stop", "status"]])], required: ["action"])
      ), handler: { service, args in
        let action: String = (args["action"] as? String) ?? "status"
        guard let engine = service.engineRef() else { throw SandboxError(message: "引擎未就绪") }
        return await MainActor.run { () -> [String: Any] in
          if action == "start" && !engine.isRunning { engine.start() }
          if action == "stop" && engine.isRunning { engine.stop() }
          return [
            "running": engine.isRunning,
            "processed": engine.processedCount,
            "pending": engine.pending.count,
            "action": action
          ] as [String: Any]
        }
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_branches", title: "仓库分支", summary: "列出分支名",
        schema: sc(["store": f("string", "仓库别名，默认用默认仓库")])
      ), handler: { _, args in
        let name = args["store"] as? String
        let store: RepoStore = try StorageRegistry.shared.active(named: name)
        let token: String = StorageRegistry.shared.token(for: store)
        return try await GitHubStorage.shared.branches(store, token: token)
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_search", title: "仓库搜索", summary: "按路径子串搜索文件（git tree，不下载内容）",
        schema: sc([
          "store": f("string", "仓库别名"),
          "query": f("string", "路径包含的字符串，可空"),
          "limit": f("integer", "最多返回，默认 100")
        ], required: ["query"])
      ), handler: { _, args in
        let name = args["store"] as? String
        let query: String = try str(args, "query")
        let limit: Int = min(max((args["limit"] as? Int) ?? 100, 1), 300)
        let store: RepoStore = try StorageRegistry.shared.active(named: name)
        let token: String = StorageRegistry.shared.token(for: store)
        return try await GitHubStorage.shared.search(store, query: query, limit: limit, token: token)
      })
    ]
  }
}

enum VisionTool {
  static func ocr(path: String, languages: [String], accurate: Bool) throws -> [String: Any] {
    let p: String = SandboxFS.shared.normalize(path)
    try SandboxFS.shared.ensure(p)
    guard let image: UIImage = UIImage(contentsOfFile: p), let cg: CGImage = image.cgImage else {
      throw SandboxError(message: "无法读取图片: \(p)")
    }
    let request: VNRecognizeTextRequest = VNRecognizeTextRequest()
    request.recognitionLevel = accurate ? .accurate : .fast
    request.recognitionLanguages = languages
    request.usesLanguageCorrection = true
    let handler: VNImageRequestHandler = VNImageRequestHandler(cgImage: cg, options: [:])
    try handler.perform([request])
    let observations: [VNRecognizedTextObservation] = request.results ?? []
    var lines: [[String: Any]] = []
    var text: String = ""
    for ob in observations {
      guard let candidate = ob.topCandidates(1).first else { continue }
      lines.append([
        "text": candidate.string,
        "confidence": Double(candidate.confidence),
        "x": Double(ob.boundingBox.origin.x),
        "y": Double(ob.boundingBox.origin.y)
      ])
      text += candidate.string + "\n"
    }
    return ["path": p, "count": lines.count, "text": text, "lines": lines]
  }

  static func info(path: String) throws -> [String: Any] {
    let p: String = SandboxFS.shared.normalize(path)
    try SandboxFS.shared.ensure(p)
    guard let src: CGImageSource = CGImageSourceCreateWithURL(URL(fileURLWithPath: p) as CFURL, nil),
          let props: [CFString: Any] = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
      throw SandboxError(message: "无法解析图片: \(p)")
    }
    var out: [String: Any] = ["path": p]
    out["width"] = props[kCGImagePropertyPixelWidth] ?? 0
    out["height"] = props[kCGImagePropertyPixelHeight] ?? 0
    out["orientation"] = props[kCGImagePropertyOrientation] ?? 0
    if let type = CGImageSourceGetType(src) { out["format"] = type as String } else { out["format"] = "" }
    if let exif: [CFString: Any] = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
      out["exif"] = [
        "date": exif[kCGImagePropertyExifDateTimeOriginal] ?? "",
        "lens": exif[kCGImagePropertyExifLensModel] ?? "",
        "f_number": exif[kCGImagePropertyExifFNumber] ?? 0,
        "exposure": exif[kCGImagePropertyExifExposureTime] ?? 0,
        "iso": exif[kCGImagePropertyExifISOSpeedRatings] ?? []
      ] as [String: Any]
    }
    if let gps: [CFString: Any] = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] {
      out["gps"] = ["lat": gps[kCGImagePropertyGPSLatitude] ?? 0, "lon": gps[kCGImagePropertyGPSLongitude] ?? 0] as [String: Any]
    }
    let attrs: [FileAttributeKey: Any] = (try? FileManager.default.attributesOfItem(atPath: p)) ?? [:]
    out["bytes"] = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    return out
  }
}

enum FileDigest {
  static func sha256(path: String) throws -> [String: Any] {
    let p: String = SandboxFS.shared.normalize(path)
    try SandboxFS.shared.ensure(p)
    guard let fh: FileHandle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: p)) else {
      throw SandboxError(message: "无法打开: \(p)")
    }
    defer { try? fh.close() }
    var hasher: SHA256 = SHA256()
    var total: Int64 = 0
    while true {
      let chunk: Data? = try? fh.read(upToCount: 1 << 20)
      guard let chunk, !chunk.isEmpty else { break }
      total += Int64(chunk.count)
      hasher.update(data: chunk)
    }
    let digest: String = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    return ["path": p, "bytes": total, "sha256": digest]
  }
}

enum NetworkInfo {
  static func snapshot() -> [String: Any] {
    var v4: [[String: Any]] = []
    var v6: [[String: Any]] = []
    var addrs: UnsafeMutablePointer<ifaddrs>?
    if getifaddrs(&addrs) == 0, let first = addrs {
      defer { freeifaddrs(addrs) }
      var cursor: UnsafeMutablePointer<ifaddrs>? = first
      while let cur = cursor {
        let ifa: ifaddrs = cur.pointee
        if let sa = ifa.ifa_addr {
          let family: Int32 = Int32(sa.pointee.sa_family)
          if family == AF_INET || family == AF_INET6 {
            var host: [CChar] = Array(repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
              let ip: String = String(cString: host)
              let row: [String: Any] = ["interface": String(cString: ifa.ifa_name), "ip": ip]
              if family == AF_INET { v4.append(row) } else { v6.append(row) }
            }
          }
        }
        cursor = ifa.ifa_next
      }
    }
    return ["ipv4": v4, "ipv6": v6]
  }

  static func download(url raw: String, path: String, headers: [String: Any]) async throws -> [String: Any] {
    guard let url = URL(string: raw) else { throw SandboxError(message: "URL 无效") }
    let target: String = SandboxFS.shared.normalize(path)
    try SandboxFS.shared.ensure((target as NSString).deletingLastPathComponent)
    var request: URLRequest = URLRequest(url: url)
    request.timeoutInterval = 60
    for (k, v) in headers { request.setValue(String(describing: v), forHTTPHeaderField: k) }
    let (tmp, resp) = try await URLSession.shared.download(for: request)
    let size: Int64 = ((try? FileManager.default.attributesOfItem(atPath: tmp.path))?[.size] as? NSNumber)?.int64Value ?? 0
    guard size <= 64 * 1024 * 1024 else {
      try? FileManager.default.removeItem(at: tmp)
      throw SandboxError(message: "文件超过 64MB")
    }
    if FileManager.default.fileExists(atPath: target) {
      try FileManager.default.removeItem(atPath: target)
    }
    try FileManager.default.moveItem(at: tmp, to: URL(fileURLWithPath: target))
    let status: Int = (resp as? HTTPURLResponse)?.statusCode ?? 0
    return ["path": target, "bytes": size, "status": status]
  }
}
