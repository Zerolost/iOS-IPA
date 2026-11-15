import Foundation
import UIKit

struct MCPToolInfo: Identifiable {
  let name: String
  let title: String
  let summary: String
  let schema: [String: Any]

  var id: String { name }
}

struct MCPTool {
  let info: MCPToolInfo
  let handler: (MCPService, [String: Any]) async throws -> Any
}

private func field(_ type: String, _ desc: String, _ extra: [String: Any] = [:]) -> [String: Any] {
  var d: [String: Any] = ["type": type, "description": desc]
  for (k, v) in extra { d[k] = v }
  return d
}

private func schema(_ props: [String: Any], required: [String] = [], extra: [String: Any] = [:]) -> [String: Any] {
  var d: [String: Any] = ["type": "object", "properties": props]
  if !required.isEmpty { d["required"] = required }
  for (k, v) in extra { d[k] = v }
  return d
}

final class MCPToolRegistry {
  static let shared: MCPToolRegistry = MCPToolRegistry()
  let tools: [MCPTool]

  private init() {
    tools = [
      MCPTool(info: MCPToolInfo(
        name: "device_info", title: "设备信息", summary: "机型、系统、电量、磁盘、App Group",
        schema: schema([:])
      ), handler: { _, _ in
        try await DeviceInfo.snapshot()
      }),

      MCPTool(info: MCPToolInfo(
        name: "app_groups", title: "App Groups", summary: "证书内的 5 个 App Group 与容器路径",
        schema: schema([:])
      ), handler: { _, _ in
        [
          "active": AppGroupRegistry.activeGroup ?? "",
          "container": AppGroupRegistry.containerURL?.path ?? "",
          "groups": AppGroupRegistry.table
        ]
      }),

      MCPTool(info: MCPToolInfo(
        name: "sandbox_status", title: "沙盒逃逸状态", summary: "每个根路径是否拿到 sandbox extension",
        schema: schema([:])
      ), handler: { _, _ in
        SandboxFS.shared.accessSummary()
      }),

      MCPTool(info: MCPToolInfo(
        name: "sandbox_probe", title: "沙盒探测", summary: "申请逃逸并列出目录前若干项",
        schema: schema([
          "path": field("string", "绝对路径；留空则逐个探测所有根路径"),
          "limit": field("integer", "每层最多返回条数，默认 20")
        ])
      ), handler: { _, args in
        let limit: Int = (args["limit"] as? Int) ?? 20
        if let path = args["path"] as? String, !path.isEmpty {
          let p: String = SandboxFS.shared.normalize(path)
          try SandboxFS.shared.ensure(p)
          let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: p)) ?? []
          return [
            "path": p,
            "entries": Array(names.sorted().prefix(limit)),
            "total": names.count
          ]
        }
        var out: [[String: Any]] = []
        for root in SandboxFS.escapeRoots {
          let exists: Bool = FileManager.default.fileExists(atPath: root)
          guard exists else {
            out.append(["root": root, "exists": false])
            continue
          }
          do {
            try SandboxFS.shared.ensure(root)
            let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
            out.append(["root": root, "exists": true, "granted": true, "total": names.count, "entries": Array(names.sorted().prefix(limit))])
          } catch {
            out.append(["root": root, "exists": true, "granted": false, "error": error.localizedDescription])
          }
        }
        return ["roots": out, "handles": SandboxFS.shared.handleCount]
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_list", title: "列目录", summary: "列出目录内容，可递归 1-3 层",
        schema: schema([
          "path": field("string", "绝对路径"),
          "depth": field("integer", "递归深度，默认 1，最大 3")
        ], required: ["path"])
      ), handler: { _, args in
        let path: String = try requireString(args, "path")
        let depth: Int = min(max((args["depth"] as? Int) ?? 1, 1), 3)
        return try FSTools.list(path: path, depth: depth)
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_stat", title: "文件信息", summary: "大小、类型、权限、时间",
        schema: schema(["path": field("string", "绝对路径")], required: ["path"])
      ), handler: { _, args in
        try FSTools.stat(path: try requireString(args, "path"))
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_read", title: "读文件", summary: "按字节区间读取，可返回 base64",
        schema: schema([
          "path": field("string", "绝对路径"),
          "offset": field("integer", "起始字节，默认 0"),
          "limit": field("integer", "最多读取字节，默认 262144"),
          "encoding": field("string", "utf8 或 base64，默认 utf8", ["enum": ["utf8", "base64"]])
        ], required: ["path"])
      ), handler: { _, args in
        try FSTools.read(path: try requireString(args, "path"),
                         offset: (args["offset"] as? Int) ?? 0,
                         limit: (args["limit"] as? Int) ?? 262144,
                         encoding: (args["encoding"] as? String) ?? "utf8")
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_write", title: "写文件", summary: "写入/追加文本或 base64",
        schema: schema([
          "path": field("string", "绝对路径"),
          "content": field("string", "内容"),
          "encoding": field("string", "utf8 或 base64，默认 utf8", ["enum": ["utf8", "base64"]]),
          "append": field("boolean", "是否追加，默认 false"),
          "create_dirs": field("boolean", "自动建父目录，默认 true")
        ], required: ["path", "content"])
      ), handler: { _, args in
        try FSTools.write(path: try requireString(args, "path"),
                          content: try requireString(args, "content"),
                          encoding: (args["encoding"] as? String) ?? "utf8",
                          append: (args["append"] as? Bool) ?? false,
                          createDirs: (args["create_dirs"] as? Bool) ?? true)
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_mkdir", title: "建目录", summary: "创建目录（含父目录）",
        schema: schema(["path": field("string", "绝对路径")], required: ["path"])
      ), handler: { _, args in
        try FSTools.mkdir(path: try requireString(args, "path"))
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_move", title: "移动/改名", summary: "同卷内移动或重命名",
        schema: schema([
          "from": field("string", "源路径"),
          "to": field("string", "目标路径")
        ], required: ["from", "to"])
      ), handler: { _, args in
        try FSTools.move(from: try requireString(args, "from"), to: try requireString(args, "to"))
      }),

