import Foundation

actor GroupAIWorkflowBuffer {
  private let limit: Int
  private var value: String = ""
  private var overflowed: Bool = false

  init(limit: Int) {
    self.limit = max(1, limit)
  }

  func append(_ text: String) {
    guard !overflowed else { return }
    guard value.utf8.count + text.utf8.count <= limit else {
      overflowed = true
      return
    }
    value += text
  }

  func text() throws -> String {
    guard !overflowed else { throw GroupAIError.invalid("工作流模型步骤超过安全输出上限；未执行下一步") }
    return value
  }
}

actor GroupAIWorkflowSink {
  private let output: GroupAIOutput
  private var failure: String?

  init(output: GroupAIOutput) {
    self.output = output
  }

  func append(_ text: String) async {
    guard failure == nil else { return }
    do { try await output.append(text) }
    catch { failure = (error as? GroupAIError)?.errorDescription ?? "工作流流式输出失败" }
  }

  func finish() async throws {
    if let failure { throw GroupAIError.invalid(failure) }
    try await output.finish()
  }

  func delivered() async -> [(Int, String)] {
    await output.delivered()
  }
}
