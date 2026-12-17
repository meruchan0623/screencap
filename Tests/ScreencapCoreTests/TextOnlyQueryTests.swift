import Foundation
import Testing

@testable import ScreencapCore

@Suite struct TextOnlyQueryTests {
  private func textOnlyCapture(
    id: String, at: Double, bundleID: String = "com.apple.TextEdit", appName: String = "TextEdit",
    windowTitle: String = "Notes.txt", urlHost: String? = nil, urlPath: String? = nil,
    dHash: Int64 = 0, duplicateOf: String? = nil, ocrState: OCRState = .done
  ) -> Capture {
    Capture(
      id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
      context: ForegroundContext(
        bundleID: bundleID, appName: appName, windowTitle: windowTitle, urlHost: urlHost, urlPath: urlPath),
      framePath: nil, thumbPath: nil, pixelWidth: 1600, pixelHeight: 1000,
      dHash: dHash, duplicateOf: duplicateOf, ocrState: ocrState)
  }

  @Test func momentsRepresentativeIncludesTextOnlyAndSkipsDuplicates() {
    let own = textOnlyCapture(id: "own", at: 100, bundleID: Moments.ownBundleID, appName: "Screencap")
    let first = textOnlyCapture(id: "c1", at: 130, dHash: 1)
    let second = textOnlyCapture(id: "c2", at: 160, dHash: 2)
    let dup1 = textOnlyCapture(id: "d1", at: 190, dHash: 2, duplicateOf: "c2", ocrState: .notNeeded)
    let dup2 = textOnlyCapture(id: "d2", at: 220, dHash: 2, duplicateOf: "c2", ocrState: .notNeeded)

    let rep = Moments.representative(among: [own, first, second, dup1, dup2])
    #expect(rep?.id == "c2")

    // Only duplicates (no non-duplicate capture) must still return nil.
    #expect(Moments.representative(among: [dup1, dup2]) == nil)
  }

  @Test func canvasGrouperIncludesTextOnlyCapturesAndSkipsDuplicates() {
    let c1 = textOnlyCapture(id: "c1", at: 1000, windowTitle: "Spec", urlHost: "docs.example", urlPath: "/spec", dHash: 0)
    let dup = textOnlyCapture(
      id: "d1", at: 1060, windowTitle: "Spec", urlHost: "docs.example", urlPath: "/spec",
      dHash: 0, duplicateOf: "c1", ocrState: .notNeeded)
    let c2 = textOnlyCapture(id: "c2", at: 1120, windowTitle: "Spec", urlHost: "docs.example", urlPath: "/spec", dHash: -1)

    let activity = Activity(
      id: 1, firstCaptureID: "c1", lastCaptureID: "c2", startAt: 1000, endAt: 1200,
      captureCount: 3, isOpen: false, threadID: 2, caption: "Reading spec", title: "Spec")

    let grouper = CanvasGrouper(seen: [], sessions: ClaudeSessionIndex(sessions: []))
    let day = grouper.day(activities: [activity], captures: [c1, dup, c2], threads: [2: "Work"], from: 0, to: 86_400)

    #expect(day.threads.count == 1)
    #expect(day.threads[0].things.count == 1)
    let shots = day.threads[0].things[0].shots
    #expect(shots.map { $0.captureID } == ["c1", "c2"])
    #expect(shots.allSatisfy { $0.thumbPath == nil && $0.framePath == nil })
  }

  @Test func latestFramePerThreadAndLastKeptCaptureIncludeTextOnlyAndSkipDuplicates() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try AppDatabase(path: dir.appendingPathComponent("t.sqlite").path)

    var thread = ActivityThread(name: "Writing", summary: "Drafting", category: .work, createdAt: 1000, lastSeenAt: 1200)
    try db.writer.write { try thread.insert($0) }
    let threadID = try #require(thread.id)

    let c1 = textOnlyCapture(id: "t1", at: 1000, dHash: 1)
    let c2 = textOnlyCapture(id: "t2", at: 1100, dHash: 2)
    let dup = textOnlyCapture(id: "t3", at: 1150, dHash: 2, duplicateOf: "t2", ocrState: .notNeeded)
    try db.insert(c1)
    try db.insert(c2)
    try db.insert(dup)

    try db.insert(Activity(
      firstCaptureID: "t1", lastCaptureID: "t3", startAt: 1000, endAt: 1200,
      captureCount: 3, isOpen: false, threadID: threadID, caption: "Drafting", title: "Notes"))

    let latestByThread = try db.latestFramePerThread()
    #expect(latestByThread[threadID]?.id == "t2")
    #expect(latestByThread[threadID]?.framePath == nil)
    #expect(latestByThread[threadID]?.thumbPath == nil)

    let lastKept = try db.lastKeptCapture(displayID: 1)
    #expect(lastKept?.id == "t2")
  }
}

/// Recovering OCR that failed or was cut short, and what the text viewer reads.
@Suite struct OCRRecoveryTests {
  func capture(
    _ id: String, at: Double, displayID: UInt32 = 1, frame: Bool, state: OCRState, duplicateOf: String? = nil
  ) -> Capture {
    Capture(
      id: id, at: at, trigger: .timer, displayID: displayID, isFocusedDisplay: true,
      context: ForegroundContext(appName: "Notes"), framePath: frame ? "Frames/\(id).heic" : nil, thumbPath: nil,
      pixelWidth: 100, pixelHeight: 100, dHash: 0, duplicateOf: duplicateOf, ocrState: state)
  }

