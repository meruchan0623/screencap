import Foundation
import ScreencapCore

/// Periodically removes captures older than 14 calendar days from the local store (`Frames/`, `Thumbs/`, and SQLite),
/// and period digests past their own retention (hours and days, from Settings). With analysis on, an hour about to
/// lose its captures without a digest first gets the local template (plan §11.4).
actor CaptureRetention {
  private let database: AppDatabase
  private let location: StoreLocation
  private let retentionDays: Int
  private let settings: SettingsStore?
  private let digester: PeriodDigester?
  private var loopTask: Task<Void, Never>?

  init(
    database: AppDatabase, location: StoreLocation, retentionDays: Int = AgentTools.retentionDays, settings: SettingsStore? = nil,
    digester: PeriodDigester? = nil
  ) {
    self.database = database
    self.location = location
    self.retentionDays = retentionDays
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
    let calendar = Calendar.current
    let todayMidnight = calendar.startOfDay(for: referenceDate)
    guard let cutoffDate = calendar.date(byAdding: .day, value: -retentionDays, to: todayMidnight) else { return }
    let cutoff = cutoffDate.timeIntervalSince1970
    let analysis = settings?.current.analysis ?? AnalysisSettings()
    if analysis.enabled, let digester {
      do {
        try await digester.fillLocalBeforePrune(before: cutoff)
      } catch {
        Log.capture.error("retention digest fill failed: \(error.localizedDescription, privacy: .public)")
      }
    }
    do {
      let now = referenceDate.timeIntervalSince1970
      let pruned = try database.pruneDigests(
        hourBefore: now - Double(max(1, analysis.hourRetentionDays)) * 86_400,
        dayBefore: now - Double(max(1, analysis.dayRetentionDays)) * 86_400)
      if pruned > 0 { Log.capture.info("retention pruned digests=\(pruned, privacy: .public)") }
    } catch {
      Log.capture.error("retention digest prune failed: \(error.localizedDescription, privacy: .public)")
    }
    defer {
      // A frame whose upload was still queued when its file went (pruned here, or read and deleted in text-only
      // mode) would fail on every drain and keep Settings showing a backup problem.
      do {
        try database.dropOrphanedFrameUploads()
      } catch {
        Log.capture.error("retention outbox cleanup failed: \(error.localizedDescription, privacy: .public)")
      }
    }
    do {
      let deleted = try database.pruneCaptures(before: cutoff)
      guard !deleted.isEmpty else { return }
      let fileManager = FileManager.default
      var removedFiles = 0
      for item in deleted {
        for relative in [item.framePath, item.thumbPath].compactMap({ $0 }) {
          guard relative.hasPrefix("Frames/") || relative.hasPrefix("Thumbs/") else { continue }
          let url = location.url(relative)
          if fileManager.fileExists(atPath: url.path) {
            do {
              try fileManager.removeItem(at: url)
              removedFiles += 1
            } catch {
              Log.capture.error("retention file delete failed: \(error.localizedDescription, privacy: .public)")
            }
          }
        }
      }
      removeEmptyDirectories(under: location.root.appendingPathComponent("Frames"))
      removeEmptyDirectories(under: location.root.appendingPathComponent("Thumbs"))
      Log.capture.info("retention pruned rows=\(deleted.count, privacy: .public) files=\(removedFiles, privacy: .public)")
    } catch {
      Log.capture.error("retention prune failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  private func removeEmptyDirectories(under root: URL) {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: root.path),
      let enumerator = fileManager.enumerator(
        at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
    else { return }
    var subdirs: [URL] = []
    for case let url as URL in enumerator {
      if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
        subdirs.append(url)
      }
    }
    for dir in subdirs.sorted(by: { $0.path.count > $1.path.count }) {
      if (try? fileManager.contentsOfDirectory(atPath: dir.path).isEmpty) == true {
        try? fileManager.removeItem(at: dir)
      }
    }
  }
}
