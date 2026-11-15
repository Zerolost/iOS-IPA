import Foundation

// 一次「投递单元」：介绍文字在前，文件在后
struct DeliveryBundle {
  var introText: String
  var files: [BundleFile]
  var title: String
  var volume: String
  var isUpdate: Bool

  struct BundleFile {
    let path: URL
    let name: String
    let size: Int
  }
}

// 文件与介绍配对 / 压缩包解压 / 连载更新判定
@MainActor
final class BundlePlanner {
  private let configStore: ConfigStore
  private let works: WorkStore
  private let archives: ArchiveService

  // 待配对的介绍（按 chat 分组，等文件到来）
  private var pendingIntro: [Int64: PendingIntro] = [:]

  struct PendingIntro {
    let text: String
    let title: String
    let destinationId: String?
    let chatId: Int64
    let messageId: Int
    let createdAt: Date
  }

  init(configStore: ConfigStore, works: WorkStore, archives: ArchiveService) {
    self.configStore = configStore
    self.works = works
    self.archives = archives
  }

  // MARK: - 介绍缓冲

  func holdIntro(text: String, title: String, destinationId: String?, msg: TGMessage) {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    pendingIntro[msg.chat.id] = PendingIntro(
      text: text, title: title, destinationId: destinationId,
      chatId: msg.chat.id, messageId: msg.messageId, createdAt: Date())
  }

  func takeIntro(chatId: Int64) -> PendingIntro? {
    guard let p: PendingIntro = pendingIntro[chatId] else { return nil }
    let age: TimeInterval = Date().timeIntervalSince(p.createdAt)
    pendingIntro[chatId] = nil
    // 超过配置窗口的介绍不再配对
    let limit: TimeInterval = TimeInterval(max(10, configStore.config.archive.introWaitSeconds))
    return age <= limit ? p : nil
  }

  func introAge(chatId: Int64) -> TimeInterval? {
    guard let p: PendingIntro = pendingIntro[chatId] else { return nil }
    return Date().timeIntervalSince(p.createdAt)
  }

  func clearIntro(chatId: Int64) {
    pendingIntro[chatId] = nil
  }

  // MARK: - 压缩包

  struct PreparedArchive {
    let files: [DeliveryBundle.BundleFile]
    let password: String?
    let names: [String]
  }

  func prepareArchive(fileURL: URL, fileName: String, extraPassword: String?) throws -> PreparedArchive {
    let result: (dir: URL, password: String?) = try archives.extract(
      archiveURL: fileURL, fileName: fileName, extraPassword: extraPassword)

    let fm: FileManager = .default
    guard let en: FileManager.DirectoryEnumerator = fm.enumerator(at: result.dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
      throw ArchiveService.ArchiveError.empty
    }
    var found: [DeliveryBundle.BundleFile] = []
    var total: Int = 0
    while let item: URL = en.nextObject() as? URL {
      let values: URLResourceValues = (try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])) ?? URLResourceValues()
      guard values.isRegularFile == true else { continue }
      let name: String = item.path.replacingOccurrences(of: result.dir.path + "/", with: "")
      let size: Int = values.fileSize ?? 0
      // 跳过 macOS 元数据
      if name.hasPrefix("__MACOSX") || item.lastPathComponent.hasPrefix("._") { continue }
      found.append(DeliveryBundle.BundleFile(path: item, name: name, size: size))
      total += size
    }

    let cfg: ArchiveConfig = configStore.config.archive
    guard !found.isEmpty else { throw ArchiveService.ArchiveError.empty }
    guard found.count <= cfg.maxFileCount else {
      throw ArchiveService.ArchiveError.tooLarge("压缩包内文件过多（\(found.count) > \(cfg.maxFileCount)）")
    }
    guard total <= cfg.maxTotalMB * 1024 * 1024 else {
      throw ArchiveService.ArchiveError.tooLarge("解压后体积过大（\(total / 1024 / 1024)MB）")
    }
    return PreparedArchive(files: found.sorted { $0.name < $1.name }, password: result.password, names: found.map(\.name))
  }

  // 解压后重新打包（避免逐条刷屏）
  func repackIfNeeded(_ files: [DeliveryBundle.BundleFile], baseName: String) throws -> DeliveryBundle.BundleFile {
    guard configStore.config.archive.repackToZip, files.count > 1 else {
      guard let first: DeliveryBundle.BundleFile = files.first else {
        throw ArchiveService.ArchiveError.empty
      }
      return first
    }
    let zipped: URL = try archives.repack(files.map(\.path), baseName: baseName)
    let size: Int = (try? zipped.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    return DeliveryBundle.BundleFile(path: zipped, name: "\(baseName).zip", size: size)
  }

  // MARK: - 标题 / 卷章 / 更新判定

  struct Plan {
    let title: String
    let volume: String
    let isUpdate: Bool
    let introText: String
  }

  func plan(workTitle hint: String, volume: String, fileName: String, intro: PendingIntro?) -> Plan {
    let parsed: ContentCleaner.FileInfo = ContentCleaner.parseFileName(fileName)
    let title: String = !hint.isEmpty ? hint : (intro?.title ?? parsed.workTitle)
    let vol: String = volume.isEmpty ? parsed.volume : volume
    let existing: WorkProfile? = works.find(title)

    var isUpdate: Bool = false
    var introText: String = intro?.text ?? ""

    if let existing, existing.introMessageId != nil {
      isUpdate = true
      // 引用之前的介绍，并标注更新章节
      let mark: String = vol.isEmpty ? "已更新" : "\(vol)已更新"
      introText = "📚 \(existing.title) · \(mark)"
      if !existing.lastVolume.isEmpty && existing.lastVolume != vol && !vol.isEmpty {
        introText += "（上次：\(existing.lastVolume)）"
      }
    }
    return Plan(title: title, volume: vol, isUpdate: isUpdate, introText: introText)
  }

  func remember(title: String, volume: String, destinationId: String, chatId: Int64, introMessageId: Int?) {
    if let existing: WorkProfile = works.find(title) {
      works.touch(id: existing.id, volume: volume)
      if let mid = introMessageId {
        works.recordIntro(title: existing.title, destinationId: destinationId, chatId: chatId, messageId: mid)
      }
    } else {
      works.recordIntro(title: title, destinationId: destinationId, chatId: chatId, messageId: introMessageId ?? 0)
      if let created: WorkProfile = works.find(title) {
        works.touch(id: created.id, volume: volume, fileDelta: 0)
      }
    }
  }
}
