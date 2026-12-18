import Foundation

/// The moments before which each kind of history expires, worked out afresh from the settings on every pass so a
/// change in Settings applies at the next one. Screenshots and screen text count whole local days back from today's
/// midnight ("14 days" keeps today and the 14 days before it); summaries count back from now, as they always have.
public struct RetentionCutoffs: Sendable, Equatable {
  /// Captures recorded before this lose their screenshot and thumbnail; the row and its screen text stay.
  public var screenshots: Double
  /// Captures recorded before this go entirely: the row, its screen text, its search entry and any files left.
  public var text: Double
  /// Hour summaries that end before this go.
  public var hourSummaries: Double
  /// Day summaries that end before this go.
  public var daySummaries: Double

  public init(screenshots: Double, text: Double, hourSummaries: Double, daySummaries: Double) {
    self.screenshots = screenshots
    self.text = text
    self.hourSummaries = hourSummaries
    self.daySummaries = daySummaries
  }

  public init(retention: RetentionSettings, analysis: AnalysisSettings, now: Date, calendar: Calendar = .current) {
    let midnight = calendar.startOfDay(for: now)
    func daysBack(_ days: Int) -> Double {
      (calendar.date(byAdding: .day, value: -days, to: midnight) ?? midnight.addingTimeInterval(-Double(days) * 86_400))
        .timeIntervalSince1970
    }
    let t = now.timeIntervalSince1970
    // The screenshot cutoff is never earlier than the text one: a picture cannot outlive its capture.
    text = daysBack(retention.effectiveTextDays)
    screenshots = max(text, daysBack(retention.effectiveScreenshotDays))
    hourSummaries = t - Double(RetentionSettings.clamped(analysis.hourRetentionDays)) * 86_400
    daySummaries = t - Double(RetentionSettings.clamped(analysis.dayRetentionDays)) * 86_400
  }
}

/// What one pass deleted, for the log and for tests.
public struct RetentionReport: Sendable, Equatable {
  /// Captures deleted with their text (`RetentionCutoffs.text`).
  public var capturesDeleted = 0
  /// Captures that kept their text but lost their screenshot (`RetentionCutoffs.screenshots`).
  public var screenshotsDropped = 0
  /// Frame and thumbnail files removed from disk.
  public var filesRemoved = 0
  /// Queued backup uploads dropped because their file is gone.
  public var uploadsDropped = 0
  /// What went wrong, step by step; the other steps still ran.
  public var errors: [String] = []

  public init() {}
}

/// Deletes expired screenshots and captures from this Mac. Only files under `Frames/` and `Thumbs/` are ever
/// removed; summaries, activities and threads are not touched here. A backup keeps what it already holds.
public enum Retention {
  /// One pass over captures: whole captures older than `cutoffs.text` first, then screenshots older than
  /// `cutoffs.screenshots`, then their files and the folders they leave empty, then queued uploads of frames that
  /// are gone. Each step logs and carries on when one fails.
  @discardableResult
  public static func sweep(
    database: AppDatabase, location: StoreLocation, cutoffs: RetentionCutoffs, fileManager: FileManager = .default
  ) -> RetentionReport {
    var report = RetentionReport()
    var paths: [String] = []
    do {
      let deleted = try database.pruneCaptures(before: cutoffs.text)
      report.capturesDeleted = deleted.count
      paths += deleted.flatMap { [$0.framePath, $0.thumbPath].compactMap { $0 } }
    } catch {
      report.errors.append("captures: \(error.localizedDescription)")
    }
    do {
      let dropped = try database.pruneFrames(before: cutoffs.screenshots)
      report.screenshotsDropped = dropped.count
      paths += dropped.flatMap { [$0.framePath, $0.thumbPath].compactMap { $0 } }
    } catch {
      report.errors.append("screenshots: \(error.localizedDescription)")
    }
    if !paths.isEmpty {
      report.filesRemoved = removeFiles(paths, location: location, fileManager: fileManager, errors: &report.errors)
      removeEmptyDirectories(under: location.root.appendingPathComponent("Frames"), fileManager: fileManager)
      removeEmptyDirectories(under: location.root.appendingPathComponent("Thumbs"), fileManager: fileManager)
    }
    do {
      // A frame whose upload was still queued when its file went (here, or read and deleted in text-only mode)
      // would fail on every drain and keep Settings showing a backup problem.
      report.uploadsDropped = try database.dropOrphanedFrameUploads()
    } catch {
      report.errors.append("uploads: \(error.localizedDescription)")
    }
    return report
  }

  /// Whether retention may delete this stored path: only a frame or thumbnail inside the store, never a path that
  /// climbs out of it.
  static func isDeletable(_ relative: String) -> Bool {
    (relative.hasPrefix("Frames/") || relative.hasPrefix("Thumbs/"))
      && !relative.split(separator: "/").contains("..")
  }

  static func removeFiles(_ paths: [String], location: StoreLocation, fileManager: FileManager, errors: inout [String]) -> Int {
    var removed = 0
    for relative in paths where isDeletable(relative) {
      let url = location.url(relative)
      guard fileManager.fileExists(atPath: url.path) else { continue }
      do {
        try fileManager.removeItem(at: url)
        removed += 1
      } catch {
        errors.append("file: \(error.localizedDescription)")
      }
    }
    return removed
  }

  /// Removes the day folders retention emptied, deepest first; `root` itself stays.
  static func removeEmptyDirectories(under root: URL, fileManager: FileManager) {
    guard fileManager.fileExists(atPath: root.path),
      let enumerator = fileManager.enumerator(
        at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
    else { return }
    var subdirs: [URL] = []
    for case let url as URL in enumerator where (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
      subdirs.append(url)
    }
    for dir in subdirs.sorted(by: { $0.path.count > $1.path.count }) {
      if (try? fileManager.contentsOfDirectory(atPath: dir.path).isEmpty) == true {
        try? fileManager.removeItem(at: dir)
      }
    }
  }

  /// Bytes the stored screenshots and thumbnails take on disk now. Walks every file, so call it off the main thread.
  public static func screenshotBytes(location: StoreLocation, fileManager: FileManager = .default) -> Int64 {
    var total: Int64 = 0
    let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isRegularFileKey]
    for folder in ["Frames", "Thumbs"] {
      guard
        let enumerator = fileManager.enumerator(
          at: location.root.appendingPathComponent(folder), includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
      else { continue }
      for case let url as URL in enumerator {
        guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
        total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
      }
    }
    return total
  }
}
