import Foundation

enum GroupAIWorkflowContext {
  static func events(record: GroupAIRecord, flow: RouterWorkflow, source: GroupAIEvent?, now: Date) -> [GroupAIEvent] {
    var selected: [GroupAIEvent]
    switch flow.context.scope {
    case "current": selected = source.map { [$0] } ?? []
    case "thread":
      if let threadId: Int = source?.threadId {
        selected = record.messages.filter { (event: GroupAIEvent) in event.chatId == record.chatId && event.threadId == threadId }
      } else { selected = source.map { [$0] } ?? [] }
    case "group": selected = record.messages.filter { (event: GroupAIEvent) in event.chatId == record.chatId }
    default: selected = []
    }
    if let policy: RouterWorkflow.Context.Policy = flow.context.policy {
      selected = selected.filter { (event: GroupAIEvent) in
        let age: TimeInterval = now.timeIntervalSince(event.timestamp)
        return age.isFinite && age >= -60 && age <= Double(policy.maxAgeSeconds) && (policy.includeBots || !event.isBot)
      }
    }
    return Array(selected.suffix(flow.context.recent))
  }

  static func text(event: GroupAIEvent, flow: RouterWorkflow, selected: [GroupAIEvent]) throws -> String {
    guard let policy: RouterWorkflow.Context.Policy = flow.context.policy else { return event.contextText }
    let sender: String = name(event: event, policy: policy, selected: selected)
    var fields: [String: JSONValue] = [
      "message_id": .int(Int64(event.messageId)), "time": .string(ISO8601DateFormatter().string(from: event.timestamp)),
      "sender": .string(sender), "is_bot": .bool(event.isBot), "text": .string(event.text),
      "has_image": .bool(event.photoFileId != nil)
    ]
    if policy.identities == "named" {
      if let userId: Int64 = event.senderId { fields["sender_id"] = .int(userId) }
      if let username: String = event.username { fields["username"] = .string(username) }
    }
    if let threadId: Int = event.threadId { fields["thread_id"] = .int(Int64(threadId)) }
    if policy.quotes == "include", let replyId: Int = event.replyToMessageId,
      let quote: GroupAIEvent = selected.first(where: { (item: GroupAIEvent) in item.chatId == event.chatId && item.messageId == replyId }) {
      fields["quote"] = .object(["message_id": .int(Int64(replyId)), "sender": .string(name(event: quote, policy: policy, selected: selected)), "text": .string(quote.text)])
    }
    let encoder: JSONEncoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(JSONValue.object(fields)), as: UTF8.self)
  }

  static func inputCost(system: String, turns: [AIChat.Turn]) -> Int {
    GroupAIModelPolicy.estimateTokens(system) + turns.reduce(0) { (total: Int, turn: AIChat.Turn) in
      total + GroupAIModelPolicy.estimateTokens(turn.content) + turn.images.count * 1536
    }
  }

  private static func name(event: GroupAIEvent, policy: RouterWorkflow.Context.Policy, selected: [GroupAIEvent]) -> String {
    guard policy.identities == "anonymous" else { return event.senderName }
    guard let id: Int64 = event.senderId else { return event.isBot ? "机器人" : "匿名成员" }
    var seen: [Int64] = []
    for item: GroupAIEvent in selected {
      if let sender: Int64 = item.senderId, !seen.contains(sender) { seen.append(sender) }
    }
    return "成员\((seen.firstIndex(of: id) ?? seen.count) + 1)"
  }
}
