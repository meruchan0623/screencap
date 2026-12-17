import Foundation
import ScreencapCore

/// `Screencap understand --store DIR [--from-scratch] [--local] [--cache DIR]`: runs the understanding engine over a
/// store's captures until nothing is left to ask, as the app does, in its capture cadence and Text-only mode. With
/// `--cache DIR` (a folder outside the store, see `CommandLineCache`) an unchanged question costs nothing the second
/// time; without it nothing the model answers is written anywhere but the store. `--from-scratch` first clears boundaries, activities, threads and decisions, to measure a
/// changed engine on captures already labelled; it refuses the app's own store. `--boundary-threshold` replaces the
/// app's boundary threshold, to compare settings on the same captures. Decisions are made on this Mac; captions and
/// titles use the configured model service, or `SCREENCAP_ANALYSIS_*` from the environment.
enum UnderstandCommand {
  static func run(location: StoreLocation, fromScratch: Bool, boundaryThreshold: Double? = nil, cache: String? = nil) async throws {
    let cache = try CommandLineCache.make(cache, store: location)
    if fromScratch, location.root.standardizedFileURL.path == StoreLocation.standard.root.standardizedFileURL.path {
      throw CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey: "--from-scratch runs on a copy of a store, never the app's own"])
    }
    let database = try location.openDatabase()
    if fromScratch { try database.clearUnderstanding() }
    // `--local` writes on this Mac even with a model configured; with `--local` no key is read at all, so a run on a
    // copy never asks the Keychain.
    let forceLocal = CommandLine.arguments.contains("--local")
    let settings = SettingsStore()
    let environment = ProcessInfo.processInfo.environment
    let models = UnderstandingDriver.models(
      settings: settings, environment: environment,
      cache: cache, forceLocal: forceLocal)
    if forceLocal || AnalysisEndpoint.resolve(settings.current.analysis, environment: environment, key: { AnalysisEndpoint.storedKey() }) == nil {
      print("understand: on-device models (no model service configured, or --local)")
    }
    var config = CommandLineCache.config(settings: settings)
    config.concurrency = 12
    if let boundaryThreshold { config.boundaryThreshold = boundaryThreshold }
    let engine = UnderstandingEngine(
      database: database, location: location, decider: models.decider, writer: models.writer, config: config)
    let now = Date().timeIntervalSince1970
    var passes = 0
    while try await engine.advance(now: now).didWork, passes < 20 { passes += 1 }
    let totals = try await database.reader.read { db in
      try String.fetchAll(
        db, sql: "SELECT kind || ' ' || COUNT(*) || ' calls $' || printf('%.4f', SUM(costUSD)) FROM decision GROUP BY kind")
    }
    print("understand: \(passes) passes; " + totals.joined(separator: "; "))
  }
}

/// The command line's response cache and engine settings.
enum CommandLineCache {
  /// The cache `--cache DIR` names, or nil without one. Cached replies hold text written from the screen, and Forget
  /// deletes only what is in the store, so the folder must lie outside both this store and the app's own: a cache
  /// there would keep what the person asked to forget. Throws when it does not.
  static func make(_ path: String?, store: StoreLocation) throws -> ResponseCache? {
    guard let path, !path.isEmpty else { return nil }
    let directory = URL(fileURLWithPath: path, isDirectory: true)
    for root in [store.root, StoreLocation.standard.root] where isInside(directory, root) {
      throw CocoaError(
        .fileWriteNoPermission,
        userInfo: [NSLocalizedDescriptionKey: "--cache must be a folder outside the store (\(root.path)); Forget does not reach it"])
    }
    return ResponseCache(directory: directory)
  }

  /// Whether `url` is `root` or inside it, after resolving `..` and symbolic links.
  static func isInside(_ url: URL, _ root: URL) -> Bool {
    let path = url.standardizedFileURL.resolvingSymlinksInPath().path
    let base = root.standardizedFileURL.resolvingSymlinksInPath().path
    let prefix = base.hasSuffix("/") ? base : base + "/"
    return path == base || path.hasPrefix(prefix)
  }

  /// The engine settings the app would use: the capture cadence, and Text-only mode, which keeps screenshots from
  /// every model.
  static func config(settings: SettingsStore = SettingsStore()) -> UnderstandingConfig {
    var config = UnderstandingConfig()
    config.cadence = settings.current.captureInterval
    config.textOnly = settings.current.textOnlyMode
    return config
  }
}
