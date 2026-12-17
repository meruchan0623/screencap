import Foundation
import Testing

@testable import ScreencapCore

/// The connection test against a stubbed service for each protocol. The stub answers like a small model: the word
/// in the image when asked for it, `{"ok": true}` otherwise, in the protocol's own reply shape.
@Suite struct LLMProbeTests {
  static func reply(_ kind: LLMProtocol, text: String) -> StubProtocol.Reply {
    let quoted = JSONValue.string(text).serialized()
    let body: String
    switch kind {
    case .chatCompletions:
      body = #"{"choices":[{"message":{"content":\#(quoted)},"finish_reason":"stop"}],"usage":{"prompt_tokens":9,"completion_tokens":3,"prompt_tokens_details":{"cached_tokens":0}}}"#
    case .responses:
      body = #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":\#(quoted)}]}],"usage":{"input_tokens":9,"output_tokens":3}}"#
    case .anthropicMessages:
      body = #"{"content":[{"type":"text","text":\#(quoted)}],"stop_reason":"end_turn","usage":{"input_tokens":9,"output_tokens":3,"cache_read_input_tokens":0}}"#
    case .gemini:
      body = #"{"candidates":[{"content":{"parts":[{"text":\#(quoted)}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":9,"candidatesTokenCount":3}}"#
    }
    return .init(status: 200, body: body)
  }

  static func rejection(_ message: String, param: String? = nil) -> StubProtocol.Reply {
    let paramField = param.map { #","param":"\#($0)""# } ?? ""
    return .init(status: 400, body: #"{"error":{"message":\#(JSONValue.string(message).serialized())\#(paramField)}}"#)
  }

  /// A model that reads images when `sees` is set and otherwise answers the image question with a placeholder.
  static func model(_ kind: LLMProtocol, sees: Bool, reject: @escaping @Sendable (String) -> StubProtocol.Reply? = { _ in nil })
    -> @Sendable (URLRequest, Data) -> StubProtocol.Reply
  {
    { _, data in
      let body = String(decoding: data, as: UTF8.self)
      if let rejected = reject(body) { return rejected }
      if body.contains("single word") { return reply(kind, text: sees ? #"{"word":"Orchid"}"# : #"{"word":"[Unsupported Image]"}"#) }
      return reply(kind, text: #"{"ok": true}"#)
    }
  }

  func run(_ kind: LLMProtocol, _ handler: @escaping @Sendable (URLRequest, Data) -> StubProtocol.Reply) async -> ProbeReport {
    let (base, transport) = StubProtocol.route(handler)
    return await CapabilityProbe.run(endpoint: LLMFixtures.endpoint(kind, base: base), transport: transport, now: 42)
  }

  @Test func chatCompletionsFindsTheLowestEffortAndReadsImages() async throws {
    let report = await run(
      .chatCompletions,
      Self.model(.chatCompletions, sees: true) { body in
        body.contains(#""reasoning_effort":"none""#) ? Self.rejection("Unsupported value: 'reasoning_effort' does not support 'none' with this model.", param: "reasoning_effort") : nil
      })
    #expect(report.ok)
    let caps = try #require(report.capabilities)
    #expect(caps.structured == .strict && caps.readsImages && caps.acceptsEffort && caps.lowestEffort == "minimal")
    #expect(caps.maxTokensParam == "max_completion_tokens" && caps.acceptsStore && caps.acceptsCacheKey && caps.reportsCacheUsage)
    #expect(caps.probedAt == 42)
    #expect(report.steps.map(\.name) == ["connect", "schema", "image", "cache"])
  }

  @Test func responsesWithARefusedKeyFailsWithoutSecrets() async {
    let report = await run(.responses) { _, _ in .init(status: 401, body: #"{"error":{"message":"Incorrect API key provided: test-key"}}"#) }
    #expect(!report.ok && report.capabilities == nil)
    #expect(report.message.contains("key was refused"))
    #expect(!report.message.contains("test-key"))
  }

  @Test func responsesThatSwapImagesForAPlaceholderIsTextOnly() async throws {
    let report = await run(.responses, Self.model(.responses, sees: false))
    #expect(report.ok)
    let caps = try #require(report.capabilities)
    #expect(!caps.readsImages && caps.structured == .strict && caps.lowestEffort == "none")
    #expect(!caps.reportsCacheUsage)
  }

  @Test func anthropicWithoutNativeSchemaFallsToThePrompt() async throws {
    let report = await run(
      .anthropicMessages,
      Self.model(.anthropicMessages, sees: true) { body in
        body.contains(#""output_config""#) ? Self.rejection("output_config: Extra inputs are not permitted") : nil
      })
    #expect(report.ok)
    let caps = try #require(report.capabilities)
    #expect(caps.structured == .promptOnly && !caps.acceptsEffort && caps.readsImages && caps.reportsCacheUsage)
  }

  @Test func geminiStepsDownToTheOlderSchemaAndALevel() async throws {
    let report = await run(
      .gemini,
      Self.model(.gemini, sees: true) { body in
        if body.contains("thinkingBudget") { return Self.rejection("Invalid JSON payload received. Unknown name \"thinkingBudget\"") }
        if body.contains("responseJsonSchema") { return Self.rejection("Invalid JSON payload received. Unknown name \"responseJsonSchema\" at 'generation_config'") }
        return nil
      })
    #expect(report.ok)
    let caps = try #require(report.capabilities)
    #expect(caps.structured == .jsonMode && caps.acceptsEffort && caps.lowestEffort == "level:minimal" && caps.readsImages)
  }

  @Test func aModelThatNeverWritesJSONFails() async {
    let report = await run(.chatCompletions) { _, _ in Self.reply(.chatCompletions, text: "I am a helpful assistant.") }
    #expect(!report.ok)
    #expect(report.steps.last?.name == "schema")
  }

  @Test func theTestImageIsAJPEG() throws {
    let image = try #require(CapabilityProbe.testImage())
    #expect(image.starts(with: [0xFF, 0xD8]))
  }
}