      MCPTool(info: MCPToolInfo(
        name: "fs_delete", title: "删除", summary: "删除文件或目录（可递归）",
        schema: schema([
          "path": field("string", "绝对路径"),
          "recursive": field("boolean", "目录递归删除，默认 false")
        ], required: ["path"])
      ), handler: { _, args in
        try FSTools.delete(path: try requireString(args, "path"), recursive: (args["recursive"] as? Bool) ?? false)
      }),

      MCPTool(info: MCPToolInfo(
        name: "path_leak", title: "路径枚举", summary: "按 inode 暴力枚举目录下的容器路径（pathleak）",
        schema: schema([
          "path": field("string", "要枚举的目录，默认 /var/mobile/Containers/Data/Application"),
          "max_inode": field("integer", "inode 上界；0 = 用临时文件 inode 自动取")
        ])
      ), handler: { _, args in
        let path: String = (args["path"] as? String) ?? "/var/mobile/Containers/Data/Application"
        var maxInode: Int = (args["max_inode"] as? Int) ?? 0
        if maxInode <= 0 {
          let tmp: URL = FileManager.default.temporaryDirectory.appendingPathComponent(".mcp-baseline-\(UUID().uuidString)")
          try? "x".write(to: tmp, atomically: true, encoding: .utf8)
          maxInode = inodeOf(tmp.path)
          try? FileManager.default.removeItem(at: tmp)
        }
        let cap: Int = min(max(maxInode, 1), 20_000_000)
        let list: [String] = pathleak(path, UInt64(cap)) ?? []
        return ["path": path, "max_inode": cap, "count": list.count, "paths": Array(list.prefix(300))]
      }),

