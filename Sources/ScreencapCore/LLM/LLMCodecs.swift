import Foundation

/// What one reply said, read from any of the four protocols.
struct LLMReply: Sendable {
  /// The visible text the model wrote (reasoning parts left out); nil when it wrote none.
  var text: String?
  var finish: LLMFinish
  var usage: LLMUsage
  var model: String?
}

/// The request bodies and reply readers of the four wire protocols. Pure: no network, so the bodies are tested
/// byte for byte.
enum LLMCodecs {
  /// The settings a body is built with: what the endpoint accepts and how far down the structured-output ladder it is.
  struct Options: Sendable, Hashable {
    var level: StructuredLevel
    var maxTokensParam: String?
    var effort: String?
    var store: Bool
    var cacheKey: Bool

    init(level: StructuredLevel, maxTokensParam: String? = nil, effort: String? = nil, store: Bool = false, cacheKey: Bool = false) {
      self.level = level
      self.maxTokensParam = maxTokensParam
      self.effort = effort
      self.store = store
      self.cacheKey = cacheKey
    }

    /// The options a request gets on an endpoint with these capabilities.
    init(_ capabilities: LLMCapabilities, request: LLMRequest, kind: LLMProtocol) {
      level = capabilities.structured
      maxTokensParam = capabilities.maxTokensParam
      effort = capabilities.acceptsEffort ? request.effort.map { LLMCodecs.effortValue($0, lowest: capabilities.lowestEffort, kind: kind) } : nil
      store = capabilities.acceptsStore
      cacheKey = capabilities.acceptsCacheKey
    }
  }

  static let anthropicVersion = "2023-06-01"

  /// The wire value for an effort: `off` is the lowest the endpoint accepted, `low` is low.
  static func effortValue(_ effort: LLMEffort, lowest: String?, kind: LLMProtocol) -> String {
    switch (kind, effort) {
    case (.gemini, .off): return lowest ?? "level:low"
    case (.gemini, .low): return (lowest ?? "level:low").hasPrefix("budget:") ? "budget:512" : "level:low"
    case (_, .off): return lowest ?? "low"
    case (_, .low): return "low"
    }
  }

  // MARK: - Requests

  static func url(_ endpoint: LLMEndpoint) -> URL {
    let base = endpoint.baseURL.absoluteString
    let path: String
    switch endpoint.kind {
    case .chatCompletions: path = "/chat/completions"
    case .responses: path = "/responses"
    case .anthropicMessages: path = "/v1/messages"
    case .gemini:
      let model = endpoint.model.hasPrefix("models/") ? String(endpoint.model.dropFirst(7)) : endpoint.model
      let escaped = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? model
      path = "/v1beta/models/\(escaped):generateContent"
    }
    return URL(string: base + path)!
  }

  static func urlRequest(_ request: LLMRequest, endpoint: LLMEndpoint, options: Options) -> URLRequest {
    var urlRequest = URLRequest(url: url(endpoint))
    urlRequest.httpMethod = "POST"
    urlRequest.timeoutInterval = endpoint.timeout
    urlRequest.httpBody = body(request, endpoint: endpoint, options: options).data
    urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
    urlRequest.setValue("Screencap", forHTTPHeaderField: "User-Agent")
    for (name, value) in headers(endpoint) { urlRequest.setValue(value, forHTTPHeaderField: name) }
    return urlRequest
  }

  static func headers(_ endpoint: LLMEndpoint) -> [(String, String)] {
    let key = endpoint.apiKey ?? ""
    switch endpoint.kind {
    case .chatCompletions, .responses:
      return key.isEmpty ? [] : [("Authorization", "Bearer \(key)")]
    case .anthropicMessages:
      return (key.isEmpty ? [] : [("x-api-key", key)]) + [("anthropic-version", anthropicVersion)]
    case .gemini:
      return key.isEmpty ? [] : [("x-goog-api-key", key)]
    }
  }

  /// The system prompt, with the schema written into it below the native-schema level.
  static func system(_ request: LLMRequest, level: StructuredLevel) -> String {
    guard level != .strict else { return request.system }
    return request.system + "\n\nReply with only one JSON object and nothing else: no code fences, no comments. "
      + "It must match this JSON schema: " + request.schema.json.serialized()
  }

