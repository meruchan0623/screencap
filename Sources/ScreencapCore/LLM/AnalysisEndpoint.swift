import Foundation
import Synchronization

/// Which model service is configured, and the client for it.
///
/// `SCREENCAP_ANALYSIS_{KEY,BASE_URL,MODEL,PROTOCOL}` are read only when an environment is passed: command-line and
/// headless runs pass theirs, the app passes nil, so the host Settings shows is always the host requests go to.
public enum AnalysisEndpoint {
  public static let keyVariable = "SCREENCAP_ANALYSIS_KEY"
  public static let baseURLVariable = "SCREENCAP_ANALYSIS_BASE_URL"
  public static let modelVariable = "SCREENCAP_ANALYSIS_MODEL"
  public static let protocolVariable = "SCREENCAP_ANALYSIS_PROTOCOL"
  static let variables = [keyVariable, baseURLVariable, modelVariable, protocolVariable]

  /// The endpoint to ask, or nil when analysis is off, the address is unsafe or empty, no model is named, or a
  /// service away from this Mac has no key. With overrides in `environment`, they replace the saved values and turn
  /// analysis on for that run. `key` (the key saved in Settings) is called only when the environment gives none, and
  /// is used only when the resolved protocol and address are the saved ones: an override pointing at another host
  /// needs its own `SCREENCAP_ANALYSIS_KEY`, so the saved key never goes to a host Settings does not show.
  public static func resolve(_ settings: AnalysisSettings, environment: [String: String]?, key: () -> String?) -> LLMEndpoint? {
    var kind = settings.protocolKind
    var base = settings.baseURL
    var model = settings.model
    var enabled = settings.enabled
    var envKey: String?
    if let environment, environmentOverrides(environment) {
      enabled = true
      if let value = nonEmpty(environment[protocolVariable]) {
        guard let parsed = parseProtocol(value) else { return nil }
        kind = parsed
      }
      base = nonEmpty(environment[baseURLVariable]) ?? base
      model = nonEmpty(environment[modelVariable]) ?? model
      envKey = nonEmpty(environment[keyVariable])
    }
    guard enabled, var endpoint = LLMEndpoint(kind: kind, baseURL: base, model: model, apiKey: nil) else { return nil }
    if let envKey {
      endpoint.apiKey = envKey
    } else if sameService(endpoint, as: settings) {
      endpoint.apiKey = nonEmpty(key())
    }
    guard endpoint.isLocal || endpoint.apiKey != nil else { return nil }
    return endpoint
  }

  /// Whether `endpoint` asks the protocol and address saved in `settings`, the service the stored key belongs to.
  static func sameService(_ endpoint: LLMEndpoint, as settings: AnalysisSettings) -> Bool {
    guard endpoint.kind == settings.protocolKind,
      let saved = LLMEndpoint.normalizedBase(settings.baseURL, kind: settings.protocolKind)
    else { return false }
    return saved == endpoint.baseURL
  }

  /// The key saved in Settings.
  public static func storedKey() -> String? {
    nonEmpty(Keychain.readString(.analysisKey))
  }

  /// Whether any `SCREENCAP_ANALYSIS_*` variable is set; the app says it ignores them when one is.
  public static func environmentOverrides(_ env: [String: String]) -> Bool {
    variables.contains { nonEmpty(env[$0]) != nil }
  }

  /// A protocol's raw name, or a common way of writing it.
  public static func parseProtocol(_ text: String) -> LLMProtocol? {
    let lowered = text.lowercased().filter { $0.isLetter }
    if let exact = LLMProtocol.allCases.first(where: { $0.rawValue.lowercased() == lowered }) { return exact }
    switch lowered {
    case "chat", "openaichat", "chatcompletion", "openai": return .chatCompletions
    case "response", "openairesponses": return .responses
    case "anthropic", "messages", "claude": return .anthropicMessages
    case "google", "googlegemini", "generatecontent": return .gemini
    default: return nil
    }
  }

  static func nonEmpty(_ text: String?) -> String? {
    guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
  }

  /// Returns the client for whatever is configured at the moment of the call, or nil: the settings and the key
  /// are read every time, so a change in Settings takes effect on the next question. The same service is handed
  /// back while the endpoint, key and stored capabilities stay the same, so what it learned is kept.
  public static func clientProvider(
    settings: @escaping @Sendable () -> AnalysisSettings, environment: [String: String]?,
    key: @escaping @Sendable () -> String? = { storedKey() }, transport: HTTPTransport = .shared, cache: ResponseCache? = nil
  ) -> @Sendable () -> (any LLMClient)? {
    let services = ServiceCache()
    return {
      let current = settings()
      guard let endpoint = resolve(current, environment: environment, key: key) else { return nil }
      return services.service(for: endpoint, capabilities: current.capabilities) {
        LLMService(endpoint: endpoint, capabilities: current.capabilities, transport: transport, cache: cache)
      }
    }
  }

  final class ServiceCache: Sendable {
    struct Entry {
      var endpoint: LLMEndpoint
      var capabilities: LLMCapabilities?
      var service: LLMService
    }

    let entry = Mutex<Entry?>(nil)

    func service(for endpoint: LLMEndpoint, capabilities: LLMCapabilities?, make: () -> LLMService) -> LLMService {
      entry.withLock { entry in
        if let current = entry, current.endpoint == endpoint, current.capabilities == capabilities { return current.service }
        let service = make()
        entry = Entry(endpoint: endpoint, capabilities: capabilities, service: service)
        return service
      }
    }
  }
}