      MCPTool(info: MCPToolInfo(
        name: "sandbox_acquire", title: "申请指定路径", summary: "对任意绝对路径申请/复用 sandbox extension",
        schema: schema(["path": field("string", "绝对路径")], required: ["path"])
      ), handler: { _, args in
        let p: String = SandboxFS.shared.normalize(try requireString(args, "path"))
        do {
          try SandboxFS.shared.ensure(p)
          return ["ok": true, "path": p, "handles": SandboxFS.shared.handleCount]
        } catch {
          return ["ok": false, "path": p, "error": error.localizedDescription]
        }
      }),

      MCPTool(info: MCPToolInfo(
        name: "keepalive", title: "锁屏保活", summary: "查询/开关静音音频后台保活",
        schema: schema([
          "action": field("string", "status / start / stop，默认 status", ["enum": ["status", "start", "stop"]])
        ])
      ), handler: { service, args in
        let action: String = (args["action"] as? String) ?? "status"
        return await MainActor.run {
          guard let engine = service.engineRef() else { return ["error": "引擎未就绪"] }
          let ka: KeepAliveService = engine.keepAlive
          if action == "start" && !ka.isActive { ka.start() }
          if action == "stop" && ka.isActive { ka.stop() }
          return [
            "active": ka.isActive,
            "low_power": ka.lowPowerMode,
            "protected_data": ka.protectedDataAvailable,
            "handler_action": action
          ] as [String: Any]
        }
      }),

      MCPTool(info: MCPToolInfo(
        name: "router_status", title: "路由状态", summary: "引擎、目标、规则、待确认数量",
        schema: schema([:])
      ), handler: { service, _ in
        guard let engine = service.engineRef(), let store = service.configRef() else {
          throw SandboxError(message: "引擎未就绪")
        }
        return await MainActor.run { () -> [String: Any] in
          let c: RouterConfig = store.config
          return [
            "running": engine.isRunning,
            "processed": engine.processedCount,
            "pending": engine.pending.count,
            "destinations": c.destinations.count,
            "rules": c.rules.count,
            "dry_run": c.dryRun,
            "require_confirm": c.requireConfirm,
            "ai_enabled": c.ai.enabled,
            "keepalive": engine.keepAlive.isActive,
            "last_error": engine.lastError
          ]
        }
      }),

      MCPTool(info: MCPToolInfo(
        name: "router_destinations", title: "投递目标", summary: "列出所有目标与 chat_id",
        schema: schema([:])
      ), handler: { service, _ in
        guard let store = service.configRef() else { throw SandboxError(message: "配置未就绪") }
        return await MainActor.run { () -> [String: Any] in
          let list: [[String: Any]] = store.config.destinations.map { d in
            [
              "id": d.id, "name": d.name, "chat_id": d.chatId, "thread_id": d.threadId ?? 0,
              "kind": d.kind.rawValue, "enabled": d.enabled,
              "community": d.communityName, "title": d.chatTitle
            ]
          }
          return ["count": list.count, "destinations": list]
        }
      }),

      MCPTool(info: MCPToolInfo(
        name: "router_rules", title: "路由规则", summary: "列出规则与匹配模式",
        schema: schema([:])
      ), handler: { service, _ in
        guard let store = service.configRef() else { throw SandboxError(message: "配置未就绪") }
        return await MainActor.run { () -> [String: Any] in
          let list: [[String: Any]] = store.config.rules.map { r in
            [
              "id": r.id, "name": r.name, "pattern": r.pattern,
              "regex": r.isRegex, "destination_id": r.destinationId,
              "priority": r.priority, "enabled": r.enabled
            ]
          }
          return ["count": list.count, "rules": list]
        }
      }),

      MCPTool(info: MCPToolInfo(
        name: "router_logs", title: "路由日志", summary: "最近的运行日志",
        schema: schema(["limit": field("integer", "条数，默认 50")])
      ), handler: { service, args in
        guard let engine = service.engineRef() else { throw SandboxError(message: "引擎未就绪") }
        let limit: Int = min(max((args["limit"] as? Int) ?? 50, 1), 300)
        return await MainActor.run { () -> [String: Any] in
          let items: [[String: Any]] = engine.logs.entries.prefix(limit).map { e in
            ["time": ISO8601DateFormatter().string(from: e.date), "level": e.level, "text": e.text]
          }
          return ["count": items.count, "entries": items]
        }
      }),

