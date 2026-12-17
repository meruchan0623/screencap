import Foundation
import Testing

@testable import ScreencapCore

/// Invented endpoints and data only: `llm.example.test`, a fake key, a made-up model.
enum LLMFixtures {
  static let base = "https://llm.example.test"
  static let key = "test-key"
  static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])

  static func endpoint(_ kind: LLMProtocol, base: String = LLMFixtures.base, model: String = "tokenizer-mini") -> LLMEndpoint {
    LLMEndpoint(kind: kind, baseURL: base, model: model, apiKey: key)!
  }

  static let schema = LLMSchema(
    name: "caption",
    json: .object([
      ("type", "object"), ("properties", .object([("caption", .object([("type", "string")]))])), ("required", ["caption"]),
      ("additionalProperties", false),
    ]))

  static let request = LLMRequest(
    system: "Describe the activity.", parts: [.text("Kyoto trip notes"), .image(jpeg)], schema: schema, maxOutputTokens: 300,
    effort: .low, cacheKey: "screencap-digest-hour-v1-en")

  static let b64 = jpeg.base64EncodedString()
}

@Suite struct LLMEndpointTests {
  @Test func everyPastedFormNormalisesToOneBase() {
    for raw in ["https://llm.example.test", "https://llm.example.test/", "https://llm.example.test/v1", "https://llm.example.test/v1/v1",
      "https://llm.example.test/v1/chat/completions", "llm.example.test/v1/responses", " https://llm.example.test/v1?x=1#f "]
    {
      #expect(LLMEndpoint.normalizedBase(raw, kind: .chatCompletions)?.absoluteString == "https://llm.example.test/v1", "\(raw)")
    }
    #expect(LLMEndpoint.normalizedBase("https://llm.example.test/api/paas/v4", kind: .chatCompletions)?.absoluteString == "https://llm.example.test/api/paas/v4")
    for raw in ["https://llm.example.test", "https://llm.example.test/v1", "https://llm.example.test/v1/messages"] {
      #expect(LLMEndpoint.normalizedBase(raw, kind: .anthropicMessages)?.absoluteString == "https://llm.example.test", "\(raw)")
    }
    #expect(LLMEndpoint.normalizedBase("https://llm.example.test/anthropic", kind: .anthropicMessages)?.absoluteString == "https://llm.example.test/anthropic")
    for raw in ["https://llm.example.test", "https://llm.example.test/v1beta", "https://llm.example.test/v1beta/models/tokenizer-mini:generateContent"] {
      #expect(LLMEndpoint.normalizedBase(raw, kind: .gemini)?.absoluteString == "https://llm.example.test", "\(raw)")
    }
  }

  @Test func plainHTTPOnlyToThisMacAndNoCredentialsInTheAddress() {
    #expect(LLMEndpoint.normalizedBase("http://llm.example.test/v1", kind: .chatCompletions) == nil)
    #expect(LLMEndpoint.normalizedBase("http://localhost:11434/v1", kind: .chatCompletions)?.absoluteString == "http://localhost:11434/v1")
    #expect(LLMEndpoint.normalizedBase("http://127.0.0.1:1234", kind: .chatCompletions)?.absoluteString == "http://127.0.0.1:1234/v1")
    #expect(LLMEndpoint.normalizedBase("http://[::1]:8080/v1", kind: .responses) != nil)
    #expect(LLMEndpoint.normalizedBase("https://user:pass@llm.example.test/v1", kind: .responses) == nil)
    #expect(LLMEndpoint.normalizedBase("ftp://llm.example.test", kind: .responses) == nil)
    #expect(LLMEndpoint.normalizedBase("", kind: .responses) == nil)
  }

  @Test func localEndpointsWaitLongerAndRunOneAtATime() throws {
    let local = try #require(LLMEndpoint(kind: .chatCompletions, baseURL: "http://localhost:11434", model: "tokenizer-mini", apiKey: ""))
    #expect(local.isLocal && local.timeout == 300 && local.concurrency == 1 && local.apiKey == nil)
    let remote = LLMFixtures.endpoint(.responses)
    #expect(!remote.isLocal && remote.timeout == 120 && remote.concurrency == 2)
    #expect(remote.id.count == 12)
    #expect(remote.id == LLMFixtures.endpoint(.responses, base: "https://llm.example.test/v1/responses").id)
    #expect(remote.id != LLMFixtures.endpoint(.chatCompletions).id)
    #expect(LLMEndpoint(kind: .responses, baseURL: LLMFixtures.base, model: "  ", apiKey: "k") == nil)
  }

