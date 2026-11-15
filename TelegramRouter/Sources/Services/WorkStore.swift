import Foundation

// 作品档案：记录「介绍」与后续文件更新，用于自动补「第 N 卷已更新」
@MainActor
final class WorkStore: ObservableObject {
  @Published private(set) var works: [WorkProfile] = []
  private let url: URL

  init() {
    let dir: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    url = dir.appendingPathComponent("router-works.json")
    if let data: Data = try? Data(contentsOf: url),
       let saved: [WorkProfile] = try? JSONDecoder().decode([WorkProfile].self, from: data) {
      works = saved
    }
  }

  private func persist() {
    guard let data: Data = try? JSONEncoder().encode(works) else { return }
    try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  func upsert(_ work: WorkProfile) {
    if let i: Int = works.firstIndex(where: { $0.id == work.id }) {
      works[i] = work
    } else {
      works.append(work)
    }
    persist()
  }

  func recordIntro(title: String, destinationId: String, chatId: Int64, messageId: Int) {
    let key: String = normalize(title)
    if let i: Int = works.firstIndex(where: { normalize($0.title) == key && $0.destinationId == destinationId }) {
      works[i].introChatId = chatId
      works[i].introMessageId = messageId
      works[i].updatedAt = Date()
    } else {
      works.append(WorkProfile(title: title, destinationId: destinationId, introMessageId: messageId, introChatId: chatId))
    }
    persist()
  }

  func find(_ name: String) -> WorkProfile? {
    let key: String = normalize(name)
    guard !key.isEmpty else { return nil }
    if let exact: WorkProfile = works.first(where: { normalize($0.title) == key }) { return exact }
    return works.first { w in
      let t: String = normalize(w.title)
      return !t.isEmpty && (key.contains(t) || t.contains(key))
    }
  }

  func touch(id: String, volume: String, fileDelta: Int = 1) {
    guard let i: Int = works.firstIndex(where: { $0.id == id }) else { return }
    works[i].updatedAt = Date()
    if !volume.isEmpty { works[i].lastVolume = volume }
    works[i].fileCount += fileDelta
    persist()
  }

  func remove(id: String) {
    works.removeAll { $0.id == id }
    persist()
  }

  // 去掉空白、标点、常见后缀后比较
  func normalize(_ s: String) -> String {
    var t: String = s.lowercased()
    t = t.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
    t = t.replacingOccurrences(of: #"[·・\-_—–\.,，。、:：;；'"“”‘’!！?？()（）\[\]【】《》<>/\\|]"#, with: "", options: .regularExpression)
    t = t.replacingOccurrences(of: #"(?i)(epub|txt|azw3|mobi|pdf|zip|rar|7z)$"#, with: "", options: .regularExpression)
    return t
  }
}