      MCPTool(info: MCPToolInfo(
        name: "router_send", title: "发送消息", summary: "按目标 id/名称/别名用 Bot 发送文本",
        schema: schema([
          "target": field("string", "目标 id / 名称 / 别名"),
          "text": field("string", "消息文本"),
          "silent": field("boolean", "静默发送，默认 false")
        ], required: ["target", "text"])
      ), handler: { service, args in
        let target: String = try requireString(args, "target")
        let text: String = try requireString(args, "text")
        let silent: Bool = (args["silent"] as? Bool) ?? false
        guard let engine = service.engineRef(), let store = service.configRef() else {
          throw SandboxError(message: "引擎未就绪")
        }
        let context: (TelegramAPI, String, Destination) = await MainActor.run {
          let c: RouterConfig = store.config
          let hit: Destination? = c.destinations.first {
            $0.id == target || $0.name == target || $0.aliases.contains(target)
          }
          return (engine.api, c.botToken, hit ?? Destination(name: "", chatId: 0))
        }
        guard context.2.chatId != 0 else {
          throw SandboxError(message: "找不到目标: \(target)")
        }
        guard !context.1.isEmpty else { throw SandboxError(message: "未配置 Bot Token") }
        let d: Destination = context.2
        let result: JSONValue = try await context.0.sendMessage(
          token: context.1, chatId: d.chatId, thread: d.kind, threadId: d.threadId,
          text: text, disableNotification: silent
        )
        return ["sent": true, "target": d.name, "chat_id": d.chatId, "response": String(describing: result)]
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_list", title: "存储仓库", summary: "列出已配置的 GitHub 仓库与默认仓库",
        schema: schema([:])
      ), handler: { _, _ in
        let (rows, def) = await MainActor.run { (StorageRegistry.shared.snapshot(), StorageRegistry.shared.defaultName) }
        return ["default": def, "count": rows.count, "stores": rows]
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_add", title: "添加仓库", summary: "新增一个 GitHub 仓库后端，token 存 Keychain",
        schema: schema([
          "name": field("string", "别名，如 notes"),
          "owner": field("string", "仓库 owner"),
          "repo": field("string", "仓库名"),
          "token": field("string", "PAT（需 contents 读写）"),
          "branch": field("string", "分支，默认 main"),
          "base_path": field("string", "仓库内子目录前缀，可空"),
          "make_default": field("boolean", "设为默认仓库")
        ], required: ["name", "owner", "repo", "token"])
      ), handler: { _, args in
        let name = try requireString(args, "name")
        let owner = try requireString(args, "owner")
        let repo = try requireString(args, "repo")
        let token = try requireString(args, "token")
        let branch = (args["branch"] as? String) ?? "main"
        let base = (args["base_path"] as? String) ?? ""
        let makeDefault = (args["make_default"] as? Bool) ?? false
        let row = try await MainActor.run { () -> [String: Any] in
          let item = try StorageRegistry.shared.add(name: name, owner: owner, repo: repo,
                                                   branch: branch, basePath: base, token: token)
          if makeDefault { try? StorageRegistry.shared.setDefault(name: item.name) }
          return item.summary
        }
        return row
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_update", title: "修改仓库", summary: "改别名、owner/repo、分支、子目录或轮换 token",
        schema: schema([
          "name": field("string", "原仓库别名"),
          "new_name": field("string", "新别名，可空"),
          "owner": field("string", "新 owner，可空"),
          "repo": field("string", "新仓库名，可空"),
          "branch": field("string", "新分支"),
          "base_path": field("string", "新子目录前缀，传空字符串可清空"),
          "token": field("string", "新 PAT，可空")
        ], required: ["name"])
      ), handler: { _, args in
        let name = try requireString(args, "name")
        let newName = args["new_name"] as? String
        let owner = args["owner"] as? String
        let repo = args["repo"] as? String
        let branch = args["branch"] as? String
        let base = args["base_path"] as? String
        let token = args["token"] as? String
        let result = try await MainActor.run { () -> String in
          try StorageRegistry.shared.update(name: name, newName: newName, owner: owner, repo: repo,
                                           branch: branch, basePath: base, token: token)
          return StorageRegistry.shared.store(named: (newName?.isEmpty == false ? newName! : name))?.name ?? name
        }
        return ["updated": true, "name": result]
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_remove", title: "删除仓库", summary: "移除仓库配置与其 token",
        schema: schema(["name": field("string", "仓库别名")], required: ["name"])
      ), handler: { _, args in
        let name = try requireString(args, "name")
        await MainActor.run { StorageRegistry.shared.remove(name: name) }
        return ["removed": true, "name": name]
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_default", title: "切换默认仓库", summary: "设置默认写入目标",
        schema: schema(["name": field("string", "仓库别名")], required: ["name"])
      ), handler: { _, args in
        let name = try requireString(args, "name")
        try await MainActor.run { try StorageRegistry.shared.setDefault(name: name) }
        return ["default": name]
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_test", title: "测试仓库", summary: "检查 token、权限与默认分支",
        schema: schema(["store": field("string", "仓库别名，默认用当前默认仓库")])
      ), handler: { _, args in
        let name = args["store"] as? String
        let (store, token) = try await MainActor.run { () -> (RepoStore, String) in
          let s = try StorageRegistry.shared.active(named: name)
          return (s, StorageRegistry.shared.token(for: s))
        }
        return try await GitHubStorage.shared.test(store, token: token)
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_ls", title: "列仓库目录", summary: "列 GitHub 仓库某目录",
        schema: schema([
          "store": field("string", "仓库别名，默认用默认仓库"),
          "path": field("string", "目录路径，可空")
        ])
      ), handler: { _, args in
        let name = args["store"] as? String
        let path = (args["path"] as? String) ?? ""
        let (store, token) = try await MainActor.run { () -> (RepoStore, String) in
          let s = try StorageRegistry.shared.active(named: name)
          return (s, StorageRegistry.shared.token(for: s))
        }
        return try await GitHubStorage.shared.list(store, path: path, token: token)
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_read", title: "读仓库文件", summary: "读文件内容（utf8 / base64）",
        schema: schema([
          "store": field("string", "仓库别名"),
          "path": field("string", "文件路径")
        ], required: ["path"])
      ), handler: { _, args in
        let name = args["store"] as? String
        let path = try requireString(args, "path")
        let (store, token) = try await MainActor.run { () -> (RepoStore, String) in
          let s = try StorageRegistry.shared.active(named: name)
          return (s, StorageRegistry.shared.token(for: s))
        }
        return try await GitHubStorage.shared.read(store, path: path, token: token)
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_write", title: "写仓库文件", summary: "提交到默认仓库，可镜像写入多个仓库",
        schema: schema([
          "store": field("string", "主仓库别名，默认用默认仓库"),
          "path": field("string", "文件路径"),
          "content": field("string", "内容，可空"),
          "encoding": field("string", "utf8 或 base64，默认 utf8", ["enum": ["utf8", "base64"]]),
          "message": field("string", "commit message，默认 mcp: update <path>"),
          "mirror": field("array", "镜像仓库别名数组，逐个再提交一次", ["items": ["type": "string"]])
        ], required: ["path"])
      ), handler: { _, args in
        let name = args["store"] as? String
        let path = try requireString(args, "path")
        let content = (args["content"] as? String) ?? ""
        let encoding = (args["encoding"] as? String) ?? "utf8"
        let message = (args["message"] as? String) ?? "mcp: update \(path)"
        let mirrors = (args["mirror"] as? [String]) ?? []
        let data: Data
        if encoding == "base64" {
          guard let d = Data(base64Encoded: content) else { throw StoreError.message("base64 内容无效") }
          data = d
        } else {
          data = Data(content.utf8)
        }
        let (store, token) = try await MainActor.run { () -> (RepoStore, String) in
          let s = try StorageRegistry.shared.active(named: name)
          return (s, StorageRegistry.shared.token(for: s))
        }
        let primary = try await GitHubStorage.shared.write(store, path: path, data: data, message: message, token: token)
        var mirrorResults: [[String: Any]] = []
        for mirrorName in mirrors where mirrorName != store.name {
          do {
            let (m, mt) = try await MainActor.run { () -> (RepoStore, String) in
              let s = try StorageRegistry.shared.active(named: mirrorName)
              return (s, StorageRegistry.shared.token(for: s))
            }
            var row = try await GitHubStorage.shared.write(m, path: path, data: data, message: message, token: mt)
            row["ok"] = true
            mirrorResults.append(row)
          } catch {
            mirrorResults.append(["store": mirrorName, "ok": false, "error": error.localizedDescription])
          }
        }
        return ["primary": primary, "mirrors": mirrorResults]
      }),