  static func body(_ request: LLMRequest, endpoint: LLMEndpoint, options: Options) -> JSONValue {
    switch endpoint.kind {
    case .chatCompletions: chatBody(request, model: endpoint.model, options: options)
    case .responses: responsesBody(request, model: endpoint.model, options: options)
    case .anthropicMessages: anthropicBody(request, model: endpoint.model, options: options)
    case .gemini: geminiBody(request, options: options)
    }
  }

  static func dataURL(_ jpeg: Data) -> String { "data:image/jpeg;base64," + jpeg.base64EncodedString() }

  static func chatBody(_ request: LLMRequest, model: String, options: Options) -> JSONValue {
    let content: JSONValue
    if request.parts.count == 1, case .text(let text) = request.parts[0] {
      content = .string(text)
    } else {
      content = .array(
        request.parts.map { part in
          switch part {
          case .text(let text): .object([("type", "text"), ("text", .string(text))])
          case .image(let jpeg): .object([("type", "image_url"), ("image_url", .object([("url", .string(dataURL(jpeg)))]))])
          }
        })
    }
    let format: JSONValue? =
      switch options.level {
      case .strict:
        .object([
          ("type", "json_schema"),
          ("json_schema", .object([("name", .string(request.schema.name)), ("strict", true), ("schema", request.schema.json)])),
        ])
      case .jsonMode: .object([("type", "json_object")])
      case .promptOnly: nil
      }
    return .fields([
      ("model", .string(model)),
      (
        "messages",
        .array([
          .object([("role", "system"), ("content", .string(system(request, level: options.level)))]),
          .object([("role", "user"), ("content", content)]),
        ])
      ),
      ("response_format", format),
      (options.maxTokensParam ?? "max_tokens", .number(Double(request.maxOutputTokens))),
      ("reasoning_effort", options.effort.map { .string($0) }),
      ("store", options.store ? .bool(false) : nil),
      ("prompt_cache_key", options.cacheKey ? request.cacheKey.map { .string($0) } : nil),
    ])
  }

  /// Responses always carries `store: false`: the API keeps every response for later by default, and Screencap
  /// never chains them (`previous_response_id`), so there is nothing to keep it for.
  static func responsesBody(_ request: LLMRequest, model: String, options: Options) -> JSONValue {
    let content = JSONValue.array(
      request.parts.map { part in
        switch part {
        case .text(let text): .object([("type", "input_text"), ("text", .string(text))])
        case .image(let jpeg): .object([("type", "input_image"), ("image_url", .string(dataURL(jpeg)))])
        }
      })
    let format: JSONValue? =
      switch options.level {
      case .strict:
        .object([("format", .object([("type", "json_schema"), ("name", .string(request.schema.name)), ("strict", true), ("schema", request.schema.json)]))])
      case .jsonMode: .object([("format", .object([("type", "json_object")]))])
      case .promptOnly: nil
      }
    return .fields([
      ("model", .string(model)),
      ("instructions", .string(system(request, level: options.level))),
      ("input", .array([.object([("role", "user"), ("content", content)])])),
      ("text", format),
      ("max_output_tokens", .number(Double(request.maxOutputTokens))),
      ("reasoning", options.effort.map { .object([("effort", .string($0))]) }),
      ("store", false),
      ("prompt_cache_key", options.cacheKey ? request.cacheKey.map { .string($0) } : nil),
    ])
  }

  /// Anthropic: images before the text that refers to them; never `temperature`, `top_p` or `top_k` (current
  /// models reject them) and no forced `tool_choice` (rejected on several current models). JSON mode does not exist
  /// there, so below the native schema it is prompt-only.
  static func anthropicBody(_ request: LLMRequest, model: String, options: Options) -> JSONValue {
    let images = request.parts.compactMap { part -> JSONValue? in
      guard case .image(let jpeg) = part else { return nil }
      return .object([
        ("type", "image"),
        ("source", .object([("type", "base64"), ("media_type", "image/jpeg"), ("data", .string(jpeg.base64EncodedString()))])),
      ])
    }
    let texts = request.parts.compactMap { part -> JSONValue? in
      guard case .text(let text) = part else { return nil }
      return .object([("type", "text"), ("text", .string(text))])
    }
    let level: StructuredLevel = options.level == .strict ? .strict : .promptOnly
    let systemBlock = JSONValue.fields([
      ("type", "text"), ("text", .string(system(request, level: level))),
      ("cache_control", request.batchHint ? .object([("type", "ephemeral")]) : nil),
    ])
    var outputConfig: [(String, JSONValue)] = []
    if level == .strict { outputConfig.append(("format", .object([("type", "json_schema"), ("schema", request.schema.json)]))) }
    if let effort = options.effort { outputConfig.append(("effort", .string(effort))) }
    return .fields([
      ("model", .string(model)),
      ("max_tokens", .number(Double(request.maxOutputTokens))),
      ("system", .array([systemBlock])),
      ("messages", .array([.object([("role", "user"), ("content", .array(images + texts))])])),
      ("output_config", outputConfig.isEmpty ? nil : .object(outputConfig)),
    ])
  }

