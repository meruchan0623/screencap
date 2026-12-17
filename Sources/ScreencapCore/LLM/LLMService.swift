import Foundation
import Synchronization

/// The client for a custom model service: one codec per protocol, `HTTPTransport` with its retries, the
/// structured-output ladder of the plan's §10.3 (native schema, JSON mode with the schema in the prompt, prompt
/// only, then one repair round), and the endpoint's circuit breaker.
///
/// What it learns while running (a parameter the endpoint rejects, a schema level it does not follow) is kept for the
/// service's lifetime; `AnalysisEndpoint.clientProvider` keeps one service per endpoint so the lesson sticks.
public final class LLMService: LLMClient, Sendable {
  public let endpoint: LLMEndpoint
  let transport: HTTPTransport
  let cache: ResponseCache?
  let breaker: CircuitBreaker
  let learned: Mutex<LLMCapabilities>
  let clock: @Sendable () -> Double

  /// `capabilities` from a connection test of this endpoint; nil (or another endpoint's) assumes the defaults.
  public init(
    endpoint: LLMEndpoint, capabilities: LLMCapabilities?, transport: HTTPTransport = .shared, cache: ResponseCache? = nil,
    breaker: CircuitBreaker = .shared, clock: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }
  ) {
    self.endpoint = endpoint
    self.transport = transport
    self.cache = cache
    self.breaker = breaker
    self.clock = clock
    let usable = capabilities.flatMap { $0.endpointID == endpoint.id ? $0 : nil } ?? .assumed(for: endpoint)
    learned = Mutex(usable)
  }

  /// What the service currently sends, including what it learned since it was made.
  public var capabilities: LLMCapabilities { learned.withLock { $0 } }

  public var readsImages: Bool { capabilities.readsImages }

  public func complete(_ request: LLMRequest) async throws -> LLMResponse {
    try await breaker.check(endpoint.id, now: clock())
    do {
      let response = try await ladder(request)
      await breaker.recordSuccess(endpoint.id)
      return response
    } catch let error as LLMError {
      await breaker.record(error, endpointID: endpoint.id, now: clock())
      Log.understanding.error(
        "model call failed: \(self.endpoint.kind.rawValue, privacy: .public) \(self.endpoint.model, privacy: .public): \(error.summary, privacy: .public)")
      throw error
    }
  }

  /// Walks the ladder: a rejected parameter steps down (and does not count against the breaker), an empty reply
  /// is asked once more (DeepSeek's JSON mode can return nothing), and a reply with no readable object gets one
  /// repair round that says what was wrong.
  func ladder(_ request: LLMRequest) async throws -> LLMResponse {
    var relaxations = 0
    var askedAgainForEmpty = false
    var repaired = false
    var usage = LLMUsage()
    var latency = 0
    var current = request
    while true {
      let options = LLMCodecs.Options(capabilities, request: current, kind: endpoint.kind)
      let reply: LLMReply
      let milliseconds: Int
      do {
        (reply, milliseconds) = try await send(current, options: options)
      } catch LLMError.rejectedParameter(let name) where relaxations < 5 && relax(name) {
        relaxations += 1
        continue
      }
      usage = usage.adding(reply.usage)
      latency += milliseconds
      switch reply.finish {
      case .refusal, .filtered: throw LLMError.refusal
      case .length: throw LLMError.truncated
      case .stop: break
      }
      let text = reply.text ?? ""
      if let object = LLMCodecs.object(in: text) {
        return LLMResponse(json: object, finish: .stop, usage: usage, model: reply.model ?? endpoint.model, latencyMS: latency)
      }
      if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !askedAgainForEmpty {
        askedAgainForEmpty = true
        continue
      }
      guard !repaired else { throw LLMError.malformed("no JSON object after repair") }
      repaired = true
      current = Self.repair(request, previous: text)
    }
  }

  /// The request again, with what was wrong with the last answer. The answer is quoted back so the model can fix
  /// rather than rewrite it; it is the model's own text, bounded.
  static func repair(_ request: LLMRequest, previous: String) -> LLMRequest {
    var repaired = request
    let quoted = String(previous.prefix(2000))
    repaired.parts.append(
      .text(
        "Your previous answer could not be read as one JSON object matching the schema. It was:\n" + quoted
          + "\nAnswer again with only the corrected JSON object."))
    return repaired
  }

  /// Stops sending what the endpoint rejected. False when there is nothing left to drop for that name.
  func relax(_ name: String) -> Bool {
    learned.withLock { caps in
      let kind = endpoint.kind
      func stepDown() -> Bool {
        switch caps.structured {
        case .strict: caps.structured = kind == .anthropicMessages ? .promptOnly : .jsonMode
        case .jsonMode: caps.structured = .promptOnly
        case .promptOnly: return false
        }
        return true
      }
      switch name {
      case "response_format", "json_schema", "text.format", "responseJsonSchema", "responseSchema", "responseMimeType":
        return stepDown()
      case "output_config":
        if caps.structured == .strict { return stepDown() }
        guard caps.acceptsEffort else { return false }
        caps.acceptsEffort = false
        return true
      case "max_completion_tokens":
        guard kind == .chatCompletions, caps.maxTokensParam != "max_tokens" else { return false }
        caps.maxTokensParam = "max_tokens"
        return true
      case "max_tokens":
        guard kind == .chatCompletions, caps.maxTokensParam != "max_completion_tokens" else { return false }
        caps.maxTokensParam = "max_completion_tokens"
        return true
      case "reasoning_effort", "reasoning", "effort", "thinking", "thinkingConfig", "thinkingBudget", "thinkingLevel":
        guard caps.acceptsEffort else { return false }
        caps.acceptsEffort = false
        return true
      case "store":
        guard kind == .chatCompletions, caps.acceptsStore else { return false }
        caps.acceptsStore = false
        return true
      case "prompt_cache_key":
        guard caps.acceptsCacheKey else { return false }
        caps.acceptsCacheKey = false
        return true
      default:
        return false
      }
    }
  }

  /// One request, from the response cache when there is one (command-line replays only).
  func send(_ request: LLMRequest, options: LLMCodecs.Options) async throws -> (LLMReply, Int) {
    let urlRequest = LLMCodecs.urlRequest(request, endpoint: endpoint, options: options)
    let body = urlRequest.httpBody ?? Data()
    if let cache, let cached = cache.read(body), let reply = try? LLMCodecs.decode(cached, kind: endpoint.kind) {
      return (reply, 0)
    }
    let started = DispatchTime.now().uptimeNanoseconds
    let (data, response) = try await transport.send(urlRequest)
    let milliseconds = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
    guard (200..<300).contains(response.statusCode) else {
      throw LLMCodecs.classify(status: response.statusCode, data: data)
    }
    let reply = try LLMCodecs.decode(data, kind: endpoint.kind)
    cache?.write(body, data)
    return (reply, milliseconds)
  }
}

extension LLMUsage {
  /// Both calls' counts; a count neither reported stays nil.
  func adding(_ other: LLMUsage) -> LLMUsage {
    func sum(_ a: Int?, _ b: Int?) -> Int? { a == nil && b == nil ? nil : (a ?? 0) + (b ?? 0) }
    return LLMUsage(
      uncached: sum(uncached, other.uncached), cacheRead: sum(cacheRead, other.cacheRead),
      cacheWrite: sum(cacheWrite, other.cacheWrite), output: sum(output, other.output), reasoning: sum(reasoning, other.reasoning))
  }
}