      MCPTool(info: MCPToolInfo(
        name: "storage_delete", title: "删仓库文件", summary: "删除并提交",
        schema: schema([
          "store": field("string", "仓库别名"),
          "path": field("string", "文件路径"),
          "message": field("string", "commit message")
        ], required: ["path"])
      ), handler: { _, args in
        let name = args["store"] as? String
        let path = try requireString(args, "path")
        let message = (args["message"] as? String) ?? "mcp: delete \(path)"
        let (store, token) = try await MainActor.run { () -> (RepoStore, String) in
          let s = try StorageRegistry.shared.active(named: name)
          return (s, StorageRegistry.shared.token(for: s))
        }
        return try await GitHubStorage.shared.delete(store, path: path, message: message, token: token)
      }),

      MCPTool(info: MCPToolInfo(
        name: "server_logs", title: "服务日志", summary: "MCP 服务端最近日志",
        schema: schema(["limit": field("integer", "条数，默认 50")])
      ), handler: { service, args in
        let limit: Int = min(max((args["limit"] as? Int) ?? 50, 1), 200)
        return ["entries": Array(service.logs.prefix(limit))]
      }),

      MCPTool(info: MCPToolInfo(
        name: "server_info", title: "服务信息", summary: "端口、令牌指纹、工具数、已处理请求",
        schema: schema([:])
      ), handler: { service, _ in
        [
          "running": service.isRunning,
          "port": service.port,
          "uptime": service.startedAt.map { Int(Date().timeIntervalSince($0)) } ?? 0,
          "requests": service.requests,
          "tool_calls": service.toolCalls,
          "sessions": service.sessions,
          "tools": MCPToolRegistry.shared.tools.count,
          "token_fingerprint": String(service.token.suffix(6)),
          "endpoints": service.endpoints()
        ]
      })
    ] + MCPExtraTools.make() + MCPExtraTools2.make()
  }

  var toolJSON: [[String: Any]] {
    tools.map { t in
      [
        "name": t.info.name,
        "title": t.info.title,
        "description": t.info.summary,
        "inputSchema": t.info.schema
      ]
    }
  }

  func call(_ name: String, args: [String: Any], service: MCPService) async throws -> Any {
    guard let tool: MCPTool = tools.first(where: { $0.info.name == name }) else {
      throw SandboxError(message: "未知工具: \(name)")
    }
    return try await tool.handler(service, args)
  }

  static func pretty(_ value: Any) -> String {
    if let s: String = value as? String { return s }
    if JSONSerialization.isValidJSONObject(value),
       let data: Data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
       let text: String = String(data: data, encoding: .utf8) {
      return text
    }
    return String(describing: value)
  }
}

