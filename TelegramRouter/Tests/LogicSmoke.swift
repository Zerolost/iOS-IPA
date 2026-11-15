import Foundation

// 纯 Swift 逻辑可用 swiftc 在 Linux 上做语法与类型检查（不含 UIKit/SwiftUI 的视图文件）
struct LogicSmoke {
  static func run() {
    let d: Destination = Destination(
      name: "科技", chatId: -1001234567890, chatTitle: "我的社群",
      kind: .forumTopic, threadId: 47, aliases: ["科技", "数码"], keywords: ["AI"])
    let rule: Rule = Rule(name: "苹果", pattern: "iPhone", destinationId: d.id)
    let router: MessageRouter = MessageRouter()
    let m: MessageRouter.Match? = router.localMatch(
      text: "新款 iPhone 发布，AI 功能升级", destinations: [d], rules: [rule])
    precondition(m?.destination.id == d.id)
    precondition(m?.source == "规则")
    let general: Destination = Destination(name: "General", chatId: -1001, kind: .general)
    precondition(general.kind == .general)
    let dm: Destination = Destination(name: "DM", chatId: -1002, kind: .directMessages, threadId: 987654321)
    precondition(dm.threadId == 987654321)
    let ai: RouteDecision? = AIClassifier.parse("```json\n{\"destination_id\":\"\(d.id)\",\"confidence\":0.91,\"reason\":\"科技\"}\n```", validIds: [d.id])
    precondition(ai?.destinationId == d.id)
    precondition((ai?.confidence ?? 0) > 0.9)
    let v: JSONValue = .obj([("chat_id", .int(-1001234567890)), ("message_thread_id", nil), ("text", .string("hi"))])
    precondition(v.objectValue?["message_thread_id"] == nil)
    let env: Data = "{\"ok\":true,\"result\":[]}".data(using: .utf8)!
    let decoded: TelegramAPI.Envelope? = try? JSONDecoder().decode(TelegramAPI.Envelope.self, from: env)
    precondition(decoded?.ok == true)
    print("LogicSmoke OK")
  }
}
