import Foundation

actor PrivateAIStreamingSink {
  private let output: GroupAIOutput
  private var failure: String?

  init(api: TelegramAPI, token: String, message: TGMessage, allowed: @escaping @Sendable () async -> Bool) {
    output = GroupAIOutput(api: api, token: token, chatId: message.chat.id, replyId: message.messageId, threadId: message.messageThreadId, allowed: allowed)
  }

  func append(_ delta: String) async {
    guard failure == nil else { return }
    do { try await output.append(delta) }
    catch { failure = "流式发送中断；已发送部分保留，不自动重复发送" }
  }

  func finish() async throws {
    if let failure { throw GroupAIError.invalid(failure) }
    try await output.finish()
  }
}