  @Test func eachProtocolPostsToItsOwnPath() {
    #expect(LLMCodecs.url(LLMFixtures.endpoint(.chatCompletions)).absoluteString == "https://llm.example.test/v1/chat/completions")
    #expect(LLMCodecs.url(LLMFixtures.endpoint(.responses)).absoluteString == "https://llm.example.test/v1/responses")
    #expect(LLMCodecs.url(LLMFixtures.endpoint(.anthropicMessages)).absoluteString == "https://llm.example.test/v1/messages")
    #expect(LLMCodecs.url(LLMFixtures.endpoint(.gemini)).absoluteString == "https://llm.example.test/v1beta/models/tokenizer-mini:generateContent")
  }

  @Test func eachProtocolAuthenticatesItsOwnWay() {
    let options = LLMCodecs.Options(level: .strict)
    let chat = LLMCodecs.urlRequest(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.chatCompletions), options: options)
    #expect(chat.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    let anthropic = LLMCodecs.urlRequest(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.anthropicMessages), options: options)
    #expect(anthropic.value(forHTTPHeaderField: "x-api-key") == "test-key")
    #expect(anthropic.value(forHTTPHeaderField: "anthropic-version") == "2023-06-01")
    #expect(anthropic.value(forHTTPHeaderField: "Authorization") == nil)
    let gemini = LLMCodecs.urlRequest(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.gemini), options: options)
    #expect(gemini.value(forHTTPHeaderField: "x-goog-api-key") == "test-key")
    #expect(gemini.url?.query == nil)
    // The key is in a header only, never in the body the response cache is keyed by.
    for request in [chat, anthropic, gemini] { #expect(!String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("test-key")) }
  }
}

@Suite struct LLMRequestBodyTests {
  let schemaJSON = LLMFixtures.schema.json.serialized()
  let b64 = LLMFixtures.b64

