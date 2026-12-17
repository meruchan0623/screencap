import Foundation
import Testing

@testable import ScreencapCore

@Suite struct CaptureStretchesTests {
  func capture(
    _ id: String, at: Double, app: String = "Browser", bundle: String = "com.example.browser", title: String? = nil, host: String? = nil,
    duplicateOf: String? = nil, framed: Bool = false, ocr: OCRState = .done
  ) -> Capture {
    Capture(
      id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
      context: ForegroundContext(bundleID: bundle, appName: app, windowTitle: title, urlHost: host), framePath: framed ? "f/\(id)" : nil,
      thumbPath: framed ? "t/\(id)" : nil, pixelWidth: 1600, pixelHeight: 1000, dHash: Int64(bitPattern: id.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }), duplicateOf: duplicateOf,
      ocrState: ocr)
  }

  @Test func capturesOfOnePlaceInARowAreOneStretch() {
    let captures = [
      capture("a", at: 0, title: "Spec - Browser", host: "docs.example"),
      capture("b", at: 60, title: "Spec - Browser", host: "docs.example"),
      capture("c", at: 120, app: "Chat", bundle: "chat.app", title: "General"),
      capture("d", at: 180, title: "Spec - Browser", host: "docs.example"),
      // A long break ends a stretch even in the same place.
      capture("e", at: 1200, title: "Spec - Browser", host: "docs.example"),
      capture("own", at: 1260, app: "Screencap", bundle: Moments.ownBundleID),
    ]
    let stretches = CaptureStretches.make(captures, until: 2000)
    #expect(stretches.map { $0.captures.map(\.id) } == [["a", "b"], ["c"], ["d"], ["e"]])
    #expect(stretches[0].title == "Spec")
    #expect(stretches[0].start == 0 && stretches[0].end == 120)
    #expect(stretches[1].appName == "Chat")
  }

  @Test func placesAddUpTheirTimeMostFirst() {
    let captures = (0..<5).map { capture("a\($0)", at: Double($0) * 60, host: "docs.example") } + [capture("c", at: 300, app: "Chat", bundle: "chat.app")]
    let places = CaptureStretches.places(captures, until: 330)
    #expect(places.map(\.appName) == ["Browser", "Chat"])
    #expect(places[0].seconds == 300 && places[0].host == "docs.example")
    #expect(places[1].seconds == 30)
  }

  @Test func onlyCapturesNoActivityHoldsAreUnsorted() {
    let captures = [capture("a", at: 10), capture("b", at: 100), capture("c", at: 500)]
    let activity = Activity(firstCaptureID: "a", lastCaptureID: "b", startAt: 0, endAt: 200, captureCount: 2, isOpen: false)
    #expect(CaptureStretches.unsorted(captures, activities: [activity]).map(\.id) == ["c"])
    #expect(CaptureStretches.unsorted(captures, activities: []).count == 3)
  }

  @Test func aScreenWithAPictureOrTextStandsForTheRest() {
    let unread = capture("a", at: 0, ocr: .skipped)
    let read = capture("b", at: 60)
    let framed = capture("c", at: 120, framed: true, ocr: .skipped)
    #expect(CaptureStretches.representative(among: [unread, read])?.id == "b")
    #expect(CaptureStretches.representative(among: [unread, read, framed])?.id == "c")
    #expect(CaptureStretches.representative(among: [capture("d", at: 0, duplicateOf: "x")]) == nil)
  }

  @Test func theCanvasShowsCapturesNoActivityHoldsAsNotSortedYet() {
    let grouper = CanvasGrouper(seen: [], sessions: ClaudeSessionIndex(sessions: []))
    let captures = (0..<4).map { capture("c\($0)", at: 1000 + Double($0) * 60, title: "Spec", host: "docs.example") }
    let day = grouper.day(activities: [], captures: captures, threads: [:], from: 0, to: 86_400)
    #expect(day.threads.map(\.id) == [0])
    #expect(day.threads[0].things.flatMap(\.shots).count == 4)
    #expect(day.threads[0].seconds == 240)
  }

  @Test func aDayWithCapturesButNoActivityIsACanvasDay() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let db = try AppDatabase(path: dir.appendingPathComponent("t.sqlite").path)
    let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!.timeIntervalSince1970
    try db.insert(capture("a", at: noon))
    try db.insert(capture("b", at: noon + 60))
    let days = try db.canvasDays()
    #expect(days.count == 1)
    #expect(days[0].captures == 2)
    #expect(days[0].start == Calendar.current.startOfDay(for: Date(timeIntervalSince1970: noon)).timeIntervalSince1970)
  }
}
