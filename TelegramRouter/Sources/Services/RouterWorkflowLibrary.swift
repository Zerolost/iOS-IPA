import Foundation

struct RouterWorkflowInstall: Identifiable, Sendable {
  let id: String
  let pack: RouterWorkflowPack
  let chatIds: Set<Int64>
  let enabled: Bool
  let data: Data
}

@MainActor
final class RouterWorkflowLibrary {
  private struct Document: Codable {
    let version: Int
    var packs: [StoredPack]
  }

  private struct StoredPack: Codable {
    let id: String
    var data: Data
    var chatIds: [Int64]
    var enabled: Bool
    var quotas: [String: Quota]
  }

  private struct Quota: Codable {
    var day: String?
    var dailyCount: Int
    var lastReservation: Date?
    var flowReservations: [String: Date]
  }

  private static let filename: String = "router-workflow-library-v1.json"
  private static let maximumPackBytes: Int = 256 * 1024
  private static let maximumLibraryBytes: Int = 16 * 1024 * 1024
  private static let minimumTimestamp: TimeInterval = -62_135_596_800
  private static let maximumTimestamp: TimeInterval = 253_402_300_799

  private let directory: URL
  private let fileURL: URL
  private let schemaData: Data
  private var storedPacks: [StoredPack]
  private(set) var installs: [RouterWorkflowInstall]
  var onConfigurationChange: (@MainActor () -> Void)?

  init(directory: URL, schemaData: Data) throws {
    self.directory = directory
    self.fileURL = directory.appendingPathComponent(Self.filename, isDirectory: false)
    self.schemaData = schemaData
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    if FileManager.default.fileExists(atPath: fileURL.path) {
      let data: Data = try Data(contentsOf: fileURL)
      guard data.count <= Self.maximumLibraryBytes else {
        throw RouterWorkflowLibraryError.invalid("插件库文件超过安全上限；原文件已保留。")
      }
      let document: Document
      do {
        document = try JSONDecoder().decode(Document.self, from: data)
      } catch {
        throw RouterWorkflowLibraryError.invalid("插件库文件损坏；为保护已有数据，未覆盖原文件。")
      }
      guard document.version == 1 else {
        throw RouterWorkflowLibraryError.invalid("插件库版本不受支持；原文件已保留。")
      }
      var seen: Set<String> = []
      for stored: StoredPack in document.packs {
        guard seen.insert(stored.id).inserted,
              stored.data.count <= Self.maximumPackBytes else {
          throw RouterWorkflowLibraryError.invalid("插件库包含重复 ID 或超限的原始包；原文件已保留。")
        }
        let pack: RouterWorkflowPack = try Self.parse(stored.data, schemaData: schemaData)
        guard pack.id == stored.id,
              !stored.enabled || !stored.chatIds.isEmpty,
              stored.chatIds.allSatisfy({ $0 != 0 }),
              Set(stored.chatIds).count == stored.chatIds.count else {
          throw RouterWorkflowLibraryError.invalid("插件库授权记录与原始包不一致；原文件已保留。")
        }
        try Self.validate(quotas: stored.quotas, pack: pack)
      }
      storedPacks = document.packs
    } else {
      storedPacks = []
    }
    installs = try Self.makeInstalls(storedPacks, schemaData: schemaData)
  }

  @discardableResult
  func importPack(_ data: Data) throws -> String {
    let pack: RouterWorkflowPack = try Self.parse(data, schemaData: schemaData)
    var next: [StoredPack] = storedPacks
    if let index: Int = next.firstIndex(where: { $0.id == pack.id }) {
      next[index].data = data
      next[index].chatIds = []
      next[index].enabled = false
      let validFlowIds: Set<String> = Set(pack.workflows.map(\.id))
      let quotaKeys: [String] = Array(next[index].quotas.keys)
      for key: String in quotaKeys {
        if var quota: Quota = next[index].quotas[key] {
          if let reservation: Date = quota.lastReservation {
            quota.day = pack.local(reservation).day
          }
          quota.flowReservations = quota.flowReservations.filter { validFlowIds.contains($0.key) }
          next[index].quotas[key] = quota
        }
      }
    } else {
      next.append(StoredPack(id: pack.id, data: data, chatIds: [], enabled: false, quotas: [:]))
    }
    try persist(next)
    storedPacks = next
    installs = try Self.makeInstalls(next, schemaData: schemaData)
    onConfigurationChange?()
    return pack.id
  }

  func setApproval(id: String, chatIds: Set<Int64>, enabled: Bool) throws {
    guard let index: Int = storedPacks.firstIndex(where: { $0.id == id }) else {
      throw RouterWorkflowLibraryError.invalid("找不到此插件。")
    }
    guard chatIds.allSatisfy({ $0 != 0 }), !enabled || !chatIds.isEmpty else {
      throw RouterWorkflowLibraryError.invalid("启用插件前须至少选择一个本机已绑定群。")
    }
    var next: [StoredPack] = storedPacks
    next[index].chatIds = chatIds.sorted()
    next[index].enabled = enabled
    try persist(next)
    storedPacks = next
    installs = try Self.makeInstalls(next, schemaData: schemaData)
    onConfigurationChange?()
  }

