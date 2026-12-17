import Foundation
import Observation
import ScreencapCore

/// Runs understanding passes in the app: after new evidence, every two minutes (so an activity closes when nobody
/// comes back), and the thread merge once a night.
@MainActor
@Observable
final class UnderstandingDriver {
  let engine: UnderstandingEngine
  let database: AppDatabase
  /// Called on the main actor after a pass that changed something.
  @ObservationIgnored var onChange: (() -> Void)?
  @ObservationIgnored private var isRunning = false
  @ObservationIgnored private var needsAnotherPass = false
  @ObservationIgnored private var timer: Timer?
  private(set) var lastError: String?
  /// When the passes began failing one after another, or nil while they succeed.
  private(set) var failingSince: Double?

  /// What the panel says once every pass has failed for ten minutes: screenshots are still saved, but no activity
  /// is made from them until a pass succeeds, so the day looks as if capture had stopped.
  var stoppedNote: String? {
    guard let failingSince, Date().timeIntervalSince1970 - failingSince >= 600, let lastError else { return nil }
    // In Text-only mode no screenshot is kept, only the screen's text.
    let note =
      settings?.current.textOnlyMode == true
      ? "Sorting stopped at %@: %@. Screen text is still saved and is sorted once it works again."
      : "Sorting stopped at %@: %@. Screenshots are still saved and are sorted once it works again."
    return L10n.format(note, clockText(failingSince), lastError)
  }

  @ObservationIgnored private let settings: SettingsStore?

  init(engine: UnderstandingEngine, database: AppDatabase, settings: SettingsStore? = nil) {
    self.engine = engine
    self.database = database
    self.settings = settings
  }

  /// Starts the periodic passes and runs one now.
  func start() {
    timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.poke() }
    }
    timer?.tolerance = 20
    poke()
  }

  /// Understanding always runs: decisions on this Mac, and the written text with the person's own model service
  /// when one is configured, else on this Mac too. Kept for callers written when it ran only with a key; it never
  /// returns nil.
  static func makeIfConfigured(
    database: AppDatabase, location: StoreLocation, settings: SettingsStore, environment: [String: String]? = nil
  ) -> UnderstandingDriver? {
    make(database: database, location: location, settings: settings, environment: environment)
  }

  /// A driver whose engine writes captions, titles and thread cards with the configured model service, checked for
  /// every question, so configuring or removing it in Settings takes effect on the next one. The app passes no
  /// environment, so `SCREENCAP_ANALYSIS_*` never redirects it; headless runs pass theirs. On-device captions, titles
  /// and thread names follow the app's language.
  static func make(
    database: AppDatabase, location: StoreLocation, settings: SettingsStore, environment: [String: String]? = nil
  ) -> UnderstandingDriver {
    let models = Self.models(settings: settings, environment: environment)
    var config = UnderstandingConfig()
    config.cadence = settings.current.captureInterval
    config.textOnly = settings.current.textOnlyMode
    let engine = UnderstandingEngine(
      database: database, location: location, decider: models.decider, writer: models.writer, config: config)
    return UnderstandingDriver(engine: engine, database: database, settings: settings)
  }

  /// The engine's models for these settings: the key is read from the Keychain at each question.
  nonisolated static func models(
    settings: SettingsStore, environment: [String: String]?, cache: ResponseCache? = nil, forceLocal: Bool = false
  ) -> (decider: any DecisionModel, writer: any TextModel) {
    let client = AnalysisEndpoint.clientProvider(settings: { settings.current.analysis }, environment: environment, cache: cache)
    return UnderstandingModels.standard(
      client: client, language: { settings.current.language }, forceLocal: forceLocal,
      prices: {
        let analysis = settings.current.analysis
        return (analysis.inputPricePerMTok, analysis.outputPricePerMTok)
      })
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
        do {
          let report = try await engine.advance(now: Date().timeIntervalSince1970)
          changed = changed || report.didWork
          if try await mergeIfDue() { changed = true }
          lastError = nil
          failingSince = nil
        } catch {
          let reason = (error as? ModelError)?.summary ?? error.localizedDescription
          lastError = reason
          failingSince = failingSince ?? Date().timeIntervalSince1970
          // The reason names no part of the request, so it is public and the log says why without a debugger.
          Log.understanding.error("understanding pass failed: \(reason, privacy: .public)")
          Log.understanding.debug("understanding pass failed: \(String(describing: error), privacy: .private)")
        }
      } while needsAnotherPass
      isRunning = false
      if changed { onChange?() }
    }
  }

  /// Once per calendar day, after 4:00 local time.
  private func mergeIfDue() async throws -> Bool {
    let now = Date()
    let today = TimeFormatter().day(now.timeIntervalSince1970)
    guard Calendar.current.component(.hour, from: now) >= 4, try database.meta("lastMergeDay") != today else { return false }
    let absorbed = try await engine.mergeThreads(now: now.timeIntervalSince1970)
    try database.setMeta("lastMergeDay", today)
    return absorbed > 0
  }
}