// MARK: - 基础工具

private func inodeOf(_ path: String) -> Int {
  var info: stat = stat()
  guard stat(path, &info) == 0 else { return 0 }
  return Int(info.st_ino)
}

private func requireString(_ args: [String: Any], _ key: String) throws -> String {
  guard let v: String = args[key] as? String, !v.isEmpty else {
    throw SandboxError(message: "缺少参数: \(key)")
  }
  return v
}

enum DeviceInfo {
  static func snapshot() async throws -> [String: Any] {
    var info: [String: Any] = [:]
    info["machine"] = machine()
    info["bundle_id"] = Bundle.main.bundleIdentifier ?? ""
    info["app_version"] = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
    info["build"] = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? ""
    info["uptime_s"] = Int(ProcessInfo.processInfo.systemUptime)
    info["thermal"] = ProcessInfo.processInfo.thermalState.rawValue
    info["low_power"] = ProcessInfo.processInfo.isLowPowerModeEnabled
    info["processors"] = ProcessInfo.processInfo.processorCount
    info["memory_mb"] = Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
    info["app_group"] = AppGroupRegistry.activeGroup ?? ""
    info["group_container"] = AppGroupRegistry.containerURL?.path ?? ""
    info["home"] = NSHomeDirectory()
    if let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]) {
      info["disk_free_mb"] = Int((values.volumeAvailableCapacityForImportantUsage ?? 0) / 1024 / 1024)
      info["disk_total_mb"] = Int((values.volumeTotalCapacity ?? 0) / 1024 / 1024)
    }
    let device: [String: Any] = await MainActor.run {
      let d: UIDevice = UIDevice.current
      d.isBatteryMonitoringEnabled = true
      return [
        "name": d.name,
        "model": d.model,
        "system": "\(d.systemName) \(d.systemVersion)",
        "battery": Double(d.batteryLevel),
        "battery_state": d.batteryState.rawValue
      ]
    }
    for (k, v) in device { info[k] = v }
    return info
  }

  static func machine() -> String {
    var systemInfo: utsname = utsname()
    uname(&systemInfo)
    let mirror: Mirror = Mirror(reflecting: systemInfo.machine)
    var identifier: String = ""
    for child in mirror.children {
      guard let value = child.value as? Int8, value != 0 else { continue }
      identifier.append(Character(UnicodeScalar(UInt8(value))))
    }
    return identifier
  }
}

