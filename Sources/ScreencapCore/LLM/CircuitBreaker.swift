import Foundation

/// Stops calls to an endpoint that is failing for everyone, so a wrong key or an outage does not cost a request
/// per hour and per item. Auth and quota errors open it until the settings change or the person retries (`reset`);
/// outages open it for 1, 2, 4… up to 60 minutes; the same unexplained 400 (status and error code) seen in two
/// different hours opens it for an hour. Item failures (a refusal, an unreadable answer) never open it.
public actor CircuitBreaker {
  public static let shared = CircuitBreaker()

  struct State {
    /// `.infinity` until reset.
    var openUntil: Double?
    var outages = 0
    /// "status|code" → the hours it was seen in.
    var badRequests: [String: Set<Int>] = [:]
  }

  var states: [String: State] = [:]

  public init() {}

  /// Throws `LLMError.circuitOpen` while the endpoint's breaker is open.
  public func check(_ endpointID: String, now: Double) throws {
    guard let until = states[endpointID]?.openUntil else { return }
    if until == .infinity { throw LLMError.circuitOpen(until: nil) }
    if now < until { throw LLMError.circuitOpen(until: until) }
    states[endpointID]?.openUntil = nil
  }

  public func record(_ error: LLMError, endpointID: String, now: Double) {
    var state = states[endpointID] ?? State()
    switch error {
    case .auth, .quota:
      state.openUntil = .infinity
    case .transport, .http(429, _), .http(408, _):
      state.outages += 1
      state.openUntil = now + Self.outageMinutes(state.outages) * 60
    case .http(let status, _) where status >= 500:
      state.outages += 1
      state.openUntil = now + Self.outageMinutes(state.outages) * 60
    case .http(let status, let code) where status == 400 || status == 422:
      let signature = "\(status)|\(code)"
      let hour = Int(now / 3600)
      var hours = state.badRequests[signature] ?? []
      hours.insert(hour)
      state.badRequests[signature] = hours
      if hours.count >= 2 { state.openUntil = now + 3600 }
    default:
      break
    }
    states[endpointID] = state
  }

  public func recordSuccess(_ endpointID: String) {
    guard var state = states[endpointID] else { return }
    state.outages = 0
    state.badRequests = [:]
    states[endpointID] = state
  }

  /// Closes the breaker: the settings changed, or the person pressed Retry.
  public func reset(_ endpointID: String) {
    states[endpointID] = nil
  }

  /// When the breaker reopens on its own; nil while closed, `.infinity` until reset.
  public func openUntil(_ endpointID: String) -> Double? {
    states[endpointID]?.openUntil
  }

  static func outageMinutes(_ outages: Int) -> Double {
    min(60, pow(2, Double(max(0, outages - 1))))
  }
}
