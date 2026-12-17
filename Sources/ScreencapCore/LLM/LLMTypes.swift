import CryptoKit
import Foundation

/// The wire protocols a custom model service can speak.
public enum LLMProtocol: String, Codable, CaseIterable, Sendable {
  case chatCompletions, responses, anthropicMessages, gemini
}

/// How much reasoning to ask for: none where the service allows it, else the lowest it accepts.
public enum LLMEffort: String, Codable, Sendable {
  case off, low
}

/// A piece of a request's user content.
public enum LLMPart: Sendable, Hashable {
  case text(String)
  /// A JPEG.
  case image(Data)
}

/// A named JSON schema in the portable subset every protocol accepts: an object root, every property required,
/// `additionalProperties: false`, no length constraints (checked locally instead).
public struct LLMSchema: Sendable, Hashable {
  public var name: String
  public var json: JSONValue

  public init(name: String, json: JSONValue) {
    self.name = name
    self.json = json
  }
}

/// One single-turn request: a system prompt, user content, and the JSON object it must return.
public struct LLMRequest: Sendable {
  public var system: String
  public var parts: [LLMPart]
  public var schema: LLMSchema
  public var maxOutputTokens: Int
  public var effort: LLMEffort?
  /// OpenAI's `prompt_cache_key`, sent only where the endpoint accepts it.
  public var cacheKey: String?
  /// Several requests with this prefix are queued: worth Anthropic's `cache_control`.
  public var batchHint: Bool

  public init(
    system: String, parts: [LLMPart], schema: LLMSchema, maxOutputTokens: Int, effort: LLMEffort? = .low,
    cacheKey: String? = nil, batchHint: Bool = false
  ) {
    self.system = system
    self.parts = parts
    self.schema = schema
    self.maxOutputTokens = maxOutputTokens
    self.effort = effort
    self.cacheKey = cacheKey
    self.batchHint = batchHint
  }
}

/// Token counts as the service reported them; a count it did not report stays nil rather than 0.
public struct LLMUsage: Sendable, Hashable, Codable {
  public var uncached: Int?
  public var cacheRead: Int?
  public var cacheWrite: Int?
  public var output: Int?
  public var reasoning: Int?

  public init(uncached: Int? = nil, cacheRead: Int? = nil, cacheWrite: Int? = nil, output: Int? = nil, reasoning: Int? = nil) {
    self.uncached = uncached
    self.cacheRead = cacheRead
    self.cacheWrite = cacheWrite
    self.output = output
    self.reasoning = reasoning
  }

  public var inputTotal: Int { (uncached ?? 0) + (cacheRead ?? 0) + (cacheWrite ?? 0) }
}

public enum LLMFinish: String, Sendable, Codable {
  case stop, length, refusal, filtered
}

public struct LLMResponse: Sendable {
  /// The returned JSON object.
  public var json: JSONValue
  public var finish: LLMFinish
  public var usage: LLMUsage
  public var model: String
  public var latencyMS: Int

  public init(json: JSONValue, finish: LLMFinish, usage: LLMUsage, model: String, latencyMS: Int) {
    self.json = json
    self.finish = finish
    self.usage = usage
    self.model = model
    self.latencyMS = latencyMS
  }
}

/// Why a request to a custom model failed. `summary` never carries any part of the request or the response body,
/// so it can be logged publicly and shown in Settings.
public enum LLMError: Error, Sendable, CustomStringConvertible, Equatable {
  /// No endpoint is configured.
  case notConfigured
  /// 401 or 403: the key is wrong or lacks access. Opens the breaker until the settings change.
  case auth(Int)
  /// Billing, spend limit or insufficient quota. Opens the breaker until the settings change.
  case quota(String)
  case contextTooLong
  /// A 400 that names a parameter the endpoint does not accept.
  case rejectedParameter(String)
  /// The model refused, or the provider filtered the content.
  case refusal
  /// The answer hit the output limit before the JSON closed.
  case truncated
  /// No JSON object could be read even after the fallback ladder and the repair round.
  case malformed(String)
  /// Any other status; the string is the provider's short error code or message, never the body.
  case http(Int, String)
  /// The network failed.
  case transport(String)
  case circuitOpen(until: Double?)

  /// A failure that belongs to this one item's input and would repeat on it, rather than the service's.
  public var isItemFailure: Bool {
    switch self {
    case .refusal, .malformed, .truncated: true
    case .http(let status, _): status == 400 || status == 422
    default: false
    }
  }