  @Test func chatCompletions() {
    let options = LLMCodecs.Options(level: .strict, maxTokensParam: "max_completion_tokens", effort: "low", store: true, cacheKey: true)
    let body = LLMCodecs.body(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.chatCompletions), options: options).serialized()
    #expect(
      body == #"{"model":"tokenizer-mini","messages":[{"role":"system","content":"Describe the activity."},{"role":"user","content":[{"type":"text","text":"Kyoto trip notes"},{"type":"image_url","image_url":{"url":"data:image/jpeg;base64,\#(b64)"}}]}],"response_format":{"type":"json_schema","json_schema":{"name":"caption","strict":true,"schema":\#(schemaJSON)}},"max_completion_tokens":300,"reasoning_effort":"low","store":false,"prompt_cache_key":"screencap-digest-hour-v1-en"}"#)
    // JSON mode writes the schema into the system prompt; nothing optional is sent unless accepted.
    let json = LLMCodecs.body(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.chatCompletions), options: LLMCodecs.Options(level: .jsonMode))
    #expect(json["response_format"]?.serialized() == #"{"type":"json_object"}"#)
    #expect(json["max_tokens"]?.number == 300)
    #expect(json["store"] == nil && json["reasoning_effort"] == nil && json["prompt_cache_key"] == nil)
    let system = json["messages"]?.array?.first?["content"]?.string ?? ""
    #expect(system.contains("JSON") && system.contains(schemaJSON))
  }

  @Test func responsesAlwaysStoresNothing() {
    let options = LLMCodecs.Options(level: .strict, effort: "low", cacheKey: true)
    let body = LLMCodecs.body(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.responses), options: options).serialized()
    #expect(
      body == #"{"model":"tokenizer-mini","instructions":"Describe the activity.","input":[{"role":"user","content":[{"type":"input_text","text":"Kyoto trip notes"},{"type":"input_image","image_url":"data:image/jpeg;base64,\#(b64)"}]}],"text":{"format":{"type":"json_schema","name":"caption","strict":true,"schema":\#(schemaJSON)}},"max_output_tokens":300,"reasoning":{"effort":"low"},"store":false,"prompt_cache_key":"screencap-digest-hour-v1-en"}"#)
    let bare = LLMCodecs.body(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.responses), options: LLMCodecs.Options(level: .promptOnly))
    #expect(bare["store"]?.bool == false)
    #expect(bare["previous_response_id"] == nil && bare["text"] == nil)
  }

  @Test func anthropicPutsImagesFirstAndNeverSamples() {
    var request = LLMFixtures.request
    request.batchHint = true
    let body = LLMCodecs.body(request, endpoint: LLMFixtures.endpoint(.anthropicMessages), options: LLMCodecs.Options(level: .strict, effort: "low"))
    #expect(
      body.serialized()
        == #"{"model":"tokenizer-mini","max_tokens":300,"system":[{"type":"text","text":"Describe the activity.","cache_control":{"type":"ephemeral"}}],"messages":[{"role":"user","content":[{"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":"\#(b64)"}},{"type":"text","text":"Kyoto trip notes"}]}],"output_config":{"format":{"type":"json_schema","schema":\#(schemaJSON)},"effort":"low"}}"#)
    for key in ["temperature", "top_p", "top_k", "tool_choice", "tools"] { #expect(body[key] == nil) }
    // Without a batch, no cache_control; below the native schema there is no JSON mode, only the prompt.
    let single = LLMCodecs.body(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.anthropicMessages), options: LLMCodecs.Options(level: .jsonMode))
    #expect(!single.serialized().contains("cache_control"))
    #expect(single["output_config"] == nil)
    #expect(single["system"]?.array?.first?["text"]?.string?.contains(schemaJSON) == true)
  }

  @Test func gemini() {
    let options = LLMCodecs.Options(level: .strict, effort: "budget:0")
    let body = LLMCodecs.body(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.gemini), options: options).serialized()
    #expect(
      body == #"{"systemInstruction":{"parts":[{"text":"Describe the activity."}]},"contents":[{"role":"user","parts":[{"text":"Kyoto trip notes"},{"inline_data":{"mime_type":"image/jpeg","data":"\#(b64)"}}]}],"generationConfig":{"responseMimeType":"application/json","responseJsonSchema":\#(schemaJSON),"maxOutputTokens":300,"thinkingConfig":{"thinkingBudget":0}}}"#)
    let older = LLMCodecs.body(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.gemini), options: LLMCodecs.Options(level: .jsonMode, effort: "level:minimal"))
    let config = older["generationConfig"]
    #expect(config?["responseJsonSchema"] == nil)
    #expect(config?["responseSchema"]?.serialized().contains("additionalProperties") == false)
    #expect(config?["thinkingConfig"]?.serialized() == #"{"thinkingLevel":"minimal"}"#)
    let plain = LLMCodecs.body(LLMFixtures.request, endpoint: LLMFixtures.endpoint(.gemini), options: LLMCodecs.Options(level: .promptOnly))
    #expect(plain["generationConfig"]?.serialized() == #"{"maxOutputTokens":300}"#)
  }

  @Test func effortIsTheLowestAcceptedWhenOff() {
    #expect(LLMCodecs.effortValue(.off, lowest: "none", kind: .responses) == "none")
    #expect(LLMCodecs.effortValue(.low, lowest: "none", kind: .responses) == "low")
    #expect(LLMCodecs.effortValue(.off, lowest: "budget:0", kind: .gemini) == "budget:0")
    #expect(LLMCodecs.effortValue(.low, lowest: "level:minimal", kind: .gemini) == "level:low")
  }
}

@Suite struct LLMReplyTests {
  func decode(_ kind: LLMProtocol, _ text: String) throws -> LLMReply { try LLMCodecs.decode(Data(text.utf8), kind: kind) }

