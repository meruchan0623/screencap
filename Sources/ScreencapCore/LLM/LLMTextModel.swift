import Foundation

/// The understanding engine's writer (captions, titles, thread cards, the day's headline) on the person's own model
/// service. Each call asks `client` afresh, so configuring or removing the model takes effect on the next question;
/// with none configured it throws `ModelError.missingKey` and `FallbackWriter` writes on this Mac instead.
public struct LLMTextModel: TextModel {
  let client: @Sendable () -> (any LLMClient)?
  let language: @Sendable () -> AppLanguage
  let prices: @Sendable () -> (input: Double?, output: Double?)

  public init(
    client: @escaping @Sendable () -> (any LLMClient)?, language: @escaping @Sendable () -> AppLanguage,
    prices: @escaping @Sendable () -> (input: Double?, output: Double?) = { (nil, nil) }
  ) {
    self.client = client
    self.language = language
    self.prices = prices
  }

  /// Only an endpoint whose connection test saw it read the test image gets screenshots.
  public var readsImages: Bool { client()?.readsImages ?? false }

  public var isSemantic: Bool { client() != nil }

  public func semanticJSON(content: [StatePart], keys: [String], purpose: String) async throws -> TextResult? {
    guard client() != nil else { return nil }
    do {
      return try await json(content: content, keys: keys, purpose: purpose)
    } catch {
      if error is CancellationError || Task.isCancelled { throw error }
      let reason = (error as? ModelError)?.summary ?? String(describing: type(of: error))
      Log.understanding.notice("\(purpose, privacy: .public) fell back to local decider: \(reason, privacy: .private)")
      return nil
    }
  }

  /// Every value the engine asks for is one line; this is the most it ever keeps (`UnderstandingEngine.captionLimit`).
  static let valueLimit = 280

  public func json(content: [StatePart], keys: [String], purpose: String) async throws -> TextResult {
    guard let client = client() else { throw ModelError.missingKey }
    let images = client.readsImages
    let parts = content.compactMap { part -> LLMPart? in
      switch part {
      case .text(let text): .text(text)
      case .image(let jpeg): images ? .image(jpeg) : nil
      case .facts: nil
      }
    }
    let request = LLMRequest(
      system: Self.system(keys: keys, language: language()), parts: parts, schema: Self.schema(keys: keys, purpose: purpose),
      maxOutputTokens: 1200, effort: .off)
    let response: LLMResponse
    do {
      response = try await client.complete(request)
    } catch let error as LLMError {
      throw Self.modelError(error)
    }
    var values: [String: String] = [:]
    for key in keys {
      guard let value = response.json[key]?.string else { throw ModelError.malformed("missing \(key)") }
      values[key] = Self.oneLine(value, limit: Self.valueLimit)
    }
    let price = prices()
    let cost = Pricing.costUSD(response.usage, inputPerMTok: price.input, outputPerMTok: price.output) ?? 0
    return TextResult(
      values: values,
      usage: ModelUsage(model: response.model, inputTokens: response.usage.inputTotal, costUSD: cost, latencyMS: response.latencyMS))
  }

  /// What the engine's own error handling expects: a failure of this item's input is `malformed` (settled after a
  /// few tries), a missing model falls back on this Mac, and the service's failures keep their status so they end
  /// the pass (401, 402, 403, 404, 408, 413, 429, 5xx) instead of settling items empty. Failures with no status
  /// (the network, a rejected parameter, an open breaker) use 0 for the same reason.
  static func modelError(_ error: LLMError) -> ModelError {
    if error.isItemFailure { return .malformed(error.summary) }
    switch error {
    case .notConfigured: return .missingKey
    case .auth(let status): return .http(status, error.summary)
    case .quota: return .http(402, error.summary)
    case .contextTooLong: return .http(413, error.summary)
    case .http(let status, _): return .http(status, error.summary)
    case .rejectedParameter, .transport, .circuitOpen: return .http(0, error.summary)
    case .refusal, .truncated, .malformed: return .malformed(error.summary)
    }
  }

  /// The language the person reads the app in; names, files and code stay as written.
  static func languageName(_ language: AppLanguage) -> String {
    LocalLanguage.isChinese(language) ? "Simplified Chinese" : "English"
  }

  static func system(keys: [String], language: AppLanguage) -> String {
    "You write short text for a person's private screen history on their own Mac. The user message holds the task "
      + "and the data. " + Questions.untrusted + " Reply with only a JSON object whose keys are exactly: "
      + keys.joined(separator: ", ") + ". Every value is one line of plain text with no line breaks and no Markdown, "
      + "at most 280 characters. Write in \(languageName(language)); keep the names of apps, sites, files, projects "
      + "and code identifiers exactly as they appear."
  }

  static func schema(keys: [String], purpose: String) -> LLMSchema {
    let name = String(purpose.map { $0.isLetter || $0.isNumber ? $0 : "_" }.prefix(60))
    return LLMSchema(
      name: name.isEmpty ? "text" : name,
      json: .object([
        ("type", "object"),
        ("properties", .object(keys.map { ($0, .object([("type", "string")])) })),
        ("required", .array(keys.map { .string($0) })),
        ("additionalProperties", false),
      ]))
  }

  /// One line, no control characters, at most `limit` characters cut at a word.
  static func oneLine(_ text: String, limit: Int) -> String {
    let scalars = text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : $0 }
    let line = String(String.UnicodeScalarView(scalars)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard line.count > limit else { return line }
    let cut = line.prefix(limit)
    return String(cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut)
  }
}
