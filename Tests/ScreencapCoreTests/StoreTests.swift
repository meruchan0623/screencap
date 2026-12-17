import Foundation
import Testing

@testable import ScreencapCore

@Test func databaseOpensWithSchema() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  let db = try AppDatabase(path: dir.appendingPathComponent("t.sqlite").path)
  let tables = try db.reader.read { try String.fetchAll($0, sql: "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name") }
  #expect(tables.contains("capture"))
  #expect(tables.contains("thread"))
}

@Test func pruneCapturesRemovesOldRowsAndSearchRows() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let db = try AppDatabase(path: dir.appendingPathComponent("t.sqlite").path)

  let oldCapture = Capture(
    id: "OLD-1", at: 1000, trigger: .timer, displayID: 1, isFocusedDisplay: true,
    context: ForegroundContext(bundleID: "com.test", appName: "Test", windowTitle: "Old Window"),
    framePath: "Frames/2026/01/01/OLD-1.heic", thumbPath: "Thumbs/2026/01/01/OLD-1.heic",
    pixelWidth: 100, pixelHeight: 100, dHash: 1, duplicateOf: nil, ocrState: .done)
  let newCapture = Capture(
    id: "NEW-1", at: 2000, trigger: .timer, displayID: 1, isFocusedDisplay: true,
    context: ForegroundContext(bundleID: "com.test", appName: "Test", windowTitle: "New Window"),
    framePath: "Frames/2026/01/15/NEW-1.heic", thumbPath: "Thumbs/2026/01/15/NEW-1.heic",
    pixelWidth: 100, pixelHeight: 100, dHash: 2, duplicateOf: nil, ocrState: .done)
  try db.insert(oldCapture)
  try db.insert(newCapture)
  try db.saveOCR(captureID: "OLD-1", lines: [OCRLine(text: "oldtext", x: 0, y: 0, width: 1, height: 1)], milliseconds: 5)
  try db.saveOCR(captureID: "NEW-1", lines: [OCRLine(text: "newtext", x: 0, y: 0, width: 1, height: 1)], milliseconds: 5)

  let pruned = try db.pruneCaptures(before: 1500)
  #expect(pruned.count == 1)
  #expect(pruned.first?.id == "OLD-1")
  #expect(try db.capture(id: "OLD-1") == nil)
  #expect(try db.capture(id: "NEW-1") != nil)
  #expect(try db.ocrLines(captureID: "OLD-1").isEmpty)
  #expect(try db.search("oldtext").isEmpty)
  #expect(try db.search("newtext").count == 1)
}

@Test func defaultCaptureIntervalIsThirtySeconds() {
  #expect(Settings().captureInterval == 30)
  #expect(Settings().language == .system)
}

@Test func settingsDecodesChineseLanguage() throws {
  let json = Data(#"{"language":"zh-Hans"}"#.utf8)
  let decoded = try JSONDecoder().decode(Settings.self, from: json)
  #expect(decoded.language == .chineseSimplified)
}

@Test func retentionDropsQueuedUploadsOfPrunedFrames() throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }
  let db = try AppDatabase(path: dir.appendingPathComponent("t.sqlite").path)
  func capture(_ id: String, at: Double) -> Capture {
    Capture(
      id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
      context: ForegroundContext(bundleID: "com.test", appName: "Test", windowTitle: id),
      framePath: "Frames/\(id).heic", thumbPath: "Thumbs/\(id).heic",
      pixelWidth: 100, pixelHeight: 100, dHash: 1, duplicateOf: nil, ocrState: .done)
  }
  try db.insert(capture("OLD", at: 1000))
  try db.insert(capture("NEW", at: 2000))
  try db.enqueueBackup(.frame, objectKey: "f1/frames/OLD", localPath: "Frames/OLD.heic", at: 1000)
  try db.enqueueBackup(.frame, objectKey: "f1/frames/NEW", localPath: "Frames/NEW.heic", at: 2000)
  try db.enqueueBackup(.rows, objectKey: "f1/rows/day", at: 2000)

  #expect(try db.dropOrphanedFrameUploads() == 0)
  _ = try db.pruneCaptures(before: 1500)
  #expect(try db.dropOrphanedFrameUploads() == 1)
  let due = try db.dueBackupJobs(now: 10_000, limit: 10).map(\.objectKey).sorted()
  #expect(due == ["f1/frames/NEW", "f1/rows/day"])
}