  @Test func chatCompletions() throws {
    let reply = try decode(
      .chatCompletions,
      #"{"model":"tokenizer-mini-2026","choices":[{"message":{"role":"assistant","content":"{\"caption\":\"Planned the Kyoto trip\"}"},"finish_reason":"stop"}],"usage":{"prompt_tokens":1200,"completion_tokens":40,"prompt_tokens_details":{"cached_tokens":1000},"completion_tokens_details":{"reasoning_tokens":12}}}"#)
    #expect(reply.text == #"{"caption":"Planned the Kyoto trip"}"#)
    #expect(reply.finish == .stop && reply.model == "tokenizer-mini-2026")
    #expect(reply.usage == LLMUsage(uncached: 200, cacheRead: 1000, cacheWrite: nil, output: 40, reasoning: 12))
    let deepSeek = try decode(.chatCompletions, #"{"choices":[{"message":{"content":""},"finish_reason":"length"}],"usage":{"prompt_tokens":900,"prompt_cache_hit_tokens":600,"prompt_cache_miss_tokens":300,"completion_tokens":5}}"#)
    #expect(deepSeek.finish == .length)
    #expect(deepSeek.usage.cacheRead == 600 && deepSeek.usage.uncached == 300)
    #expect(try decode(.chatCompletions, #"{"choices":[{"message":{"content":null,"refusal":"no"},"finish_reason":"stop"}]}"#).finish == .refusal)
    #expect(try decode(.chatCompletions, #"{"choices":[{"message":{"content":"x"},"finish_reason":"content_filter"}]}"#).finish == .filtered)
    // A count the service did not report stays nil.
    #expect(try decode(.chatCompletions, #"{"choices":[{"message":{"content":"x"},"finish_reason":"stop"}]}"#).usage == LLMUsage())
  }

  @Test func responses() throws {
    let reply = try decode(
      .responses,
      #"{"model":"tokenizer-mini","status":"completed","output":[{"type":"reasoning","summary":[]},{"type":"message","content":[{"type":"output_text","text":"{\"caption\":\"x\"}"}]}],"usage":{"input_tokens":500,"input_tokens_details":{"cached_tokens":100},"output_tokens":30,"output_tokens_details":{"reasoning_tokens":8}}}"#)
    #expect(reply.text == #"{"caption":"x"}"# && reply.finish == .stop)
    #expect(reply.usage == LLMUsage(uncached: 400, cacheRead: 100, output: 30, reasoning: 8))
    #expect(try decode(.responses, #"{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[]}"#).finish == .length)
    #expect(try decode(.responses, #"{"status":"incomplete","incomplete_details":{"reason":"content_filter"},"output":[]}"#).finish == .filtered)
    #expect(try decode(.responses, #"{"status":"completed","output":[{"type":"message","content":[{"type":"refusal","refusal":"no"}]}]}"#).finish == .refusal)
  }

  @Test func anthropic() throws {
    let reply = try decode(
      .anthropicMessages,
      #"{"model":"tokenizer-mini","content":[{"type":"text","text":"{\"caption\":\"x\"}"}],"stop_reason":"end_turn","usage":{"input_tokens":50,"cache_read_input_tokens":2000,"cache_creation_input_tokens":300,"output_tokens":25}}"#)
    #expect(reply.text == #"{"caption":"x"}"# && reply.finish == .stop)
    #expect(reply.usage == LLMUsage(uncached: 50, cacheRead: 2000, cacheWrite: 300, output: 25))
    #expect(reply.usage.inputTotal == 2350)
    #expect(try decode(.anthropicMessages, #"{"content":[],"stop_reason":"max_tokens"}"#).finish == .length)
    #expect(try decode(.anthropicMessages, #"{"content":[],"stop_reason":"refusal"}"#).finish == .refusal)
  }

  @Test func gemini() throws {
    let reply = try decode(
      .gemini,
      #"{"candidates":[{"content":{"parts":[{"text":"thinking…","thought":true},{"text":"{\"caption\":\"x\"}"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":800,"cachedContentTokenCount":500,"candidatesTokenCount":20,"thoughtsTokenCount":10},"modelVersion":"tokenizer-mini-001"}"#)
    #expect(reply.text == #"{"caption":"x"}"# && reply.finish == .stop && reply.model == "tokenizer-mini-001")
    #expect(reply.usage == LLMUsage(uncached: 300, cacheRead: 500, output: 30, reasoning: 10))
    #expect(try decode(.gemini, #"{"candidates":[{"finishReason":"MAX_TOKENS"}]}"#).finish == .length)
    for reason in ["SAFETY", "RECITATION", "PROHIBITED_CONTENT"] {
      #expect(try decode(.gemini, #"{"candidates":[{"finishReason":"\#(reason)"}]}"#).finish == .filtered)
    }
    #expect(try decode(.gemini, #"{"promptFeedback":{"blockReason":"SAFETY"}}"#).finish == .filtered)
  }

  @Test func anObjectIsCutOutOfFencesAndProse() {
    #expect(LLMCodecs.object(in: "```json\n{\"ok\": true}\n```")?["ok"]?.bool == true)
    #expect(LLMCodecs.object(in: "Sure! {\"ok\": false} Hope this helps.")?["ok"]?.bool == false)
    #expect(LLMCodecs.object(in: "[1, 2]") == nil)
    #expect(LLMCodecs.object(in: "no json") == nil)
  }

  @Test func aReplyThatIsNotJSONIsMalformed() {
    #expect(throws: LLMError.self) { try LLMCodecs.decode(Data("<html>".utf8), kind: .responses) }
  }
}

@Suite struct LLMErrorClassificationTests {
  func classify(_ status: Int, _ body: String) -> LLMError { LLMCodecs.classify(status: status, data: Data(body.utf8)) }

  @Test func the400sAreSortedInOrder() {
    #expect(classify(400, #"{"error":{"message":"This model's maximum context length is 8192 tokens.","code":"context_length_exceeded"}}"#) == .contextTooLong)
    #expect(classify(400, #"{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long: 300000 tokens > 200000 maximum"}}"#) == .contextTooLong)
    #expect(classify(400, #"{"error":{"message":"Unsupported parameter: 'max_tokens' is not supported with this model. Use 'max_completion_tokens' instead.","param":"max_tokens"}}"#) == .rejectedParameter("max_tokens"))
    #expect(classify(400, #"{"error":{"message":"Unrecognized request argument supplied: prompt_cache_key"}}"#) == .rejectedParameter("prompt_cache_key"))
    #expect(classify(400, #"{"error":{"code":400,"message":"Invalid JSON payload received. Unknown name \"responseJsonSchema\" at 'generation_config'","status":"INVALID_ARGUMENT"}}"#) == .rejectedParameter("responseJsonSchema"))
    #expect(classify(400, #"{"error":{"message":"Your request was rejected by the safety system.","code":"content_policy_violation"}}"#) == .refusal)
    #expect(classify(400, #"{"error":{"message":"Something odd.","code":"weird_thing"}}"#) == .http(400, "weird_thing"))
  }

  @Test func authAndQuotaAreTheirOwnKinds() {
    #expect(classify(401, #"{"error":{"message":"Incorrect API key provided: test-key"}}"#) == .auth(401))
    #expect(classify(403, "") == .auth(403))
    #expect(classify(429, #"{"error":{"message":"You exceeded your current quota","code":"insufficient_quota"}}"#) == .quota("insufficient_quota"))
    #expect(classify(400, #"{"type":"error","error":{"type":"invalid_request_error","message":"Your credit balance is too low."}}"#) == .quota("invalid_request_error"))
    #expect(classify(402, "") == .quota(""))
    #expect(classify(429, #"{"error":{"message":"Rate limit reached","code":"rate_limit_exceeded"}}"#) == .http(429, "rate_limit_exceeded"))
  }

  /// The summary never repeats the provider's message, which could echo the request.
  @Test func theSummaryCarriesNoMessage() {
    let error = classify(401, #"{"error":{"message":"Incorrect API key provided: test-key"}}"#)
    #expect(!error.summary.contains("test-key"))
    #expect(classify(500, #"{"error":{"message":"Kyoto trip notes leaked","code":"server error!"}}"#).summary == "HTTP 500: servererror")
  }

  @Test func onlyAnItemsOwnFailuresAreItemFailures() {
    #expect(LLMError.refusal.isItemFailure && LLMError.truncated.isItemFailure && LLMError.malformed("x").isItemFailure)
    #expect(LLMError.http(400, "x").isItemFailure && LLMError.http(422, "").isItemFailure)
    #expect(!LLMError.auth(401).isItemFailure && !LLMError.http(429, "").isItemFailure && !LLMError.transport("offline").isItemFailure)
    #expect(!LLMError.notConfigured.isItemFailure && !LLMError.circuitOpen(until: nil).isItemFailure)
  }
}

@Suite struct PricingTests {
  @Test func costNeedsBothPrices() {
    let usage = LLMUsage(uncached: 600_000, cacheRead: 400_000, output: 100_000)
    #expect(Pricing.costUSD(usage, inputPerMTok: 1, outputPerMTok: 4) == 1.4)
    #expect(Pricing.costUSD(usage, inputPerMTok: nil, outputPerMTok: 4) == nil)
    #expect(Pricing.costUSD(LLMUsage(), inputPerMTok: 1, outputPerMTok: 4) == nil)
  }
}
