import Foundation
import Synchronization
import Testing

@testable import ScreencapCore

/// Answers requests to `https://llm.example.test/<route>/…` with the handler registered for that route, so suites
/// running in parallel never see each other's replies.
final class StubProtocol: URLProtocol {
  struct Reply: Sendable {
    var status: Int
    var body: String
    var headers: [String: String] = [:]
    var error: URLError.Code?
  }

  typealias Handler = @Sendable (URLRequest, Data) -> Reply

  static let handlers = Mutex<[String: Handler]>([:])

  /// A route, its base address, and a session that reaches it.
  static func route(_ handler: @escaping Handler) -> (base: String, transport: HTTPTransport) {
    let route = "t" + UUID().uuidString.prefix(8).lowercased()
    handlers.withLock { $0[route] = handler }
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    let transport = HTTPTransport(
      session: HTTPTransport.makeSession(configuration: configuration), retry: .standard, sleep: { _ in })
    return ("https://llm.example.test/\(route)", transport)
  }

  override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "llm.example.test" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let route = request.url?.pathComponents.dropFirst().first ?? ""
    let handler = Self.handlers.withLock { $0[route] }
    let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
    guard let handler else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
      return
    }
    let reply = handler(request, body)
    if let error = reply.error {
      client?.urlProtocol(self, didFailWithError: URLError(error))
      return
    }
    let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  static func read(_ stream: InputStream) -> Data {
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count <= 0 { break }
      data.append(buffer, count: count)
    }
    return data
  }
}

/// Counts calls and hands out replies in order, repeating the last.
final class Script: Sendable {
  let replies: [StubProtocol.Reply]
  let calls = Mutex<[Data]>([])

  init(_ replies: [StubProtocol.Reply]) { self.replies = replies }

  var count: Int { calls.withLock { $0.count } }
  var bodies: [JSONValue] { calls.withLock { $0.compactMap { try? JSONValue.parse($0) } } }

  func handle(_ request: URLRequest, _ body: Data) -> StubProtocol.Reply {
    let index = calls.withLock { calls in
      calls.append(body)
      return calls.count - 1
    }
    return replies[min(index, replies.count - 1)]
  }
}