  public var summary: String {
    switch self {
    case .notConfigured: "no model configured"
    case .auth(let status): "HTTP \(status): the key was refused"
    case .quota(let message): message.isEmpty ? "quota or spend limit reached" : "quota or spend limit reached: \(message)"
    case .contextTooLong: "the input was longer than the model's context"
    case .rejectedParameter(let name): "the service rejected the parameter \(name)"
    case .refusal: "the model refused or the content was filtered"
    case .truncated: "the answer was cut off at the output limit"
    case .malformed(let what): "an answer the app could not read (\(what))"
    case .http(let status, let code): code.isEmpty ? "HTTP \(status)" : "HTTP \(status): \(code)"
    case .transport(let what): "network error: \(what)"
    case .circuitOpen: "paused after repeated failures"
    }
  }

  public var description: String { summary }
}

/// A configured model service: where requests go, how, and which model answers.
public struct LLMEndpoint: Sendable, Hashable {
  public var kind: LLMProtocol
  public var baseURL: URL
  public var model: String
  /// Empty or nil only makes sense for a model on this Mac (Ollama, LM Studio).
  public var apiKey: String?
  public var timeout: TimeInterval
  public var concurrency: Int
  /// Identifies protocol + base + model, so probe results and spend stay with the endpoint they were measured on.
  /// It is derived from no secret.
  public var id: String
  public var isLocal: Bool

  /// Nil when the address is not safe to send screen text to (HTTPS, or plain HTTP only to this Mac) or no model is named.
  public init?(kind: LLMProtocol, baseURL: String, model: String, apiKey: String?) {
    let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !model.isEmpty, let url = Self.normalizedBase(baseURL, kind: kind) else { return nil }
    self.kind = kind
    self.baseURL = url
    self.model = model
    let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.apiKey = (key?.isEmpty ?? true) ? nil : key
    isLocal = Self.isLocalHost(url)
    timeout = isLocal ? 300 : 120
    concurrency = isLocal ? 1 : 2
    id = Self.identifier(kind: kind, base: url, model: model)
  }

  public static func identifier(kind: LLMProtocol, base: URL, model: String) -> String {
    let digest = SHA256.hash(data: Data("\(kind.rawValue)|\(base.absoluteString)|\(model)".utf8))
    return String(digest.map { String(format: "%02x", $0) }.joined().prefix(12))
  }

  static let localHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]

  static func host(_ url: URL) -> String {
    (url.host(percentEncoded: false) ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
  }

  static func isLocalHost(_ url: URL) -> Bool { localHosts.contains(host(url)) }

  /// The base every request path is appended to, the same whichever form the person pasted: `https://host`,
  /// `https://host/v1` or a full `…/chat/completions` all give one result, so a path never doubles into `/v1/v1`.
  /// Chat Completions and Responses keep their version segment (`/v1`, added when the address has no path);
  /// Anthropic and Gemini bases stop before it, since their paths add it. Credentials, query and fragment are refused
  /// or dropped. Nil for anything but HTTPS, or HTTP to localhost, 127.0.0.1 or ::1.
  public static func normalizedBase(_ raw: String, kind: LLMProtocol) -> URL? {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return nil }
    if !text.contains("://") { text = "https://" + text }
    guard var components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
      let rawHost = components.host, !rawHost.isEmpty
    else { return nil }
    guard components.user == nil, components.password == nil else { return nil }
    let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    switch scheme {
    case "https": break
    case "http": guard localHosts.contains(host) else { return nil }
    default: return nil
    }
    components.scheme = scheme
    components.query = nil
    components.fragment = nil
    var segments = components.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    // Endpoint suffixes pasted from documentation.
    func dropSuffix(_ suffix: [String]) -> Bool {
      guard segments.count >= suffix.count,
        zip(segments.suffix(suffix.count), suffix).allSatisfy({ $0.lowercased() == $1 })
      else { return false }
      segments.removeLast(suffix.count)
      return true
    }
    if let last = segments.last, last.lowercased().contains(":generatecontent") || last.lowercased().contains(":streamgeneratecontent"),
      segments.count >= 2, segments[segments.count - 2].lowercased() == "models"
    {
      segments.removeLast(2)
    }
    _ = dropSuffix(["chat", "completions"]) || dropSuffix(["responses"]) || dropSuffix(["messages"]) || dropSuffix(["models"])
    // `/v1/v1` and the like collapse to one.
    var collapsed: [String] = []
    for segment in segments where !(segment.lowercased().hasPrefix("v1") && collapsed.last?.lowercased() == segment.lowercased()) {
      collapsed.append(segment)
    }
    segments = collapsed
    switch kind {
    case .chatCompletions, .responses:
      if segments.isEmpty { segments = ["v1"] }
    case .anthropicMessages:
      if segments.last?.lowercased() == "v1" { segments.removeLast() }
    case .gemini:
      if let last = segments.last?.lowercased(), ["v1", "v1beta", "v1alpha"].contains(last) { segments.removeLast() }
    }
    components.path = segments.isEmpty ? "" : "/" + segments.joined(separator: "/")
    return components.url
  }
}

