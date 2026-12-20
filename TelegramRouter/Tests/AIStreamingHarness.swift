import Foundation

actor AIStreamProbe {
  private(set) var pieces: [String] = []
  private(set) var firstAt: Date?
  func append(_ text: String) {
    if firstAt == nil { firstAt = Date() }
    pieces.append(text)
  }
  func waitForFirstDelta(timeout: TimeInterval) async -> Bool {
    let deadline: Date = Date().addingTimeInterval(timeout)
    while firstAt == nil && Date() < deadline {
      do { try await Task.sleep(nanoseconds: 10_000_000) } catch { return false }
    }
    return firstAt != nil
  }
}

@main struct AIStreamingHarness {
  static func main() async throws {
    var parser: AIStreamSSEParser = AIStreamSSEParser()
    let input: String = "\u{FEFF}: ping\r\ndata: {\"中文\":\r\ndata: \"你好\"}\r\n\r\nevent: message\ndata: [DONE]\n\n"
    var events: [String] = []
    for byte: UInt8 in input.utf8 { events += try parser.append(Data([byte])) }
    events += try parser.finish()
    precondition(events == ["{\"中文\":\n\"你好\"}", "[DONE]"])
    var accumulator: AIStreamAccumulator = AIStreamAccumulator()
    let delta: String = try accumulator.consume("{\"choices\":[{\"delta\":{\"content\":\"真实\"}}]}")
    precondition(delta == "真实")
    var rejectedEOF: Bool = false
    do { try accumulator.validateEnd() } catch { rejectedEOF = true }
    precondition(rejectedEOF)
    _ = try accumulator.consume("{\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}")
    try accumulator.validateEnd()
    var errorAccumulator: AIStreamAccumulator = AIStreamAccumulator()
    var rejectedError: Bool = false
    do { _ = try errorAccumulator.consume("{\"error\":{\"message\":\"quota\"}}") } catch { rejectedError = true }
    precondition(rejectedError)
    var smallParser: AIStreamSSEParser = AIStreamSSEParser(maximumEventBytes: 16)
    var rejectedSize: Bool = false
    do { _ = try smallParser.append(Data(String(repeating: "x", count: 17).utf8)) } catch { rejectedSize = true }
    precondition(rejectedSize)
    var config: AIConfig = AIConfig()
    config.apiKey = "local-test-key"
    config.model = "stream"
    guard CommandLine.arguments.count == 2, let url: URL = URL(string: CommandLine.arguments[1]),
          let port: Int = url.port, (1...65535).contains(port),
          CommandLine.arguments[1] == "http://127.0.0.1:\(port)/v1" else { fatalError("Expected loopback fixture URL") }
    config.baseURL = CommandLine.arguments[1]
    let request: Data = try AIChat.requestBody(config: config, system: "test", turns: [AIChat.Turn(role: "user", content: "hi")])
    let root: JSONValue = try JSONDecoder().decode(JSONValue.self, from: request)
    precondition(root.objectValue?["stream"] == .bool(true))
    var rejectedTokenURL: Bool = false
    do { _ = try AIChat.requestBody(config: config, system: "", turns: [AIChat.Turn(role: "user", content: "hi", images: ["https://api.telegram.org/file/botSECRET/image.jpg"])]) } catch { rejectedTokenURL = true }
    precondition(rejectedTokenURL)
    let probe: AIStreamProbe = AIStreamProbe()
    let result: AIChat.Outcome = await AIChat.stream(config: config, system: "", turns: [AIChat.Turn(role: "user", content: "hi")], onDelta: { (text: String) async in await probe.append(text) })
    guard case .ok(let reply) = result else { fatalError("loopback streaming failed: \(result)") }
    let pieces: [String] = await probe.pieces
    let first: Date = await probe.firstAt!
    precondition(pieces == ["你好", "world"] && reply.text == "你好world" && reply.finishReason == "stop")
    precondition(Date().timeIntervalSince(first) > 0.8 && reply.latency > 1)
    precondition(reply.usage == "12 → 3 tokens")
    print("AIStreamingHarness PASS: first delta arrived before delayed final network chunk")
    for model: String in ["no-done", "error", "json"] {
      config.model = model
      let response: AIChat.Outcome = await AIChat.send(config: config, system: "", turns: [AIChat.Turn(role: "user", content: "hi")])
      guard case .failed = response else { fatalError("expected failure for \(model)") }
    }
    config.model = "finish-only"
    let finishOnly: AIChat.Outcome = await AIChat.send(config: config, system: "", turns: [AIChat.Turn(role: "user", content: "hi")])
    guard case .ok = finishOnly else { fatalError("finish_reason without DONE must complete") }
    config.model = "cancel"
    let captured: AIConfig = config
    let cancelProbe: AIStreamProbe = AIStreamProbe()
    let task: Task<AIChat.Outcome, Never> = Task {
      await AIChat.stream(config: captured, system: "", turns: [AIChat.Turn(role: "user", content: "hi")], onDelta: { (text: String) async in await cancelProbe.append(text) })
    }
    let firstDeltaReceived: Bool = await cancelProbe.waitForFirstDelta(timeout: 3)
    precondition(firstDeltaReceived, "cancel stream did not deliver its first delta before timeout")
    let cancelledAt: Date = Date()
    task.cancel()
    let cancelled: AIChat.Outcome = await task.value
    guard case .failed = cancelled else { fatalError("cancelled stream unexpectedly succeeded") }
    precondition(Date().timeIntervalSince(cancelledAt) < 1)
    print("AIStreamingHarness PASS: byte boundaries/UTF8/multiline/size/stream:true/errors/EOF/finishReason/cancellation/image-URL-rejection")
  }
}
