import Foundation
import Testing

@testable import ScreencapCore

/// A store in a temporary folder with frame files on disk, removed when the test ends.
private final class RetentionStore {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("retention-\(UUID().uuidString)")
  let location: StoreLocation
  let database: AppDatabase

  init() throws {
    location = StoreLocation(root: root)
    database = try location.openDatabase()
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  /// A capture of an invented page at `at`, its frame and thumbnail written to disk under `day`, its text read
  /// unless `ocr` says otherwise.
  @discardableResult
  func capture(
    _ id: String, at: Double, day: String = "2026/10/01", text: String? = nil, ocr: OCRState = .done, duplicateOf: String? = nil
  ) throws -> Capture {
    let frame = duplicateOf == nil ? "Frames/\(day)/\(id).heic" : nil
    let thumb = duplicateOf == nil ? "Thumbs/\(day)/\(id).heic" : nil
    for path in [frame, thumb].compactMap({ $0 }) { try write(path) }
    let capture = Capture(
      id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
      context: ForegroundContext(bundleID: "com.example.reader", appName: "Reader", windowTitle: "Notes on \(id)"),
      framePath: frame, thumbPath: thumb, pixelWidth: 100, pixelHeight: 100, dHash: 1, duplicateOf: duplicateOf,
      ocrState: duplicateOf != nil ? .notNeeded : (ocr == .done && text != nil ? .pending : ocr))
    try database.insert(capture)
    if let text, ocr == .done {
      try database.saveOCR(captureID: id, lines: [OCRLine(text: text, x: 0, y: 0, width: 1, height: 1)], milliseconds: 1)
    }
    return capture
  }

  func write(_ relative: String) throws {
    let url = location.url(relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("invented frame".utf8).write(to: url)
  }

  func exists(_ relative: String) -> Bool { FileManager.default.fileExists(atPath: location.url(relative).path) }

  func sweep(screenshotsBefore: Double, textBefore: Double) -> RetentionReport {
    Retention.sweep(
      database: database, location: location,
      cutoffs: RetentionCutoffs(screenshots: screenshotsBefore, text: textBefore, hourSummaries: 0, daySummaries: 0))
  }
}

@Suite struct RetentionTests {
  @Test func anExpiredScreenshotGoesButItsTextStaysSearchable() throws {
    let store = try RetentionStore()
    try store.capture("OLD", at: 1000, day: "2026/10/01", text: "lighthouse timetable")
    try store.capture("NEW", at: 3000, day: "2026/10/03", text: "harbour ferry")

    let report = store.sweep(screenshotsBefore: 2000, textBefore: 500)
    #expect(report.capturesDeleted == 0)
    #expect(report.screenshotsDropped == 1)
    #expect(report.filesRemoved == 2)
    #expect(report.errors.isEmpty)

    let old = try #require(try store.database.capture(id: "OLD"))
    #expect(old.framePath == nil)
    #expect(old.thumbPath == nil)
    #expect(!store.exists("Frames/2026/10/01/OLD.heic"))
    #expect(!store.exists("Thumbs/2026/10/01/OLD.heic"))
    // The emptied day folders go; the newer day's stay with its files.
    #expect(!store.exists("Frames/2026/10/01"))
    #expect(store.exists("Frames/2026/10/03/NEW.heic"))
    #expect(try store.database.capture(id: "NEW")?.framePath == "Frames/2026/10/03/NEW.heic")
    #expect(try store.database.ocrLines(captureID: "OLD").map(\.text) == ["lighthouse timetable"])
    #expect(try store.database.search("lighthouse").map(\.captureID) == ["OLD"])

    // A second pass finds nothing more to do.
    #expect(store.sweep(screenshotsBefore: 2000, textBefore: 500) == RetentionReport())
  }

  @Test func expiredTextTakesTheWholeCapture() throws {
    let store = try RetentionStore()
    try store.capture("OLD", at: 1000, text: "lighthouse timetable")
    try store.capture("NEW", at: 3000, day: "2026/10/03", text: "harbour ferry")

    let report = store.sweep(screenshotsBefore: 2000, textBefore: 2000)
    #expect(report.capturesDeleted == 1)
    #expect(report.screenshotsDropped == 0)
    #expect(report.filesRemoved == 2)
    #expect(try store.database.capture(id: "OLD") == nil)
    #expect(try store.database.search("lighthouse").isEmpty)
    #expect(try store.database.search("harbour").map(\.captureID) == ["NEW"])
    #expect(!store.exists("Frames/2026/10/01/OLD.heic"))
  }

  @Test func aScreenshotWaitsUntilItsTextIsRead() throws {
    let store = try RetentionStore()
    try store.capture("WAITING", at: 1000, ocr: .pending)

    #expect(store.sweep(screenshotsBefore: 2000, textBefore: 500).screenshotsDropped == 0)
    #expect(try store.database.capture(id: "WAITING")?.framePath != nil)
    #expect(store.exists("Frames/2026/10/01/WAITING.heic"))

    try store.database.saveOCR(captureID: "WAITING", lines: [OCRLine(text: "tide table", x: 0, y: 0, width: 1, height: 1)], milliseconds: 1)
    #expect(store.sweep(screenshotsBefore: 2000, textBefore: 500).screenshotsDropped == 1)
    #expect(!store.exists("Frames/2026/10/01/WAITING.heic"))
    #expect(try store.database.search("tide").map(\.captureID) == ["WAITING"])
  }

  /// A duplicate has no file of its own and shows its original's: the original's picture stays while a duplicate
  /// newer than the cutoff still needs it.
  @Test func aScreenshotRepeatedAfterTheCutoffIsKept() throws {
    let store = try RetentionStore()
    try store.capture("ORIGINAL", at: 1000, text: "station map")
    try store.capture("REPEAT", at: 2500, duplicateOf: "ORIGINAL")

    #expect(store.sweep(screenshotsBefore: 2000, textBefore: 500).screenshotsDropped == 0)
    #expect(store.exists("Frames/2026/10/01/ORIGINAL.heic"))

    #expect(store.sweep(screenshotsBefore: 3000, textBefore: 500).screenshotsDropped == 1)
    #expect(!store.exists("Frames/2026/10/01/ORIGINAL.heic"))
    #expect(try store.database.capture(id: "REPEAT")?.duplicateOf == "ORIGINAL")
  }

  @Test func onlyFramesAndThumbnailsInsideTheStoreAreDeleted() throws {
    let store = try RetentionStore()
    try store.write("Elsewhere/kept.heic")
    let odd = Capture(
      id: "ODD", at: 1000, trigger: .timer, displayID: 1, isFocusedDisplay: true, context: ForegroundContext(),
      framePath: "Elsewhere/kept.heic", thumbPath: "Frames/../Elsewhere/kept.heic", pixelWidth: 1, pixelHeight: 1, dHash: 0,
      duplicateOf: nil, ocrState: .done)
    try store.database.insert(odd)

    let report = store.sweep(screenshotsBefore: 2000, textBefore: 500)
    #expect(report.screenshotsDropped == 1)
    #expect(report.filesRemoved == 0)
    #expect(store.exists("Elsewhere/kept.heic"))
    #expect(!Retention.isDeletable("Frames/../Elsewhere/kept.heic"))
    #expect(!Retention.isDeletable("/Users/example/Frames/a.heic"))
    #expect(Retention.isDeletable("Thumbs/2026/10/01/a.heic"))
  }

  @Test func queuedUploadsOfExpiredScreenshotsAreDropped() throws {
    let store = try RetentionStore()
    try store.capture("OLD", at: 1000, text: "lighthouse timetable")
    try store.capture("NEW", at: 3000, day: "2026/10/03", text: "harbour ferry")
    try store.database.enqueueBackup(.frame, objectKey: "f1/frames/OLD", localPath: "Frames/2026/10/01/OLD.heic", at: 1000)
    try store.database.enqueueBackup(.frame, objectKey: "f1/frames/NEW", localPath: "Frames/2026/10/03/NEW.heic", at: 3000)

    #expect(store.sweep(screenshotsBefore: 2000, textBefore: 500).uploadsDropped == 1)
    #expect(try store.database.dueBackupJobs(now: 10_000, limit: 10).map(\.objectKey) == ["f1/frames/NEW"])
  }

  // MARK: Settings and cutoffs

  @Test func aScreenshotIsNeverKeptLongerThanItsText() {
    #expect(RetentionSettings(screenshotDays: 60, textDays: 7).effectiveScreenshotDays == 7)
    #expect(RetentionSettings(screenshotDays: 3, textDays: 30).effectiveScreenshotDays == 3)
    #expect(RetentionSettings(screenshotDays: 0, textDays: -5).effectiveTextDays == 1)
    #expect(RetentionSettings(screenshotDays: 0, textDays: -5).effectiveScreenshotDays == 1)
    #expect(RetentionSettings(screenshotDays: .max, textDays: .max).effectiveTextDays == RetentionSettings.longestDays)

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let cutoffs = RetentionCutoffs(
      retention: RetentionSettings(screenshotDays: 90, textDays: 7), analysis: AnalysisSettings(), now: now)
    #expect(cutoffs.screenshots == cutoffs.text)
  }

  @Test func settingsFromAnOlderBuildKeepFourteenDays() throws {
    func decode(_ json: String) throws -> RetentionSettings {
      try JSONDecoder().decode(Settings.self, from: Data(json.utf8)).retention
    }
    let defaults = RetentionSettings(screenshotDays: 14, textDays: 14)
    #expect(RetentionSettings() == defaults)
    #expect(try decode(#"{"appearance":"Dark"}"#) == defaults)
    #expect(try decode(#"{"retention":{}}"#) == defaults)
    #expect(try decode(#"{"retention":"forever"}"#) == defaults)
    #expect(try decode(#"{"retention":{"screenshotDays":"many","textDays":-3}}"#) == defaults)
    #expect(try decode(#"{"retention":{"screenshotDays":0,"textDays":99999999}}"#) == defaults)
    #expect(try decode(#"{"retention":{"screenshotDays":3}}"#) == RetentionSettings(screenshotDays: 3, textDays: 14))

    var settings = Settings()
    settings.retention = RetentionSettings(screenshotDays: 7, textDays: 90)
    let saved = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
    #expect(saved.retention == settings.retention)
  }

  @Test func cutoffsCountWholeLocalDaysBackFromToday() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    func local(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0) throws -> Date {
      try #require(calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h)))
    }
    var analysis = AnalysisSettings()
    analysis.hourRetentionDays = 30
    analysis.dayRetentionDays = 365

    let now = try local(2026, 10, 15, 15)
    let cutoffs = RetentionCutoffs(
      retention: RetentionSettings(screenshotDays: 3, textDays: 14), analysis: analysis, now: now, calendar: calendar)
    let october12 = try local(2026, 10, 12)
    let october1 = try local(2026, 10, 1)
    #expect(cutoffs.screenshots == october12.timeIntervalSince1970)
    #expect(cutoffs.text == october1.timeIntervalSince1970)
    #expect(cutoffs.hourSummaries == now.timeIntervalSince1970 - 30 * 86_400)
    #expect(cutoffs.daySummaries == now.timeIntervalSince1970 - 365 * 86_400)

    // Across the end of daylight saving time a day back is still midnight, not 24 hours.
    let afterChange = try local(2026, 11, 3, 10)
    let shifted = RetentionCutoffs(
      retention: RetentionSettings(screenshotDays: 3, textDays: 3), analysis: analysis, now: afterChange, calendar: calendar)
    let october31 = try local(2026, 10, 31)
    #expect(shifted.screenshots == october31.timeIntervalSince1970)
    #expect(afterChange.timeIntervalSince(october31) == 3 * 86_400 + 3600 + 10 * 3600)
    #expect(shifted.text == shifted.screenshots)
  }

  /// The hourly pass reads the settings it is given each time: shortening screen text takes the screenshots along.
  @Test func aSweepFollowsTheSettingsItIsGiven() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let store = try RetentionStore()
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 15, hour: 12)))
    let tenDaysAgo = now.addingTimeInterval(-10 * 86_400).timeIntervalSince1970
    try store.capture("TEN", at: tenDaysAgo, day: "2026/10/05", text: "museum hours")

    func sweep(_ retention: RetentionSettings) -> RetentionReport {
      Retention.sweep(
        database: store.database, location: store.location,
        cutoffs: RetentionCutoffs(retention: retention, analysis: AnalysisSettings(), now: now, calendar: calendar))
    }
    #expect(sweep(RetentionSettings()) == RetentionReport())
    #expect(sweep(RetentionSettings(screenshotDays: 7, textDays: 14)).screenshotsDropped == 1)
    #expect(try store.database.search("museum").map(\.captureID) == ["TEN"])
    #expect(sweep(RetentionSettings(screenshotDays: 7, textDays: 7)).capturesDeleted == 1)
    #expect(try store.database.capture(id: "TEN") == nil)
  }
}