/// How far an endpoint follows a JSON schema, best first.
public enum StructuredLevel: String, Sendable, Codable, CaseIterable {
  /// The protocol's native strict schema.
  case strict
  /// JSON mode (or, for Gemini, the older `responseSchema`), with the schema written into the prompt.
  case jsonMode
  /// JSON asked for in the prompt only; the outermost object is cut out of the reply.
  case promptOnly
}

/// What the connection test found an endpoint accepts. Stored in settings for the endpoint whose `id` it names.
public struct LLMCapabilities: Sendable, Codable, Hashable {
  public var endpointID: String
  public var structured: StructuredLevel
  /// Chat Completions: `max_completion_tokens` or `max_tokens`.
  public var maxTokensParam: String?
  public var acceptsEffort: Bool
  public var acceptsStore: Bool
  public var acceptsCacheKey: Bool
  public var readsImages: Bool
  public var reportsCacheUsage: Bool
  public var probedAt: Double
  /// The lowest reasoning setting the endpoint accepted, in the protocol's own words (`none`, `minimal`, `low`;
  /// for Gemini `budget:0` or `level:minimal`). Nil sends the protocol's `low`.
  public var lowestEffort: String?

  public init(
    endpointID: String, structured: StructuredLevel, maxTokensParam: String? = nil, acceptsEffort: Bool,
    acceptsStore: Bool, acceptsCacheKey: Bool, readsImages: Bool, reportsCacheUsage: Bool, probedAt: Double,
    lowestEffort: String? = nil
  ) {
    self.endpointID = endpointID
    self.structured = structured
    self.maxTokensParam = maxTokensParam
    self.acceptsEffort = acceptsEffort
    self.acceptsStore = acceptsStore
    self.acceptsCacheKey = acceptsCacheKey
    self.readsImages = readsImages
    self.reportsCacheUsage = reportsCacheUsage
    self.probedAt = probedAt
    self.lowestEffort = lowestEffort
  }

  /// Unknown or missing values fall back, so a capability record written by another build still loads.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    endpointID = (try? c.decodeIfPresent(String.self, forKey: .endpointID)) ?? nil ?? ""
    structured = (try? c.decodeIfPresent(StructuredLevel.self, forKey: .structured)) ?? nil ?? .promptOnly
    maxTokensParam = (try? c.decodeIfPresent(String.self, forKey: .maxTokensParam)) ?? nil
    acceptsEffort = (try? c.decodeIfPresent(Bool.self, forKey: .acceptsEffort)) ?? nil ?? false
    acceptsStore = (try? c.decodeIfPresent(Bool.self, forKey: .acceptsStore)) ?? nil ?? false
    acceptsCacheKey = (try? c.decodeIfPresent(Bool.self, forKey: .acceptsCacheKey)) ?? nil ?? false
    readsImages = (try? c.decodeIfPresent(Bool.self, forKey: .readsImages)) ?? nil ?? false
    reportsCacheUsage = (try? c.decodeIfPresent(Bool.self, forKey: .reportsCacheUsage)) ?? nil ?? false
    probedAt = (try? c.decodeIfPresent(Double.self, forKey: .probedAt)) ?? nil ?? 0
    lowestEffort = (try? c.decodeIfPresent(String.self, forKey: .lowestEffort)) ?? nil
  }

  /// What to assume before a connection test: the native schema (the ladder steps down on rejection), and the
  /// OpenAI-only parameters only on OpenAI's own host.
  public static func assumed(for endpoint: LLMEndpoint) -> LLMCapabilities {
    let host = LLMEndpoint.host(endpoint.baseURL)
    let openAI = host == "api.openai.com"
    let effort: Bool
    switch endpoint.kind {
    case .chatCompletions: effort = openAI
    case .responses: effort = true
    case .anthropicMessages: effort = host == "api.anthropic.com"
    case .gemini: effort = false
    }
    return LLMCapabilities(
      endpointID: endpoint.id, structured: .strict,
      maxTokensParam: endpoint.kind == .chatCompletions ? (openAI ? "max_completion_tokens" : "max_tokens") : nil,
      acceptsEffort: effort, acceptsStore: openAI || endpoint.kind == .responses, acceptsCacheKey: openAI,
      readsImages: false, reportsCacheUsage: false, probedAt: 0)
  }
}

/// A client the digest pipeline and the text model call. `LLMService` is the real one; tests stub it.
public protocol LLMClient: Sendable {
  var endpoint: LLMEndpoint { get }
  var readsImages: Bool { get }
  func complete(_ request: LLMRequest) async throws -> LLMResponse
}
