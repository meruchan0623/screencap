import Foundation

/// A piece of a question's state: text, or a JPEG screenshot.
public enum StatePart: Sendable, Hashable {
  case text(String)
  case image(Data)
  /// The question's facts as values, for the on-device models; never sent to a remote model.
  case facts(StateFacts)
}

public struct ChoiceOption: Sendable, Hashable {
  public let key: String
  public let criterion: String

  public init(key: String, criterion: String) {
    self.key = key
    self.criterion = criterion
  }
}

public enum DecisionQuestion: Sendable, Hashable {
  /// Yes/no; the answer is the probability of yes.
  case noul(String)
  /// One of the options, in the order given.
  case choice(String, [ChoiceOption])
}

public enum DecisionAnswer: Sendable, Hashable {
  case noul(Double)
  case choice(String, [String: Double])

  public var yesProbability: Double? {
    if case .noul(let p) = self { return p }
    return nil
  }

  public var choice: (key: String, probability: Double)? {
    if case .choice(let key, let probabilities) = self { return (key, probabilities[key] ?? 0) }
    return nil
  }
}

public struct ModelUsage: Sendable, Hashable {
  public var model: String
  public var inputTokens: Int
  public var costUSD: Double
  public var latencyMS: Int
}

public struct DecisionResult: Sendable {
  public var answers: [String: DecisionAnswer]
  public var usage: ModelUsage
}

public struct TextResult: Sendable {
  public var values: [String: String]
  public var usage: ModelUsage
}

/// A model that answers fixed-choice questions with a probability per answer.
public protocol DecisionModel: Sendable {
  func decide(state: [StatePart], questions: [(key: String, question: DecisionQuestion)]) async throws -> DecisionResult
  /// Whether screenshots in the state are read; a model that ignores them is spared encoding them.
  var readsImages: Bool { get }
}

extension DecisionModel {
  public var readsImages: Bool { true }
}

/// A small generative model that returns a JSON object with the given string keys.
public protocol TextModel: Sendable {
  func json(content: [StatePart], keys: [String], purpose: String) async throws -> TextResult
  var readsImages: Bool { get }
  /// True when backed by a real LLM service (not the rule-based on-device writer).
  var isSemantic: Bool { get }
  /// Calls the underlying LLM for a semantic decision, returning nil when no LLM is configured or on any
  /// non-cancellation error so callers can safely fall back to the on-device decider.
  func semanticJSON(content: [StatePart], keys: [String], purpose: String) async throws -> TextResult?
}

extension TextModel {
  public var readsImages: Bool { true }
  public var isSemantic: Bool { false }
  public func semanticJSON(content: [StatePart], keys: [String], purpose: String) async throws -> TextResult? { nil }
}

public enum ModelError: Error, CustomStringConvertible {
  /// No model service is configured: the on-device models answer instead.
  case missingKey
  case http(Int, String)
  case malformed(String)

  /// What went wrong in a few words, with no part of the request in it: the HTTP status and the service's own
  /// message or short reason, or the kind of answer that could not be read. Status 0 is a failure with no HTTP
  /// reply (the network, an open breaker).
  public var summary: String {
    switch self {
    case .missingKey: return "no model configured"
    case .http(let status, let body):
      let message = (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        .flatMap { $0["error"] as? [String: Any] }.flatMap { $0["message"] as? String }
      if let message { return "HTTP \(status): \(message)" }
      let line = body.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !line.isEmpty, !line.hasPrefix("<"), !line.contains("\n"), line.count <= 160 else { return "HTTP \(status)" }
      return status == 0 ? line : "HTTP \(status): \(line)"
    case .malformed: return "an answer the app could not read"
    }
  }

  public var description: String {
    switch self {
    case .missingKey: "no model configured"
    case .http(let status, let body): "HTTP \(status): \(body)"
    case .malformed(let what): "malformed response: \(what)"
    }
  }
}
