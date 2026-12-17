import Foundation
import ScreencapCore

/// `Screencap digest`: the period digests from the command line (plan §11.4).
///
///   digest --from YYYY-MM-DD --to YYYY-MM-DD [--tier lean|standard|detailed] [--dry-run] [--cache DIR] [--store DIR]
///   digest forget --from YYYY-MM-DD --to YYYY-MM-DD [--store DIR]
///   digest test-connection
///
/// `--dry-run` renders each hour's input on this Mac and prints what every tier would cost: no key, no request, no
/// write. Without it the hours are written from the backfill budget with the configured model service, which
/// `SCREENCAP_ANALYSIS_*` may replace for the run (the local template without one). It claims hours in the database
/// as the app does, so running beside the app never asks twice for the same hour. Nothing printed holds the key.
enum DigestCommand {
  struct UsageError: Error, CustomStringConvertible {
    var description: String
  }

  static let usage = """
    usage: Screencap digest --from YYYY-MM-DD --to YYYY-MM-DD [--tier lean|standard|detailed] [--dry-run] [--cache DIR] [--store DIR]
           Screencap digest forget --from YYYY-MM-DD --to YYYY-MM-DD [--store DIR]
           Screencap digest test-connection
    """

  static func run(_ arguments: [String], location: StoreLocation) async throws -> Int32 {
    func option(_ name: String) -> String? {
      guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
      return arguments[index + 1]
    }
    let subcommand = arguments.dropFirst().first.flatMap { $0.hasPrefix("--") ? nil : $0 }
    let settings = SettingsStore()
    let environment = ProcessInfo.processInfo.environment
    let tz = TimeZone.current

    switch subcommand {
    case "test-connection":
      return await testConnection(settings: settings, environment: environment)
    case "forget":
      let (from, to) = try range(option("--from"), option("--to"), tz: tz)
      let database = try location.openDatabase()
      let digester = PeriodDigester(
        database: database, client: { nil }, config: { DigesterConfig(settings: settings.current, location: location, tz: tz) })
      let deleted = try await digester.forget(from: from, to: to)
      print("digest forget: deleted \(deleted) summaries")
      return 0
    case nil:
      break
    default:
      throw UsageError(description: usage)
    }

    let (from, to) = try range(option("--from"), option("--to"), tz: tz)
    let tierOption = try option("--tier").map { text -> DigestTier in
      guard let tier = DigestTier(rawValue: text), tier != .local else { throw UsageError(description: usage) }
      return tier
    }

    if arguments.contains("--dry-run") {
      // A read-only connection: the dry run never writes, and never reads the key.
      let database = try AppDatabase(readingAt: location.databaseURL.path)
      let digester = PeriodDigester(
        database: database, client: { nil }, config: { DigesterConfig(settings: settings.current, location: nil, tz: tz) })
      let tiers = tierOption.map { [$0] } ?? [.lean, .standard, .detailed]
      print("digest dry run \(option("--from") ?? "")…\(option("--to") ?? ""): estimated from local renders, ±50%")
      for tier in tiers {
        let estimate = try await digester.estimate(from: from, to: to, tier: tier)
        print(
          "  \(tier.rawValue): \(estimate.calls) calls, ~\(estimate.inputTokens) input tokens, ~\(estimate.outputTokens) output tokens")
      }
      return 0
    }

    // Refuses a folder inside this store or the app's own: Forget would not reach the requests cached there.
    let cache = try CommandLineCache.make(option("--cache"), store: location)
    let database = try location.openDatabase()
    let client = AnalysisEndpoint.clientProvider(settings: { settings.current.analysis }, environment: environment, cache: cache)
    if client() == nil { print("digest: no model service configured; hours get the local template") }
    let digester = PeriodDigester(
      database: database, client: client, config: { DigesterConfig(settings: settings.current, location: location, tz: tz) })
    let tier = tierOption ?? (settings.current.analysis.tier == .local ? .standard : settings.current.analysis.tier)
    let report = try await digester.backfill(from: from, to: to, tier: tier)
    print(
      "digest: \(report.wroteHours) hours and \(report.wroteDays) days written by the model, \(report.local) local, "
        + "\(report.failed) failed, \(report.deferred) deferred")
    if let error = report.serviceError {
      print("digest: stopped early: \(error)")
      return 1
    }
    return 0
  }

  /// Local days `from`…`to`, both included, as UTC instants.
  static func range(_ from: String?, _ to: String?, tz: TimeZone) throws -> (Double, Double) {
    guard let from, let to, let first = HourClock.hours(of: from, in: tz).first, let last = HourClock.hours(of: to, in: tz).last,
      first.start < last.end
    else { throw UsageError(description: usage) }
    return (first.start, last.end)
  }

  /// Probes the endpoint Settings (or `SCREENCAP_ANALYSIS_*`) describe and prints each step. Prints the protocol, the
  /// model and the endpoint's id, never the key or the address.
  static func testConnection(settings: SettingsStore, environment: [String: String]) async -> Int32 {
    var analysis = settings.current.analysis
    // The test checks what is filled in even while analysis is switched off.
    analysis.enabled = true
    guard let endpoint = AnalysisEndpoint.resolve(analysis, environment: environment, key: { AnalysisEndpoint.storedKey() }) else {
      print("test-connection: no model service configured (address, model, and a key for a service away from this Mac)")
      return 1
    }
    print("test-connection: \(endpoint.kind.rawValue) · \(endpoint.model) · endpoint \(endpoint.id)\(endpoint.isLocal ? " (this Mac)" : "")")
    let report = await CapabilityProbe.run(endpoint: endpoint)
    for step in report.steps {
      print("  \(step.passed ? "ok  " : "FAIL") \(step.name)\(step.note.isEmpty ? "" : ": \(step.note)")")
    }
    print(report.message)
    return report.ok ? 0 : 1
  }
}
