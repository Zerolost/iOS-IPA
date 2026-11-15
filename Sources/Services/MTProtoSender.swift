import Foundation

// 用个人账号发送：TDLib 通道，转发时抹掉来源（同 tgfile 的 send_copy/drop_author），并过自适应闸门
@MainActor
final class MTProtoSender {
  private weak var account: MTProtoAccount?
  private let configStore: ConfigStore

  init(account: MTProtoAccount, configStore: ConfigStore) {
    self.account = account
    self.configStore = configStore
  }

  var available: Bool { account?.isReady == true }

  enum SendError: Error {
    case notReady
    var message: String { "个人账号未登录（设置 → 个人账号）" }
  }

  private func gate(_ dest: Destination, bytes: Int) async throws -> MTProtoAccount {
    guard let account, account.isReady else { throw SendError.notReady }
    await AdaptiveSendGate.shared.update(configStore.config.pacing)
    _ = await AdaptiveSendGate.shared.acquire(key: "mtproto:\(dest.chatId)", bytes: bytes)
    return account
  }

  private func threadField(_ dest: Destination) -> [String: JSONValue] {
    guard dest.kind == .forumTopic, let tid = dest.threadId else { return [:] }
    return ["message_thread_id": .int(tid)]
  }

  /// 复制消息：send_copy + 去掉作者与原始 caption，目标侧看不到来源
  func copyMessage(fromChatId: Int64, messageId: Int64, to dest: Destination, dropCaption: Bool) async throws {
    let acct: MTProtoAccount = try await gate(dest, bytes: 4096)
    var obj: [String: JSONValue] = [
      "@type": .string("forwardMessages"),
      "chat_id": .int(dest.chatId),
      "from_chat_id": .int(fromChatId),
      "message_ids": .array([.int(messageId)]),
      "send_copy": .bool(true),
      "remove_caption": .bool(dropCaption),
      "options": .object([
        "@type": .string("messageCopyOptions"),
        "send_copy": .bool(true),
        "replace_caption": .bool(false),
        "new_caption": .object([
          "@type": .string("formattedText"),
          "text": .string(""),
          "entities": .array([])
        ])
      ])
    ]
    obj.merge(threadField(dest)) { _, new in new }
    acct.queueForSend(obj, gateKey: "mtproto:\(dest.chatId)")
  }

  /// 发文本
  func sendText(_ text: String, to dest: Destination) async throws {
    let acct: MTProtoAccount = try await gate(dest, bytes: text.utf8.count)
    var obj: [String: JSONValue] = [
      "@type": .string("sendMessage"),
      "chat_id": .int(dest.chatId),
      "input_message_content": .object([
        "@type": .string("inputMessageText"),
        "text": .object([
          "@type": .string("formattedText"),
          "text": .string(String(text.prefix(4096))),
          "entities": .array([])
        ])
      ])
    ]
    obj.merge(threadField(dest)) { _, new in new }
    acct.queueForSend(obj, gateKey: "mtproto:\(dest.chatId)")
  }

  /// 本地文件直发（突破 Bot API 50MB 上限）
  func sendDocument(fileURL: URL, caption: String?, to dest: Destination) async throws {
    let size: Int = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    let acct: MTProtoAccount = try await gate(dest, bytes: size)
    var obj: [String: JSONValue] = [
      "@type": .string("sendMessage"),
      "chat_id": .int(dest.chatId),
      "input_message_content": .object([
        "@type": .string("inputMessageDocument"),
        "document": .object([
          "@type": .string("inputFileLocal"),
          "path": .string(fileURL.path)
        ]),
        "caption": .object([
          "@type": .string("formattedText"),
          "text": .string(String((caption ?? "").prefix(1024))),
          "entities": .array([])
        ])
      ])
    ]
    obj.merge(threadField(dest)) { _, new in new }
    acct.queueForSend(obj, gateKey: "mtproto:\(dest.chatId)")
  }
}