  func exportData(id: String) throws -> Data {
    guard let install: RouterWorkflowInstall = installs.first(where: { $0.id == id }) else {
      throw RouterWorkflowLibraryError.invalid("找不到此插件。")
    }
    return install.data
  }

  func reserve(id: String, chatId: Int64, flowId: String, at: Date, slot: String? = nil) throws -> Bool {
    guard Self.validDate(at),
          let index: Int = storedPacks.firstIndex(where: { $0.id == id }),
          storedPacks[index].enabled,
          storedPacks[index].chatIds.contains(chatId) else { return false }
    let pack: RouterWorkflowPack = try Self.parse(storedPacks[index].data, schemaData: schemaData)
    guard pack.workflows.contains(where: { $0.id == flowId }) else { return false }
    let local: (day: String, clock: String, weekday: Int) = pack.local(at)
    guard !pack.quiet(at: local.clock) else { return false }
    let key: String = String(chatId)
    var next: [StoredPack] = storedPacks
    var quota: Quota = next[index].quotas[key] ?? Quota(day: nil, dailyCount: 0, lastReservation: nil, flowReservations: [:])
    if let last: Date = quota.lastReservation {
      guard at >= last, at.timeIntervalSince(last) >= Double(pack.limits.cooldownSeconds) else { return false }
    }
    if let previousDay: String = quota.day {
      guard local.day >= previousDay else { return false }
      if local.day > previousDay {
        quota.day = local.day
        quota.dailyCount = 0
      }
    } else {
      quota.day = local.day
    }
    guard quota.dailyCount < pack.limits.dailyRuns else { return false }
    if slot != nil, let reservedAt: Date = quota.flowReservations[flowId], pack.local(reservedAt).day == local.day {
      return false
    }
    quota.dailyCount += 1
    quota.lastReservation = at
    if slot != nil { quota.flowReservations[flowId] = at }
    next[index].quotas[key] = quota
    try persist(next)
    storedPacks = next
    return true
  }

  private func persist(_ packs: [StoredPack]) throws {
    let document: Document = Document(version: 1, packs: packs)
    let encoder: JSONEncoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let data: Data = try encoder.encode(document)
    guard data.count <= Self.maximumLibraryBytes else {
      throw RouterWorkflowLibraryError.invalid("插件库超过安全上限，未保存更改。")
    }
    try data.write(to: fileURL, options: .atomic)
  }

  private static func parse(_ data: Data, schemaData: Data) throws -> RouterWorkflowPack {
    guard data.count <= maximumPackBytes else {
      throw RouterWorkflowLibraryError.invalid("插件文件超过 256 KiB。")
    }
    return try RouterWorkflowPack.parse(data, schema: schemaData)
  }

  private static func makeInstalls(_ packs: [StoredPack], schemaData: Data) throws -> [RouterWorkflowInstall] {
    try packs.map { stored in
      let pack: RouterWorkflowPack = try parse(stored.data, schemaData: schemaData)
      return RouterWorkflowInstall(id: stored.id, pack: pack, chatIds: Set(stored.chatIds), enabled: stored.enabled, data: stored.data)
    }
  }

  private static func validate(quotas: [String: Quota], pack: RouterWorkflowPack) throws {
    let validFlowIds: Set<String> = Set(pack.workflows.map(\.id))
    for (key, quota): (String, Quota) in quotas {
      let validDay: Bool
      if let reservation: Date = quota.lastReservation {
        validDay = validDate(reservation) && quota.day == pack.local(reservation).day && quota.dailyCount > 0
      } else {
        validDay = quota.day == nil && quota.dailyCount == 0
      }
      guard let chatId: Int64 = Int64(key), chatId != 0, String(chatId) == key,
            (0...200).contains(quota.dailyCount), validDay,
            quota.flowReservations.keys.allSatisfy({ validFlowIds.contains($0) }),
            quota.flowReservations.values.allSatisfy({ validDate($0) }),
            quota.flowReservations.values.allSatisfy({ $0 <= (quota.lastReservation ?? .distantPast) }) else {
        throw RouterWorkflowLibraryError.invalid("插件配额记录无效；原文件已保留。")
      }
    }
  }

  private static func validDate(_ date: Date) -> Bool {
    let timestamp: TimeInterval = date.timeIntervalSince1970
    return timestamp.isFinite && (minimumTimestamp...maximumTimestamp).contains(timestamp)
  }
}

enum RouterWorkflowLibraryError: LocalizedError {
  case invalid(String)

  var errorDescription: String? {
    switch self {
    case .invalid(let message): return message
    }
  }
}