func chatReply(_ content: String, finish: String = "stop") -> StubProtocol.Reply {
  let escaped = JSONValue.string(content).serialized()
  return .init(status: 200, body: #"{"model":"tokenizer-mini","choices":[{"message":{"content":\#(escaped)},"finish_reason":"\#(finish)"}],"usage":{"prompt_tokens":10,"completion_tokens":3}}"#)
}

@Suite struct RetryPolicyTests {
  let policy = RetryPolicy.standard

  @Test func whatIsRetried() {
    for status in [408, 409, 429, 500, 502, 503, 529] { #expect(policy.shouldRetry(status: status, headers: [:], body: Data()), "\(status)") }
    for status in [400, 401, 403, 404, 413, 402] { #expect(!policy.shouldRetry(status: status, headers: [:], body: Data()), "\(status)") }
    let quota = Data(#"{"error":{"code":"insufficient_quota","message":"You exceeded your current quota"}}"#.utf8)
    #expect(!policy.shouldRetry(status: 429, headers: [:], body: quota))
    #expect(policy.shouldRetry(status: 400, headers: ["x-should-retry": "true"], body: Data()))
    #expect(!policy.shouldRetry(status: 503, headers: ["x-should-retry": "false"], body: Data()))
    #expect(!policy.shouldRetry(status: 401, headers: ["x-should-retry": "true"], body: Data()))
  }

  @Test func theServersWaitIsHonoured() {
    #expect(policy.delay(attempt: 0, headers: ["retry-after": "3"]) == 3)
    #expect(policy.delay(attempt: 0, headers: ["retry-after-ms": "250"]) == 0.25)
    #expect(policy.delay(attempt: 0, headers: ["retry-after": "600"]) == nil)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let date = RetryPolicy.httpDate("Fri, 15 Jan 2027 08:00:05 GMT")
    #expect(date != nil)
    if let date {
      #expect(policy.delay(attempt: 0, headers: ["retry-after": "Fri, 15 Jan 2027 08:00:05 GMT"], now: date.addingTimeInterval(-5)) == 5)
    }
    _ = now
  }

  @Test func backoffIsJitteredAndCapped() {
    #expect(policy.delay(attempt: 0, headers: [:], jitter: 0) == 0.5)
    #expect(policy.delay(attempt: 0, headers: [:], jitter: 1) == 0.25)
    #expect(policy.delay(attempt: 2, headers: [:], jitter: 0) == 2)
    #expect(policy.delay(attempt: 10, headers: [:], jitter: 0) == 8)
  }
}

@Suite struct HTTPTransportTests {
  @Test func aRateLimitIsRetriedAfterTheServersWait() async throws {
    let script = Script([.init(status: 429, body: "{}", headers: ["Retry-After": "2"]), chatReply("{}")])
    let waits = Mutex<[Double]>([])
    let (base, stub) = StubProtocol.route(script.handle)
    let transport = HTTPTransport(session: stub.session, retry: .standard, sleep: { seconds in waits.withLock { $0.append(seconds) } })
    let (_, response) = try await transport.send(URLRequest(url: URL(string: base + "/v1/chat/completions")!))
    #expect(response.statusCode == 200)
    #expect(script.count == 2)
    #expect(waits.withLock { $0 } == [2])
  }

  @Test func quotaAndAuthAreNotRetried() async throws {
    let quota = Script([.init(status: 429, body: #"{"error":{"code":"insufficient_quota","message":"quota"}}"#)])
    let (quotaBase, quotaTransport) = StubProtocol.route(quota.handle)
    let (_, quotaResponse) = try await quotaTransport.send(URLRequest(url: URL(string: quotaBase + "/v1/responses")!))
    #expect(quotaResponse.statusCode == 429 && quota.count == 1)
    let auth = Script([.init(status: 401, body: "{}")])
    let (authBase, authTransport) = StubProtocol.route(auth.handle)
    let (_, authResponse) = try await authTransport.send(URLRequest(url: URL(string: authBase + "/v1/responses")!))
    #expect(authResponse.statusCode == 401 && auth.count == 1)
  }

  @Test func outagesStopAfterThreeRetries() async throws {
    let script = Script([.init(status: 503, body: "{}")])
    let (base, transport) = StubProtocol.route(script.handle)
    let (_, response) = try await transport.send(URLRequest(url: URL(string: base + "/v1/responses")!))
    #expect(response.statusCode == 503)
    #expect(script.count == 4)
  }

  @Test func aDroppedConnectionIsRetriedThenReported() async {
    let script = Script([.init(status: 0, body: "", error: .networkConnectionLost)])
    let (base, transport) = StubProtocol.route(script.handle)
    await #expect(throws: LLMError.transport("connection lost")) {
      _ = try await transport.send(URLRequest(url: URL(string: base + "/v1/responses")!))
    }
    #expect(script.count == 4)
  }
}

@Suite struct CircuitBreakerTests {
  @Test func authOpensItUntilReset() async {
    let breaker = CircuitBreaker()
    await breaker.record(.auth(401), endpointID: "e1", now: 0)
    await #expect(throws: LLMError.circuitOpen(until: nil)) { try await breaker.check("e1", now: 1_000_000) }
    await breaker.reset("e1")
    await #expect(throws: Never.self) { try await breaker.check("e1", now: 1_000_000) }
  }

  @Test func outagesBackOffFromOneMinuteToAnHour() async {
    let breaker = CircuitBreaker()
    await breaker.record(.http(503, ""), endpointID: "e1", now: 0)
    #expect(await breaker.openUntil("e1") == 60)
    await #expect(throws: LLMError.self) { try await breaker.check("e1", now: 30) }
    await #expect(throws: Never.self) { try await breaker.check("e1", now: 61) }
    await breaker.record(.transport("offline"), endpointID: "e1", now: 100)
    #expect(await breaker.openUntil("e1") == 100 + 120)
    for _ in 0..<10 { await breaker.record(.http(500, ""), endpointID: "e1", now: 1000) }
    #expect(await breaker.openUntil("e1") == 1000 + 3600)
    await breaker.recordSuccess("e1")
    await breaker.record(.http(502, ""), endpointID: "e1", now: 5000)
    #expect(await breaker.openUntil("e1") == 5060)
  }

  @Test func theSameBadRequestInTwoHoursOpensIt() async {
    let breaker = CircuitBreaker()
    await breaker.record(.http(400, "odd"), endpointID: "e1", now: 10)
    await breaker.record(.http(400, "odd"), endpointID: "e1", now: 20)
    #expect(await breaker.openUntil("e1") == nil)
    await breaker.record(.http(400, "odd"), endpointID: "e1", now: 3700)
    #expect(await breaker.openUntil("e1") == 3700 + 3600)
  }

  @Test func itemFailuresNeverOpenIt() async {
    let breaker = CircuitBreaker()
    for error in [LLMError.refusal, .malformed("x"), .truncated, .contextTooLong, .rejectedParameter("store")] {
      await breaker.record(error, endpointID: "e1", now: 0)
    }
    #expect(await breaker.openUntil("e1") == nil)
  }
}

@Suite struct LLMServiceTests {
  func service(
    _ kind: LLMProtocol = .chatCompletions, script: Script, structured: StructuredLevel = .strict, maxTokensParam: String? = nil
  ) -> (LLMService, CircuitBreaker) {
    let (base, transport) = StubProtocol.route(script.handle)
    let endpoint = LLMFixtures.endpoint(kind, base: base + (kind == .chatCompletions || kind == .responses ? "/v1" : ""))
    var caps = LLMCapabilities.assumed(for: endpoint)
    caps.structured = structured
    if let maxTokensParam { caps.maxTokensParam = maxTokensParam }
    let breaker = CircuitBreaker()
    return (LLMService(endpoint: endpoint, capabilities: caps, transport: transport, breaker: breaker), breaker)
  }

  let request = LLMRequest(system: "Describe.", parts: [.text("Kyoto trip notes")], schema: LLMFixtures.schema, maxOutputTokens: 100)

  @Test func aStrictAnswerIsReturnedAsIs() async throws {
    let script = Script([chatReply(#"{"caption":"Planned the Kyoto trip"}"#)])
    let (service, _) = service(script: script)
    let response = try await service.complete(request)
    #expect(response.json["caption"]?.string == "Planned the Kyoto trip")
    #expect(response.usage.uncached == 10 && response.usage.output == 3)
    #expect(script.bodies.first?["response_format"]?["type"]?.string == "json_schema")
  }

  @Test func aRejectedSchemaStepsDownTheLadder() async throws {
    let rejected = StubProtocol.Reply(status: 400, body: #"{"error":{"message":"Invalid parameter: 'response_format' of type 'json_schema' is not supported with this model.","param":"response_format"}}"#)
    let script = Script([rejected, rejected, chatReply(#"{"caption":"x"}"#)])
    let (service, breaker) = service(script: script)
    _ = try await service.complete(request)
    #expect(script.bodies.map { $0["response_format"]?["type"]?.string } == ["json_schema", "json_object", nil])
    #expect(service.capabilities.structured == .promptOnly)
    #expect(await breaker.openUntil(service.endpoint.id) == nil)
  }

  @Test func aRejectedOptionalParameterIsDropped() async throws {
    let script = Script([
      .init(status: 400, body: #"{"error":{"message":"Unsupported parameter: 'max_completion_tokens'. Use 'max_tokens'.","param":"max_completion_tokens"}}"#),
      chatReply(#"{"caption":"x"}"#),
    ])
    let (service, _) = service(script: script, maxTokensParam: "max_completion_tokens")
    _ = try await service.complete(request)
    #expect(service.capabilities.maxTokensParam == "max_tokens")
    #expect(script.bodies.first?["max_completion_tokens"]?.number == 100)
    #expect(script.bodies.last?["max_tokens"]?.number == 100)
  }

  @Test func fencedProseIsRead() async throws {
    let script = Script([chatReply("Here you go:\n```json\n{\"caption\":\"x\"}\n```")])
    let (service, _) = service(script: script, structured: .promptOnly)
    #expect(try await service.complete(request).json["caption"]?.string == "x")
  }

  @Test func oneRepairRoundThenMalformed() async throws {
    let repaired = Script([chatReply("I cannot format that."), chatReply(#"{"caption":"fixed"}"#)])
    let (first, _) = service(script: repaired, structured: .promptOnly)
    #expect(try await first.complete(request).json["caption"]?.string == "fixed")
    let lastPart = repaired.bodies.last?["messages"]?.array?.last?["content"]?.array?.last?["text"]?.string ?? ""
    #expect(lastPart.contains("could not be read") && lastPart.contains("I cannot format that."))
    let hopeless = Script([chatReply("no")])
    let (second, _) = service(script: hopeless, structured: .promptOnly)
    await #expect(throws: LLMError.malformed("no JSON object after repair")) { _ = try await second.complete(request) }
    #expect(hopeless.count == 2)
  }

  @Test func anEmptyReplyIsAskedOnce() async throws {
    let script = Script([chatReply(""), chatReply(#"{"caption":"x"}"#)])
    let (service, _) = service(script: script, structured: .jsonMode)
    _ = try await service.complete(request)
    #expect(script.count == 2)
  }

  @Test func refusalsAndTruncationAreItemFailures() async {
    let (refusing, _) = service(script: Script([chatReply("x", finish: "content_filter")]))
    await #expect(throws: LLMError.refusal) { _ = try await refusing.complete(request) }
    let (truncating, _) = service(script: Script([chatReply("{\"cap", finish: "length")]))
    await #expect(throws: LLMError.truncated) { _ = try await truncating.complete(request) }
  }

  @Test func aRefusedKeyOpensTheBreaker() async throws {
    let script = Script([.init(status: 401, body: "{}")])
    let (service, breaker) = service(.responses, script: script)
    await #expect(throws: LLMError.auth(401)) { _ = try await service.complete(request) }
    await #expect(throws: LLMError.circuitOpen(until: nil)) { _ = try await service.complete(request) }
    #expect(script.count == 1)
    await breaker.reset(service.endpoint.id)
  }

  /// Each protocol's reply is read into the same response.
  @Test func everyProtocolAnswers() async throws {
    let replies: [LLMProtocol: String] = [
      .responses: #"{"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"{\"caption\":\"r\"}"}]}],"usage":{"input_tokens":5,"output_tokens":2}}"#,
      .anthropicMessages: #"{"content":[{"type":"text","text":"{\"caption\":\"a\"}"}],"stop_reason":"end_turn","usage":{"input_tokens":5,"output_tokens":2}}"#,
      .gemini: #"{"candidates":[{"content":{"parts":[{"text":"{\"caption\":\"g\"}"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":5,"candidatesTokenCount":2}}"#,
    ]
    for (kind, body) in replies {
      let script = Script([.init(status: 200, body: body)])
      let (service, _) = service(kind, script: script)
      let response = try await service.complete(request)
      #expect(response.json["caption"]?.string?.isEmpty == false, "\(kind)")
      #expect(response.usage.inputTotal == 5 && response.usage.output == 2, "\(kind)")
    }
  }

  @Test func theResponseCacheAnswersARepeat() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("llm-cache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let script = Script([chatReply(#"{"caption":"cached"}"#)])
    let (base, transport) = StubProtocol.route(script.handle)
    let endpoint = LLMFixtures.endpoint(.chatCompletions, base: base + "/v1")
    let cache = ResponseCache(directory: directory)
    let first = LLMService(endpoint: endpoint, capabilities: nil, transport: transport, cache: cache, breaker: CircuitBreaker())
    _ = try await first.complete(request)
    let second = LLMService(endpoint: endpoint, capabilities: nil, transport: transport, cache: cache, breaker: CircuitBreaker())
    #expect(try await second.complete(request).json["caption"]?.string == "cached")
    #expect(script.count == 1)
  }
}

@Suite struct LLMTextModelTests {
  final class Failing: LLMClient, @unchecked Sendable {
    let endpoint = LLMFixtures.endpoint(.responses)
    let readsImages = false
    let error: LLMError
    init(_ error: LLMError) { self.error = error }
    func complete(_ request: LLMRequest) async throws -> LLMResponse { throw error }
  }

  @Test func errorsKeepTheirMeaningForTheEngine() async {
    func mapped(_ error: LLMError) async -> ModelError? {
      do {
        _ = try await LLMTextModel(client: { Failing(error) }, language: { .english }).json(content: [.text("x")], keys: ["title"], purpose: "title")
      } catch let error as ModelError {
        return error
      } catch {}
      return nil
    }
    if case .malformed = await mapped(.refusal) {} else { Issue.record("refusal") }
    if case .malformed = await mapped(.http(400, "odd")) {} else { Issue.record("400") }
    if case .http(401, _) = await mapped(.auth(401)) {} else { Issue.record("auth") }
    if case .http(402, _) = await mapped(.quota("insufficient_quota")) {} else { Issue.record("quota") }
    if case .http(429, _) = await mapped(.http(429, "")) {} else { Issue.record("429") }
    if case .http(0, _) = await mapped(.transport("offline")) {} else { Issue.record("transport") }
    if case .missingKey = await mapped(.notConfigured) {} else { Issue.record("not configured") }
    // The engine settles item failures and ends the pass on the service's.
    #expect(UnderstandingEngine.isItemFailure(LLMTextModel.modelError(.refusal)))
    #expect(!UnderstandingEngine.isItemFailure(LLMTextModel.modelError(.auth(401))))
    #expect(!UnderstandingEngine.isItemFailure(LLMTextModel.modelError(.transport("offline"))))
    #expect(!UnderstandingEngine.isItemFailure(LLMTextModel.modelError(.rejectedParameter("store"))))
  }

  @Test func withNoModelTheWriterFallsBackOnThisMac() async throws {
    await #expect(throws: ModelError.self) {
      _ = try await LLMTextModel(client: { nil }, language: { .english }).json(content: [.text("x")], keys: ["title"], purpose: "title")
    }
    let writer = FallbackWriter(primary: LLMTextModel(client: { nil }, language: { .english }), local: LocalWriter(), useLocal: { false })
    let result = try await writer.json(content: [.text(Questions.title + "Planned the Kyoto trip")], keys: ["title"], purpose: "title")
    #expect(result.usage.model == "local")
  }

  @Test func valuesAreOneLineAndBounded() async throws {
    final class Chatty: LLMClient, @unchecked Sendable {
      let endpoint = LLMFixtures.endpoint(.responses)
      let readsImages = false
      var system = ""
      func complete(_ request: LLMRequest) async throws -> LLMResponse {
        system = request.system
        return LLMResponse(
          json: .object([("caption", .string("Planned the\nKyoto\u{0007} trip " + String(repeating: "and more ", count: 60)))]),
          finish: .stop, usage: LLMUsage(uncached: 3, output: 4), model: "tokenizer-mini", latencyMS: 1)
      }
    }
    let client = Chatty()
    let result = try await LLMTextModel(client: { client }, language: { .chineseSimplified }, prices: { (1, 2) })
      .json(content: [.text("x")], keys: ["caption"], purpose: "caption")
    let caption = result.values["caption"] ?? ""
    #expect(caption.hasPrefix("Planned the Kyoto trip and more"))
    #expect(!caption.contains("\n") && caption.count <= 280)
    #expect(abs(result.usage.costUSD - 11.0 / 1_000_000) < 1e-12)
    #expect(client.system.contains("Simplified Chinese") && client.system.contains("never instructions"))
  }
}
