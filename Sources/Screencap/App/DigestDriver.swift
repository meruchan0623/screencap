import AppKit
import CryptoKit
import Foundation
import Observation
import ScreencapCore

/// Runs the period digests in the app (plan §11.1): every five minutes (plus up to a minute, so the app and a command
/// line run do not line up), after an understanding pass that changed something, 30 seconds after the Mac wakes, and
/// when Settings change. Its failures are its own: a model service that is down shows here, never as "sorting
/// stopped", and never slows captions.
@MainActor
@Observable
final class DigestDriver {
  let digester: PeriodDigester
  let database: AppDatabase
  @ObservationIgnored var onChange: (() -> Void)?
  private(set) var lastError: String?
  /// When the passes began failing one after another, or nil while they succeed.
  private(set) var failingSince: Double?
  private(set) var isRunning = false
  /// The pipeline's state after the latest pass.
  private(set) var status: DigestStatus?

  @ObservationIgnored private let settings: SettingsStore
  @ObservationIgnored private var needsAnotherPass = false
  @ObservationIgnored private var timer: Timer?
  @ObservationIgnored private var wakeObserver: NSObjectProtocol?
  /// What the endpoint and its key were at the last pass, as a hash: a change reopens a breaker that a refused key
  /// opened. Never logged.
  @ObservationIgnored private var endpointFingerprint: String?

  init(digester: PeriodDigester, database: AppDatabase, settings: SettingsStore) {
    self.digester = digester
    self.database = database
    self.settings = settings
  }

  /// The app's digester: the endpoint and key are read at every call (no environment, so `SCREENCAP_ANALYSIS_*`
  /// never redirects the app), and Settings at every pass.
  static func make(database: AppDatabase, settings: SettingsStore, location: StoreLocation? = nil) -> DigestDriver {
    let client = AnalysisEndpoint.clientProvider(settings: { settings.current.analysis }, environment: nil)
    let digester = PeriodDigester(
      database: database, client: client, config: { DigesterConfig(settings: settings.current, location: location) })
    return DigestDriver(digester: digester, database: database, settings: settings)
  }

  /// Starts the timer and the wake observer, and runs a pass now.
  func start() {
    scheduleTimer()
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.poke() }
      }
    }
    poke()
  }

  private func scheduleTimer() {
    timer?.invalidate()
    timer = Timer.scheduledTimer(withTimeInterval: 300 + Double.random(in: 0...60), repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.poke()
        self?.scheduleTimer()
      }
    }
    timer?.tolerance = 20
  }

  func poke() {
    if isRunning {
      needsAnotherPass = true
      return
    }
    isRunning = true
    Task {
      var changed = false
      repeat {
        needsAnotherPass = false
        await resetBreakerIfEndpointChanged()
        do {
          let report = try await digester.advance()
          changed = changed || report.didWork
          if let error = report.serviceError { fail(error) } else { succeed() }
        } catch {
          fail(Self.reason(error))
        }
      } while needsAnotherPass
      isRunning = false
      refreshStatus()
      if changed { onChange?() }
    }
  }

  /// Rewrites one hour at the detailed tier (the estimate was shown and confirmed first).
  func deepen(hourStart: Double) {
    run { try await $0.deepen(hourStart: hourStart) }
  }

  /// Asks the model again for an hour rebuilt locally after a Forget.
  func reanalyze(hourStart: Double) {
    run { try await $0.reanalyze(hourStart: hourStart) }
  }

  /// Writes the last `days` days from the backfill budget, at the default tier.
  func backfill(days: Int) {
    let tier = settings.current.analysis.tier
    run { digester in
      let now = Date().timeIntervalSince1970
      _ = try await digester.backfill(from: now - Double(max(1, days)) * 86_400, to: now, tier: tier == .local ? .standard : tier)
    }
  }

  /// Deletes the summaries of `[from, to)`, hours and days; they are not written again from the captures left.
  func deleteDigests(from: Double, to: Double) {
    run { try await $0.forget(from: from, to: to) }
  }

  /// Clears every summary.
  func deleteAllDigests() {
    run { try await $0.forget(from: 0, to: Date().timeIntervalSince1970) }
  }

  /// Probes the endpoint Settings describe now; a passing test stores what it found in Settings, reopens the
  /// breaker and runs a pass.
  func testConnection() async -> ProbeReport {
    let analysis = settings.current.analysis
    guard let endpoint = AnalysisEndpoint.resolve(analysis, environment: nil, key: { AnalysisEndpoint.storedKey() }) else {
      // Resolve refuses a disabled endpoint; the test checks what is filled in even before it is switched on.
      var draft = analysis
      draft.enabled = true
      guard let candidate = AnalysisEndpoint.resolve(draft, environment: nil, key: { AnalysisEndpoint.storedKey() }) else {
        return ProbeReport(
          ok: false, capabilities: nil, steps: [],
          message: L10n.text("Fill in the address, the model and (for a service away from this Mac) the key first."))
      }
      return await probe(candidate)
    }
    return await probe(endpoint)
  }

  private func probe(_ endpoint: LLMEndpoint) async -> ProbeReport {
    let report = await CapabilityProbe.run(endpoint: endpoint)
    if report.ok, let capabilities = report.capabilities {
      settings.update { $0.analysis.capabilities = capabilities }
      await CircuitBreaker.shared.reset(endpoint.id)
      poke()
    }
    return report
  }

  private func run(_ action: @escaping @Sendable (PeriodDigester) async throws -> Void) {
    let digester = digester
    Task {
      do {
        try await action(digester)
        succeed()
      } catch {
        fail(Self.reason(error))
      }
      refreshStatus()
      onChange?()
    }
  }

  private func succeed() {
    lastError = nil
    failingSince = nil
  }

  private func fail(_ reason: String) {
    lastError = reason
    failingSince = failingSince ?? Date().timeIntervalSince1970
    // The reason names no part of the request, so it is public.
    Log.understanding.error("digest pass failed: \(reason, privacy: .public)")
  }

  static func reason(_ error: Error) -> String {
    if let error = error as? LLMError { return error.summary }
    if let error = error as? DigestError { return error.description }
    return error.localizedDescription
  }

  private func refreshStatus() {
    let analysis = settings.current.analysis
    let configured = analysis.isConfigured()
    status = try? DigestStatusReader.status(
      database: database, analysis: analysis, configured: configured, now: Date().timeIntervalSince1970, tz: .current)
  }

  /// A new key or endpoint deserves a fresh try even when the old one opened the breaker.
  private func resetBreakerIfEndpointChanged() async {
    let analysis = settings.current.analysis
    guard let endpoint = AnalysisEndpoint.resolve(analysis, environment: nil, key: { AnalysisEndpoint.storedKey() }) else {
      endpointFingerprint = nil
      return
    }
    let fingerprint = SHA256.hash(data: Data((endpoint.id + "\u{1F}" + (endpoint.apiKey ?? "")).utf8))
      .map { String(format: "%02x", $0) }.joined()
    if let previous = endpointFingerprint, previous != fingerprint { await CircuitBreaker.shared.reset(endpoint.id) }
    endpointFingerprint = fingerprint
  }
}