  /// Gemini: `responseJsonSchema` (full JSON Schema) natively; one step down, `responseSchema`, the older OpenAPI
  /// subset that takes no `additionalProperties`.
  static func geminiBody(_ request: LLMRequest, options: Options) -> JSONValue {
    let parts = JSONValue.array(
      request.parts.map { part in
        switch part {
        case .text(let text): .object([("text", .string(text))])
        case .image(let jpeg): .object([("inline_data", .object([("mime_type", "image/jpeg"), ("data", .string(jpeg.base64EncodedString()))]))])
        }
      })
    var config: [(String, JSONValue)] = []
    switch options.level {
    case .strict:
      config.append(("responseMimeType", "application/json"))
      config.append(("responseJsonSchema", request.schema.json))
    case .jsonMode:
      config.append(("responseMimeType", "application/json"))
      config.append(("responseSchema", openAPISchema(request.schema.json)))
    case .promptOnly: break
    }
    config.append(("maxOutputTokens", .number(Double(request.maxOutputTokens))))
    if let effort = options.effort {
      if effort.hasPrefix("budget:"), let budget = Double(effort.dropFirst(7)) {
        config.append(("thinkingConfig", .object([("thinkingBudget", .number(budget))])))
      } else {
        let level = effort.hasPrefix("level:") ? String(effort.dropFirst(6)) : effort
        config.append(("thinkingConfig", .object([("thinkingLevel", .string(level))])))
      }
    }
    return .object([
      ("systemInstruction", .object([("parts", .array([.object([("text", .string(system(request, level: options.level)))])]))])),
      ("contents", .array([.object([("role", "user"), ("parts", parts)])])),
      ("generationConfig", .object(config)),
    ])
  }

  /// The schema without the keywords Gemini's OpenAPI subset rejects.
  static func openAPISchema(_ schema: JSONValue) -> JSONValue {
    switch schema {
    case .object(let pairs):
      .object(pairs.filter { $0.0 != "additionalProperties" && $0.0 != "$schema" }.map { ($0.0, openAPISchema($0.1)) })
    case .array(let items): .array(items.map(openAPISchema))
    default: schema
    }
  }

  // MARK: - Replies

  static func decode(_ data: Data, kind: LLMProtocol) throws -> LLMReply {
    guard let json = try? JSONValue.parse(data), json.pairs != nil else { throw LLMError.malformed("reply is not JSON") }
    switch kind {
    case .chatCompletions: return chatReply(json)
    case .responses: return responsesReply(json)
    case .anthropicMessages: return anthropicReply(json)
    case .gemini: return geminiReply(json)
    }
  }

  static func int(_ value: JSONValue?) -> Int? { value?.number.map { Int($0) } }

  static func chatReply(_ json: JSONValue) -> LLMReply {
    let choice = json["choices"]?.array?.first
    let message = choice?["message"]
    var text = message?["content"]?.string
    if text == nil, let parts = message?["content"]?.array {
      text = parts.compactMap { $0["text"]?.string }.joined()
    }
    var finish: LLMFinish =
      switch choice?["finish_reason"]?.string {
      case "length": .length
      case "content_filter": .filtered
      default: .stop
      }
    if let refusal = message?["refusal"]?.string, !refusal.isEmpty { finish = .refusal }
    let usage = json["usage"]
    let prompt = int(usage?["prompt_tokens"])
    let details = usage?["prompt_tokens_details"]
    var cacheRead = int(details?["cached_tokens"])
    let cacheWrite = int(details?["cache_write_tokens"]) ?? int(usage?["cache_creation_input_tokens"])
    var uncached = prompt.map { max(0, $0 - (cacheRead ?? 0) - (cacheWrite ?? 0)) }
    // DeepSeek reports its disk cache in its own fields.
    if let hit = int(usage?["prompt_cache_hit_tokens"]) {
      cacheRead = hit
      uncached = int(usage?["prompt_cache_miss_tokens"]) ?? prompt.map { max(0, $0 - hit) }
    }
    return LLMReply(
      text: text, finish: finish,
      usage: LLMUsage(
        uncached: uncached, cacheRead: cacheRead, cacheWrite: cacheWrite, output: int(usage?["completion_tokens"]),
        reasoning: int(usage?["completion_tokens_details"]?["reasoning_tokens"])),
      model: json["model"]?.string)
  }

