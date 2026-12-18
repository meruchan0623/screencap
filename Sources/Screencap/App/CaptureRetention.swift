import Foundation
import ScreencapCore

/// Once an hour, deletes what has outlived the person's retention settings from this Mac (`Retention.sweep`):
/// screenshots past their days, whole captures past the screen-text days, and period digests past their own days.
/// The settings are read again on every pass, so a change applies at the next one. With analysis on, an hour about
/// to lose its captures without a digest first gets the local template (plan §11.4).
actor CaptureRetention {
  private let database: AppDatabase
  private let location: StoreLocation
  private let settings: SettingsStore?
  private let digester: PeriodDigester?
  private var loopTask: Task<Void, Never>?

  init(database: AppDatabase, location: StoreLocation, settings: SettingsStore? = nil, digester: PeriodDigester? = nil) {
    self.database = database
    self.location = location
    self.settings = settings
    self.digester = digester
  }

  func start(every intervalSeconds: TimeInterval = 3600) {
    stop()
    loopTask = Task { [weak self] in
      while !Task.isCancelled {
        await self?.runOnce()
        try? await Task.sleep(for: .seconds(intervalSeconds))
      }
    }
  }

  func stop() {
    loopTask?.cancel()
    loopTask = nil
  }

  func runOnce(referenceDate: Date = Date()) async {
    let current = settings?.current ?? Settings()
    let cutoffs = RetentionCutoffs(retention: current.retention, analysis: current.analysis, now: referenceDate)
    if current.analysis.enabled, let digester {
      do {
        try await digester.fillLocalBeforePrune(before: cutoffs.text)
      } catch {
        Log.capture.error("retention digest fill failed: \(error.localizedDescription, privacy: .public)")
      }
    }
    do {
      let pruned = try database.pruneDigests(hourBefore: cutoffs.hourSummaries, dayBefore: cutoffs.daySummaries)
      if pruned > 0 { Log.capture.info("retention pruned digests=\(pruned, privacy: .public)") }
    } catch {
      Log.capture.error("retention digest prune failed: \(error.localizedDescription, privacy: .public)")
    }
    let report = Retention.sweep(database: database, location: location, cutoffs: cutoffs)
    for problem in report.errors {
      Log.capture.error("retention failed: \(problem, privacy: .public)")
    }
    if report.capturesDeleted > 0 || report.screenshotsDropped > 0 {
      Log.capture.info(
        "retention pruned rows=\(report.capturesDeleted, privacy: .public) screenshots=\(report.screenshotsDropped, privacy: .public) files=\(report.filesRemoved, privacy: .public)"
      )
    }
  }
}
