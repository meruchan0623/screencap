import Foundation

/// When a custom model service's reply is worth sending again: timeouts, conflicts, rate limits and outages
/// (408, 409, 429, 5xx, Anthropic's 529) and dropped connections, at most `maxRetries` times with jittered
/// exponential backoff, honouring `Retry-After`, `retry-after-ms` and `x-should-retry`. Quota, auth and size errors
/// (401, 403, 413, spend limits) never are: sending them again cannot succeed and may cost.
public struct RetryPolicy: Sendable {
  public var maxRetries: Int
  public var baseDelay: Double
  public var maxDelay: Double
  /// A server asking for a longer wait than this is not waited for: the call fails and the next pass tries again.
  public var longestHonouredWait: Double

  public init(maxRetries: Int = 3, baseDelay: Double = 0.5, maxDelay: Double = 8, longestHonouredWait: Double = 60) {
    self.maxRetries = maxRetries
    self.baseDelay = baseDelay
    self.maxDelay = maxDelay
    self.longestHonouredWait = longestHonouredWait
  }

  public static let standard = RetryPolicy()
  public static let none = RetryPolicy(maxRetries: 0)

  /// Whether a reply with this status may be retried. `x-should-retry` overrides the status either way, except
  /// that quota, auth and size errors are never retried.
  public func shouldRetry(status: Int, headers: [String: String], body: Data) -> Bool {
    if [401, 403, 413].contains(status) { return false }
    if status == 402 || (status == 429 && LLMCodecs.isQuota(status: status, LLMCodecs.providerError(body))) { return false }
    switch headers["x-should-retry"]?.lowercased() {
    case "true": return true
    case "false": return false
    default: break
    }
    return [408, 409, 429, 529].contains(status) || (500...599).contains(status)
  }

  /// Seconds to wait before retry number `attempt` (0-based): the server's own wait when it gives one, else
  /// `baseDelay·2^attempt` capped at `maxDelay`, jittered down by up to a half. Nil when the server's wait is
  /// longer than `longestHonouredWait`.
  public func delay(attempt: Int, headers: [String: String], jitter: Double = Double.random(in: 0...1), now: Date = Date()) -> Double? {
    if let ms = headers["retry-after-ms"].flatMap(Double.init), ms >= 0 {
      return ms / 1000 <= longestHonouredWait ? ms / 1000 : nil
    }
    if let value = headers["retry-after"] {
      let seconds: Double? = Double(value) ?? Self.httpDate(value).map { max(0, $0.timeIntervalSince(now)) }
      if let seconds { return seconds <= longestHonouredWait ? seconds : nil }
    }
    let backoff = min(maxDelay, baseDelay * pow(2, Double(attempt)))
    return backoff * (1 - 0.5 * min(max(jitter, 0), 1))
  }

  static func httpDate(_ text: String) -> Date? {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter.date(from: text)
  }

  static let transientNetworkErrors: Set<URLError.Code> = [
    .networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet, .dnsLookupFailed, .cannotFindHost,
    .secureConnectionFailed,
  ]
}

/// Sends requests to a custom model service with `RetryPolicy`. Redirects are refused, so a key is never sent on
/// to a host the person did not enter. The session is injectable so tests stub the network with `URLProtocol`.
public struct HTTPTransport: Sendable {
  public static let shared = HTTPTransport(session: HTTPTransport.makeSession(), retry: .standard)

  let session: URLSession
  let retry: RetryPolicy
  let sleep: @Sendable (Double) async throws -> Void

  public init(
    session: URLSession, retry: RetryPolicy = .standard,
    sleep: @escaping @Sendable (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
  ) {
    self.session = session
    self.retry = retry
    self.sleep = sleep
  }

  /// An ephemeral session: no cookies, no cache, nothing written to disk.
  public static func makeSession(configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.httpMaximumConnectionsPerHost = 4
    return URLSession(configuration: configuration)
  }

  /// The final reply: a 2xx, a status not worth retrying, or the last of the retries. A network failure that
  /// outlasts the retries throws `LLMError.transport`.
  public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    var attempt = 0
    while true {
      try Task.checkCancellation()
      do {
        let (data, response) = try await session.data(for: request, delegate: NoRedirects.shared)
        guard let http = response as? HTTPURLResponse else { throw LLMError.transport("not an HTTP reply") }
        let headers = Self.headers(http)
        if !(200..<300).contains(http.statusCode), attempt < retry.maxRetries,
          retry.shouldRetry(status: http.statusCode, headers: headers, body: data),
          let wait = retry.delay(attempt: attempt, headers: headers)
        {
          attempt += 1
          try await sleep(wait)
          continue
        }
        return (data, http)
      } catch let error as URLError {
        if error.code == .cancelled { throw CancellationError() }
        guard RetryPolicy.transientNetworkErrors.contains(error.code), attempt < retry.maxRetries,
          let wait = retry.delay(attempt: attempt, headers: [:])
        else { throw LLMError.transport(Self.name(error.code)) }
        attempt += 1
        try await sleep(wait)
      }
    }
  }

  static func headers(_ response: HTTPURLResponse) -> [String: String] {
    var headers: [String: String] = [:]
    for (name, value) in response.allHeaderFields {
      if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
    }
    return headers
  }

  static func name(_ code: URLError.Code) -> String {
    switch code {
    case .timedOut: "timed out"
    case .cannotConnectToHost: "could not connect"
    case .cannotFindHost, .dnsLookupFailed: "host not found"
    case .notConnectedToInternet: "offline"
    case .networkConnectionLost: "connection lost"
    case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate: "TLS failed"
    case .appTransportSecurityRequiresSecureConnection: "plain HTTP refused"
    default: "URL error \(code.rawValue)"
    }
  }
}

/// Refuses every redirect: the reply that asked for it comes back as it is.
final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
  static let shared = NoRedirects()

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? {
    nil
  }
}