  @Test func failedFramesAreQueuedAgainOnlyOnce() throws {
    let (_, db) = try temporaryStore()
    try db.insert(capture("withFrame", at: 10, frame: true, state: .failed))
    try db.insert(capture("textOnly", at: 11, frame: false, state: .failed))
    try db.insert(capture("done", at: 12, frame: true, state: .done))

    #expect(try db.requeueFailedOCR(now: 100) == 1)
    #expect(try db.capture(id: "withFrame")?.ocrState == .pending)
    #expect(try db.capture(id: "textOnly")?.ocrState == .failed)

    // It fails again: the next launch leaves it, and only a newer failure is queued.
    try db.markOCRFailed(captureID: "withFrame")
    try db.insert(capture("later", at: 150, frame: true, state: .failed))
    #expect(try db.requeueFailedOCR(now: 200) == 1)
    #expect(try db.capture(id: "withFrame")?.ocrState == .failed)
    #expect(try db.capture(id: "later")?.ocrState == .pending)
    #expect(try db.requeueFailedOCR(now: 300) == 0)
  }

  @Test func retryQueuesOnlyFailedCapturesWithAFrame() throws {
    let (_, db) = try temporaryStore()
    try db.insert(capture("withFrame", at: 10, frame: true, state: .failed))
    try db.insert(capture("textOnly", at: 11, frame: false, state: .failed))
    try db.insert(capture("done", at: 12, frame: true, state: .done))
    #expect(try db.retryOCR(captureID: "withFrame"))
    #expect(try db.capture(id: "withFrame")?.ocrState == .pending)
    #expect(try !db.retryOCR(captureID: "textOnly"))
    #expect(try !db.retryOCR(captureID: "done"))
    #expect(try db.capture(id: "done")?.ocrState == .done)
  }

  @Test func textOnlyCapturesLeftPendingByAQuitAreMarkedFailed() throws {
    let (_, db) = try temporaryStore()
    try db.insert(capture("stranded", at: 10, frame: false, state: .pending))
    try db.insert(capture("queued", at: 11, frame: true, state: .pending))
    #expect(try db.failStrandedOCR() == 1)
    #expect(try db.capture(id: "stranded")?.ocrState == .failed)
    #expect(try db.capture(id: "queued")?.ocrState == .pending)
  }

  @Test func duplicatesAndSkippedCapturesFindTheTextTheyShow() throws {
    let (_, db) = try temporaryStore()
    try db.insert(capture("read", at: 10, displayID: 2, frame: false, state: .pending))
    try db.saveOCR(
      captureID: "read", lines: [OCRLine(text: "文件", x: 0.1, y: 0.01, width: 0.02, height: 0.01)], milliseconds: 1)
    try db.insert(capture("dup", at: 20, displayID: 2, frame: false, state: .notNeeded, duplicateOf: "read"))
    try db.insert(capture("skipped", at: 30, displayID: 2, frame: false, state: .skipped))
    try db.insert(capture("otherDisplay", at: 31, displayID: 3, frame: false, state: .skipped))

    #expect(try db.ocrSource(captureID: "dup")?.id == "read")
    #expect(try db.ocrSource(captureID: "read")?.id == "read")
    #expect(try db.lastReadCapture(displayID: 2, atOrBefore: 30)?.id == "read")
    #expect(try db.lastReadCapture(displayID: 3, atOrBefore: 31) == nil)
    #expect(try db.lastReadCapture(displayID: 2, atOrBefore: 30, within: 5) == nil)
  }

  @Test func screenLinesKeepShortChineseWordsInReadingOrder() {
    let lines = [
      OCRLine(text: "第二行", x: 0.1, y: 0.2, width: 0.1, height: 0.02),
      OCRLine(text: "文件", x: 0.05, y: 0.01, width: 0.02, height: 0.01),
      OCRLine(text: "右", x: 0.5, y: 0.2, width: 0.01, height: 0.02),
      OCRLine(text: "  ", x: 0.6, y: 0.3, width: 0.01, height: 0.02),
    ]
    #expect(CaptureText.screenLines(lines) == ["文件", "第二行", "右"])
    // The models' reading order still drops the menu bar and fragments.
    #expect(CaptureText.readingOrder(lines) == ["第二行"])
  }
}

@Suite struct NearestReadCaptureTests {
  @Test func borrowsTheSameWindowsNearestReadText() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let location = StoreLocation(root: root)
    let database = try location.openDatabase()
    defer { try? FileManager.default.removeItem(at: root) }
    func capture(_ at: Double, title: String, state: OCRState) throws -> Capture {
      let c = Capture(
        at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
        context: ForegroundContext(bundleID: "com.anthropic.claude", appName: "Claude", windowTitle: title),
        framePath: nil, thumbPath: nil, pixelWidth: 10, pixelHeight: 10, dHash: 0, duplicateOf: nil, ocrState: state)
      try database.insert(c)
      return c
    }
    let far = try capture(100, title: "AI客服进化", state: .done)
    let other = try capture(1_480, title: "Another chat", state: .done)
    let near = try capture(1_560, title: "AI客服进化", state: .done)
    let lost = try capture(1_500, title: "AI客服进化", state: .failed)
    #expect(try database.nearestReadCapture(sameWindowAs: lost)?.id == near.id)
    #expect(try database.nearestReadCapture(sameWindowAs: lost, within: 30) == nil)
    _ = (far, other)
  }
}