  static func responsesReply(_ json: JSONValue) -> LLMReply {
    var texts: [String] = []
    var refused = false
    for item in json["output"]?.array ?? [] where item["type"]?.string == "message" {
      for part in item["content"]?.array ?? [] {
        switch part["type"]?.string {
        case "output_text": if let text = part["text"]?.string { texts.append(text) }
        case "refusal": refused = true
        default: break
        }
      }
    }
    var finish = LLMFinish.stop
    if json["status"]?.string == "incomplete" {
      finish = json["incomplete_details"]?["reason"]?.string == "content_filter" ? .filtered : .length
    }
    if refused { finish = .refusal }
    let usage = json["usage"]
    let input = int(usage?["input_tokens"])
    let cached = int(usage?["input_tokens_details"]?["cached_tokens"])
    return LLMReply(
      text: texts.isEmpty ? (json["output_text"]?.string) : texts.joined(), finish: finish,
      usage: LLMUsage(
        uncached: input.map { max(0, $0 - (cached ?? 0)) }, cacheRead: cached, cacheWrite: nil,
        output: int(usage?["output_tokens"]), reasoning: int(usage?["output_tokens_details"]?["reasoning_tokens"])),
      model: json["model"]?.string)
  }

  /// Anthropic's `input_tokens` already leaves out cache reads and writes.
  static func anthropicReply(_ json: JSONValue) -> LLMReply {
    let texts = (json["content"]?.array ?? []).filter { $0["type"]?.string == "text" }.compactMap { $0["text"]?.string }
    let finish: LLMFinish =
      switch json["stop_reason"]?.string {
      case "max_tokens", "model_context_window_exceeded": .length
      case "refusal": .refusal
      default: .stop
      }
    let usage = json["usage"]
    return LLMReply(
      text: texts.isEmpty ? nil : texts.joined(), finish: finish,
      usage: LLMUsage(
        uncached: int(usage?["input_tokens"]), cacheRead: int(usage?["cache_read_input_tokens"]),
        cacheWrite: int(usage?["cache_creation_input_tokens"]), output: int(usage?["output_tokens"]), reasoning: nil),
      model: json["model"]?.string)
  }

  /// Gemini counts thinking apart from the answer; `output` here includes it, as the other protocols' do, since
  /// both are billed as output.
  static func geminiReply(_ json: JSONValue) -> LLMReply {
    let candidate = json["candidates"]?.array?.first
    let texts = (candidate?["content"]?["parts"]?.array ?? []).filter { $0["thought"]?.bool != true }.compactMap { $0["text"]?.string }
    var finish: LLMFinish =
      switch candidate?["finishReason"]?.string {
      case "MAX_TOKENS": .length
      case "SAFETY", "RECITATION", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "IMAGE_SAFETY": .filtered
      default: .stop
      }
    if candidate == nil, json["promptFeedback"]?["blockReason"]?.string != nil { finish = .filtered }
    let usage = json["usageMetadata"]
    let prompt = int(usage?["promptTokenCount"])
    let cached = int(usage?["cachedContentTokenCount"])
    let candidates = int(usage?["candidatesTokenCount"])
    let thoughts = int(usage?["thoughtsTokenCount"])
    let output: Int? = candidates == nil && thoughts == nil ? nil : (candidates ?? 0) + (thoughts ?? 0)
    return LLMReply(
      text: texts.isEmpty ? nil : texts.joined(), finish: finish,
      usage: LLMUsage(uncached: prompt.map { max(0, $0 - (cached ?? 0)) }, cacheRead: cached, cacheWrite: nil, output: output, reasoning: thoughts),
      model: json["modelVersion"]?.string)
  }

