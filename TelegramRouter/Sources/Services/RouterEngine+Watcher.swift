import Foundation
import UIKit

// MARK: - 连载更新 / 频道监听

@MainActor
extension RouterEngine {

  // /update on|off|list —— 之后的文件会引用旧介绍并标注「第 N 卷已更新」
  func toggleUpdate(arg: String, msg: TGMessage, config: RouterConfig) async {
    let v: String = arg.lowercased()
    if v == "off" || v == "关" {
      updateModeChats.remove(msg.chat.id)
      await reply("已关闭更新模式，之后发文件按新作品处理。", to: msg, config: config)
      return
    }
    if v == "list" || v == "列表" {
      let list: String = works.works.isEmpty ? "（暂无作品）" : works.works.map { w in
        "· \(w.title)\(w.lastVolume.isEmpty ? "" : " · 上次 \(w.lastVolume)") · \(w.fileCount) 文件"
      }.joined(separator: "\n")
      await reply("作品档案 \(works.works.count) 部：\n\(list)", to: msg, config: config)
      return
    }
    if v.isEmpty {
      updateModeChats.insert(msg.chat.id)
      let known: String = works.works.isEmpty
        ? "（还没有作品档案，先发一次介绍 + 文件）"
        : works.works.prefix(5).map { "· \($0.title)" }.joined(separator: "\n")
      await reply("""
      已开启更新模式 📚

      现在把更新的文件发给我即可：
      · 文件名带「第3卷 / 第12章 / vol.3」会自动识别
      · 我会引用之前那部作品的介绍，并写上「第 N 卷已更新」

      已收录：
      \(known)

      /update off 关闭
      """, to: msg, config: config)
      return
    }
    let parts: [String] = arg.components(separatedBy: CharacterSet(charactersIn: " ,，"))
    let name: String = parts.first ?? arg
    let volume: String = parts.dropFirst().joined(separator: " ")
    if let work: WorkProfile = works.find(name) {
      works.touch(id: work.id, volume: volume.isEmpty ? work.lastVolume : volume, fileDelta: 0)
      updateModeChats.insert(msg.chat.id)
      await reply("已标记「\(work.title)」\(volume.isEmpty ? "为更新" : "更新到 \(volume)")，接下来发文件即可。", to: msg, config: config)
    } else {
      await reply("没有找到作品「\(name)」。先发一次它的介绍或文件建立档案。", to: msg, config: config)
    }
  }

