import Foundation

final class GroupAIStore {
  let directory: URL
  private(set) var records: [Int64: GroupAIRecord] = [:]
  private let encoder: JSONEncoder = JSONEncoder()
  private let decoder: JSONDecoder = JSONDecoder()

  init(directory: URL) throws {
    self.directory = directory
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let urls: [URL] = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    for url: URL in urls where url.lastPathComponent.hasPrefix("group-") && url.pathExtension == "json" {
      let record: GroupAIRecord = try decoder.decode(GroupAIRecord.self, from: Data(contentsOf: url))
      guard url.lastPathComponent == "group-\(record.chatId).json", records[record.chatId] == nil else {
        throw GroupAIError.invalid("群聊存储标识无效，已停止加载以保护现有记录")
      }
      records[record.chatId] = record
    }
  }

  func save(_ record: GroupAIRecord) throws {
    let data: Data = try encoder.encode(record)
    try write(data, to: directory.appendingPathComponent("group-\(record.chatId).json"))
    records[record.chatId] = record
  }

  @discardableResult
  func ingest(_ event: GroupAIEvent) throws -> Bool {
    guard var record: GroupAIRecord = records[event.chatId], record.bound else { return false }
    if record.observedMessageIds.contains(event.messageId) { return false }
    let archive: URL = directory.appendingPathComponent("archive-\(event.chatId)", isDirectory: true)
    try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
    let url: URL = archive.appendingPathComponent("\(event.messageId).json")
    if FileManager.default.fileExists(atPath: url.path) {
      let saved: GroupAIEvent = try decoder.decode(GroupAIEvent.self, from: Data(contentsOf: url))
      guard saved.chatId == event.chatId, saved.messageId == event.messageId,
            saved.text == event.text, saved.senderId == event.senderId else {
        throw GroupAIError.invalid("消息标识冲突；拒绝覆盖群聊原始记录")
      }
    } else {
      try write(encoder.encode(event), to: url)
    }
    _ = try record.append(event)
    try save(record)
    return true
  }

  private func write(_ data: Data, to url: URL) throws {
    #if os(iOS)
    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    #else
    try data.write(to: url, options: .atomic)
    #endif
  }
}