  /// The JSON object in a reply: as it is, or cut out of code fences and prose (the prompt-only level).
  static func object(in text: String) -> JSONValue? {
    if let value = try? JSONValue.parse(text), value.pairs != nil { return value }
    guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
      let value = try? JSONValue.parse(String(text[start...end])), value.pairs != nil
    else { return nil }
    return value
  }

  // MARK: - Errors

  /// The parameters Screencap sends, longest first so `max_completion_tokens` is found before `max_tokens`.
  static let parameterNames = [
    "max_completion_tokens", "responseJsonSchema", "prompt_cache_key", "reasoning_effort", "responseMimeType",
    "response_format", "thinkingBudget", "thinkingConfig", "responseSchema", "thinkingLevel", "cache_control",
    "output_config", "json_schema", "max_tokens", "text.format", "reasoning", "thinking", "effort", "store",
  ]

  struct ProviderError: Sendable {
    var code: String
    var message: String
    var param: String?
  }

  /// The error code, message and parameter of an error body in any of the four shapes; the message is used only
  /// to classify and never leaves this file.
  static func providerError(_ data: Data) -> ProviderError {
    let json = try? JSONValue.parse(data)
    let error = json?["error"] ?? json
    let code = error?["code"]?.string ?? error?["status"]?.string ?? error?["type"]?.string ?? ""
    let message = error?["message"]?.string ?? ""
    return ProviderError(code: shortCode(code), message: message, param: error?["param"]?.string)
  }

  /// A code safe to show and log: letters, digits and `_.-`, at most 60 characters.
  static func shortCode(_ text: String) -> String {
    String(text.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "_.-".contains($0)) }.prefix(60))
  }

  static func isQuota(status: Int, _ error: ProviderError) -> Bool {
    if status == 402 { return true }
    let code = error.code.lowercased()
    if ["insufficient_quota", "billing_hard_limit_reached", "billing_not_active", "insufficient_balance"].contains(code) { return true }
    let message = error.message.lowercased()
    return ["credit balance", "insufficient balance", "insufficient_quota", "billing", "spend limit", "spending limit", "exceeded your current quota and billing"]
      .contains { message.contains($0) }
  }

  /// A non-200 reply as an error, in the order of the plan's §10.5: quota and auth, then for a 400 a context that
  /// is too long, a named parameter, moderation, and anything else.
  static func classify(status: Int, data: Data) -> LLMError {
    let error = providerError(data)
    if isQuota(status: status, error) { return .quota(error.code) }
    if status == 401 || status == 403 { return .auth(status) }
    guard status == 400 || status == 422 else { return .http(status, error.code) }
    let message = error.message.lowercased()
    let code = error.code.lowercased()
    if code == "context_length_exceeded" || [
      "context length", "context_length", "maximum context", "context window", "prompt is too long", "input is too long",
      "too many tokens", "exceeds the maximum number of tokens", "input token count",
    ].contains(where: { message.contains($0) }) {
      return .contextTooLong
    }
    if ["content_filter", "content_policy_violation", "moderation_blocked"].contains(code)
      || ["content policy", "content management policy", "moderation", "safety system", "flagged"].contains(where: { message.contains($0) })
    {
      return .refusal
    }
    let mentionsParameter = error.param != nil || [
      "unsupported parameter", "unknown parameter", "unrecognized request argument", "extra inputs are not permitted",
      "unknown name", "not supported", "unsupported value", "invalid value", "does not support", "is not allowed",
      "unexpected", "unrecognized",
    ].contains(where: { message.contains($0) })
    if mentionsParameter, let name = rejectedName(param: error.param, message: error.message) { return .rejectedParameter(name) }
    return .http(status, error.code)
  }

  /// The parameter an error names: its `param` field when it has one, else the first of ours the message mentions
  /// ("'max_tokens' is not supported … use 'max_completion_tokens'" names `max_tokens`).
  static func rejectedName(param: String?, message: String) -> String? {
    if let param, let name = parameterNames.first(where: { param.contains($0) }) { return name }
    var best: (name: String, at: String.Index)?
    for name in parameterNames {
      guard let range = message.range(of: name) else { continue }
      if best == nil || range.lowerBound < best!.at { best = (name, range.lowerBound) }
    }
    return best?.name
  }
}