  // /watch @频道 [目标序号] —— 公开频道无需 Bot 加入
  func handleWatch(arg: String, msg: TGMessage, config: RouterConfig) async {
    let parts: [String] = arg.split(separator: " ").map(String.init)
    guard let raw: String = parts.first, !raw.isEmpty else {
      let lines: [String] = config.watchers.isEmpty ? ["（暂无监听）"] : config.watchers.map { w -> String in
        let destName: String = config.destinations.first(where: { $0.id == w.destinationId })?.name ?? "已删除目标"
        return "· \(w.title.isEmpty ? w.channel : w.title) → \(destName)\(w.enabled ? "" : "（暂停）")"
      }
      await reply("""
      用法：/watch @频道名 [目标序号]

      公开频道无需把 Bot 加进去，直接监听。
      当前监听 \(config.watchers.count) 个：
      \(lines.joined(separator: "\n"))
      """, to: msg, config: config)
      return
    }

    let channel: String = raw
      .replacingOccurrences(of: "@", with: "")
      .replacingOccurrences(of: "https://t.me/", with: "")
      .replacingOccurrences(of: "t.me/", with: "")
      .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))

    let test: [ChannelWatcher.Post] = await watcher.fetchPosts(channel: channel, limit: 1)
    guard !test.isEmpty else {
      await reply("无法读取 @\(channel)。\n\n公开频道才能这样监听；私有频道需要把 Bot 设为频道管理员。", to: msg, config: config)
      return
    }

    let targets: [Destination] = config.destinations.filter(\.enabled)
    var picked: Destination? = targets.first
    if parts.count > 1, let idx: Int = Int(parts[1]), idx >= 1, idx <= targets.count {
      picked = targets[idx - 1]
    }
    guard let dest: Destination = picked else {
      await reply("还没有目标，先绑定一个再监听频道。", to: msg, config: config)
      return
    }

    var cfg: RouterConfig = config
    if cfg.watchers.contains(where: { $0.channel.lowercased() == channel.lowercased() }) {
      await reply("已经在监听 @\(channel) 了。", to: msg, config: config)
      return
    }
    var w: Watcher = Watcher()
    w.channel = channel
    w.title = channel
    w.destinationId = dest.id
    w.enabled = true
    w.stripLinks = true
    w.dropPromo = true
    w.lastSeenMessageId = test.last?.messageId ?? 0
    cfg.watchers.append(w)
    configStore.config = cfg
    configStore.saveNow()
    startWatchLoop()

    await reply("""
    ✅ 开始监听 @\(channel)
    投递到：\(dest.routeLabel)
    从消息 id \(w.lastSeenMessageId) 之后开始转发

    转发时自动：
    · 去掉链接 / @提及 / #话题
    · 过滤纯推广内容
    """, to: msg, config: config)
    logs.add("开始监听频道 @\(channel) → \(dest.routeLabel)", level: "ok")
  }

  func unwatch(arg: String, msg: TGMessage, config: RouterConfig) async {
    let target: String = arg.replacingOccurrences(of: "@", with: "").trimmingCharacters(in: .whitespaces).lowercased()
    guard !target.isEmpty else {
      await reply("用法：/unwatch 频道名", to: msg, config: config)
      return
    }
    var cfg: RouterConfig = config
    let before: Int = cfg.watchers.count
    cfg.watchers.removeAll { $0.channel.lowercased() == target }
    configStore.config = cfg
    configStore.saveNow()
    await reply(before == cfg.watchers.count ? "没有在监听 \(target)。" : "已停止监听 \(target)。", to: msg, config: config)
  }

  func startWatchLoop() {
    guard watchTask == nil else { return }
    watchWatch &+= 1
    let epoch: Int = watchWatch
    watchTask = Task { [weak self] in
      while !Task.isCancelled {
        guard let self, WatcherDeliveryPolicy.isCurrent(generation: self.watchWatch, expected: epoch) else { return }
        await self.pollWatchers(epoch: epoch)
        try? await Task.sleep(for: .seconds(120))
      }
    }
  }

  func stopWatchLoop() {
    watchWatch &+= 1
    watchTask?.cancel()
    watchTask = nil
  }

  func pollWatchers() async {
    await pollWatchers(epoch: watchWatch)
  }

  private func pollWatchers(epoch: Int) async {
    let cfg: RouterConfig = configStore.config
    guard WatcherDeliveryPolicy.isCurrent(generation: watchWatch, expected: epoch), !cfg.watchers.isEmpty else { return }
    for w: Watcher in cfg.watchers {
      guard WatcherDeliveryPolicy.isCurrent(generation: watchWatch, expected: epoch), w.enabled else { continue }
      let posts: [ChannelWatcher.Post] = await watcher.fetchPosts(channel: w.channel, limit: 20)
      guard WatcherDeliveryPolicy.isCurrent(generation: watchWatch, expected: epoch), !posts.isEmpty else { continue }
      let currentWatcher: Watcher = configStore.config.watchers.first(where: { $0.id == w.id }) ?? w
      let fresh: [ChannelWatcher.Post] = posts.filter { $0.messageId > currentWatcher.lastSeenMessageId }.sorted { $0.messageId < $1.messageId }
      guard !fresh.isEmpty else { continue }
      guard let dest: Destination = configStore.config.destinations.first(where: { $0.id == currentWatcher.destinationId && $0.enabled }) else { continue }
      let currentConfig: RouterConfig = configStore.config
      var deliveredIds: [Int] = []
      for p: ChannelWatcher.Post in fresh {
        guard WatcherDeliveryPolicy.isCurrent(generation: watchWatch, expected: epoch),
              configStore.config.watchers.contains(where: { $0.id == w.id && $0.enabled }) else { return }
        guard await forwardPost(p, from: currentWatcher, to: dest, config: currentConfig) else { break }
        deliveredIds.append(p.messageId)
      }
      guard !deliveredIds.isEmpty, WatcherDeliveryPolicy.isCurrent(generation: watchWatch, expected: epoch) else { continue }
      var updated: RouterConfig = configStore.config
      guard let index: Int = updated.watchers.firstIndex(where: { $0.id == w.id }) else { continue }
      updated.watchers[index].lastSeenMessageId = max(updated.watchers[index].lastSeenMessageId, deliveredIds.max() ?? updated.watchers[index].lastSeenMessageId)
      configStore.config = updated
      configStore.saveNow()
    }
  }

  func forwardPost(_ post: ChannelWatcher.Post, from w: Watcher, to dest: Destination, config: RouterConfig) async -> Bool {
    let cleaned: ContentCleaner.CleanResult = ContentCleaner.clean(post.text, filter: config.filters)
    if cleaned.isPromo {
      logs.add("已过滤推广: @\(w.channel) #\(post.messageId)", level: "info")
      return true
    }
    var body: String = cleaned.text
    if body.isEmpty && !post.hasMedia { return true }
    if body.isEmpty { body = "［图片/附件］" }
    if body.count > 4000 { body = String(body.prefix(4000)) + "…" }
    let header: String = (w.title.isEmpty || w.title == w.channel) ? "📡 @\(w.channel)" : "📡 \(w.title)"
    do {
      _ = try await api.sendMessage(
        token: config.botToken, chatId: dest.chatId, thread: dest.kind, threadId: dest.threadId,
        text: "\(header)\n\n\(body)")
      logs.add("监听转发: @\(w.channel) #\(post.messageId)\(cleaned.removedLinks > 0 ? " · 去链接 \(cleaned.removedLinks)" : "")", level: "ok")
      return true
    } catch {
      logs.add("监听转发失败: \(error.localizedDescription)", level: "error")
      return false
    }
  }
}