enum FSTools {
  static func list(path: String, depth: Int) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let root: String = fs.normalize(path)
    try fs.ensure(root)
    var items: [[String: Any]] = []
    var total: Int = 0
    func walk(_ dir: String, _ level: Int) {
      guard level <= depth, items.count < 500 else { return }
      let names: [String] = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.sorted() ?? []
      total += names.count
      for name in names {
        guard items.count < 500 else { return }
        let full: String = (dir as NSString).appendingPathComponent(name)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: full, isDirectory: &isDir) else { continue }
        let attrs: [FileAttributeKey: Any] = (try? FileManager.default.attributesOfItem(atPath: full)) ?? [:]
        let size: Int64 = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime: Date? = attrs[.modificationDate] as? Date
        items.append([
          "name": name,
          "path": full,
          "dir": isDir.boolValue,
          "size": size,
          "mtime": mtime.map { Int($0.timeIntervalSince1970) } ?? 0
        ])
        if isDir.boolValue && level < depth { walk(full, level + 1) }
      }
    }
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: root, isDirectory: &isDir) else {
      throw SandboxError(message: "路径不存在: \(root)")
    }
    if isDir.boolValue {
      walk(root, 1)
    } else {
      items.append(["name": (root as NSString).lastPathComponent, "path": root, "dir": false])
    }
    return ["path": root, "count": items.count, "total": total, "entries": items]
  }

  static func stat(path: String) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let p: String = fs.normalize(path)
    try fs.ensure(p)
    guard FileManager.default.fileExists(atPath: p) else {
      throw SandboxError(message: "路径不存在: \(p)")
    }
    let attrs: [FileAttributeKey: Any] = try FileManager.default.attributesOfItem(atPath: p)
    var isDir: ObjCBool = false
    _ = FileManager.default.fileExists(atPath: p, isDirectory: &isDir)
    return [
      "path": p,
      "inode": inodeOf(p),
      "dir": isDir.boolValue,
      "size": (attrs[.size] as? NSNumber)?.int64Value ?? 0,
      "owner": (attrs[.ownerAccountName] as? String) ?? "",
      "group": (attrs[.groupOwnerAccountName] as? String) ?? "",
      "permissions": (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0,
      "created": (attrs[.creationDate] as? Date).map { Int($0.timeIntervalSince1970) } ?? 0,
      "modified": (attrs[.modificationDate] as? Date).map { Int($0.timeIntervalSince1970) } ?? 0,
      "symlink": (attrs[.type] as? String) == "NSFileTypeSymbolicLink"
    ]
  }

  static func read(path: String, offset: Int, limit: Int, encoding: String) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let p: String = fs.normalize(path)
    try fs.ensure(p)
    let handle: FileHandle
    do {
      handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: p))
    } catch {
      throw SandboxError(message: "打开失败: \(error.localizedDescription)")
    }
    defer { try? handle.close() }
    let size: UInt64 = (try? handle.seekToEnd()) ?? 0
    let start: Int = max(0, offset)
    let count: Int = min(max(1, limit), 4 * 1024 * 1024)
    try handle.seek(toOffset: UInt64(start))
    let data: Data = (try? handle.read(upToCount: count)) ?? Data()
    let truncated: Bool = Int(size) > start + data.count
    var out: [String: Any] = [
      "path": p,
      "size": Int(size),
      "offset": start,
      "bytes": data.count,
      "truncated": truncated
    ]
    if encoding == "base64" {
      out["encoding"] = "base64"
      out["content"] = data.base64EncodedString()
    } else {
      out["encoding"] = "utf8"
      out["content"] = String(data: data, encoding: .utf8) ?? ""
      if String(data: data, encoding: .utf8) == nil { out["content"] = data.base64EncodedString(); out["encoding"] = "base64(fallback)" }
    }
    return out
  }

  static func write(path: String, content: String, encoding: String, append: Bool, createDirs: Bool) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let p: String = fs.normalize(path)
    let dir: String = (p as NSString).deletingLastPathComponent
    if createDirs { try fs.ensure(dir) } else { try fs.ensure(p) }
    if createDirs {
      try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }
    let data: Data? = encoding == "base64" ? Data(base64Encoded: content) : content.data(using: .utf8)
    guard let payload: Data = data else { throw SandboxError(message: "内容编码失败") }
    if append {
      if !FileManager.default.fileExists(atPath: p) {
        try payload.write(to: URL(fileURLWithPath: p), options: .atomic)
      } else {
        let handle: FileHandle = try FileHandle(forWritingTo: URL(fileURLWithPath: p))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: payload)
      }
    } else {
      try payload.write(to: URL(fileURLWithPath: p), options: .atomic)
    }
    return ["path": p, "bytes": payload.count, "appended": append]
  }

  static func mkdir(path: String) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let p: String = fs.normalize(path)
    try fs.ensure((p as NSString).deletingLastPathComponent)
    try FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: true)
    return ["created": true, "path": p]
  }

  static func move(from: String, to: String) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let a: String = fs.normalize(from)
    let b: String = fs.normalize(to)
    try fs.ensure(a)
    try fs.ensure((b as NSString).deletingLastPathComponent)
    try FileManager.default.moveItem(atPath: a, toPath: b)
    return ["moved": true, "from": a, "to": b]
  }

  static func delete(path: String, recursive: Bool) throws -> [String: Any] {
    let fs: SandboxFS = SandboxFS.shared
    let p: String = fs.normalize(path)
    let protected: [String] = ["/", "/var", "/var/mobile", "/System", "/usr", "/bin", "/etc", "/private"] + SandboxFS.escapeRoots
    guard !protected.contains(p), p.split(separator: "/").count >= 4 else {
      throw SandboxError(message: "拒绝删除受保护路径: \(p)")
    }
    try fs.ensure(p)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir) else {
      throw SandboxError(message: "路径不存在: \(p)")
    }
    if isDir.boolValue && !recursive {
      throw SandboxError(message: "目标是目录，需要 recursive=true")
    }
    try FileManager.default.removeItem(atPath: p)
    return ["deleted": true, "path": p, "recursive": recursive]
  }
}
