import Foundation
import Testing

@testable import ScreencapCore

/// Text-only mode keeps no frame for a capture once its text is read; the `screenshot` tool hands back that text.
struct TextOnlyAgentToolsTests {
  @Test func screenshotOfATextOnlyCaptureCarriesItsScreenText() throws {
    let f = try AgentFixture()
    let moment = f.at("2026-10-15 14:59")
    try f.writable.insert(
      Capture(
        id: "text-only", at: moment, trigger: .timer, displayID: 1, isFocusedDisplay: true,
        context: ForegroundContext(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Notes"),
        framePath: nil, thumbPath: nil, pixelWidth: 1600, pixelHeight: 1000, dHash: 0, duplicateOf: nil,
        ocrState: .done))
    try f.writable.saveOCR(
      captureID: "text-only", lines: [OCRLine(text: "Quarterly numbers", x: 0.1, y: 0.4, width: 0.5, height: 0.05)], milliseconds: 1)

    let problem = f.problem("screenshot", ["at": "2026-10-15 14:59:30"])
    #expect(problem?.hasPrefix("Screencap kept no image of the screen at 2026-10-15 14:59:00 (Safari): text-only mode") == true)
    #expect(problem?.contains("Quarterly numbers") == true)
    #expect(problem?.contains("no longer on this Mac") == false)
  }

  /// A screenshot past its retention is gone while its text stays: the tool says that, not that text-only mode is on.
  @Test func screenshotPastRetentionSaysSoAndCarriesItsText() throws {
    let f = try AgentFixture()
    let moment = f.at("2026-09-20 10:00")
    try f.writable.insert(
      Capture(
        id: "expired", at: moment, trigger: .timer, displayID: 1, isFocusedDisplay: true,
        context: ForegroundContext(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Notes"),
        framePath: nil, thumbPath: nil, pixelWidth: 1600, pixelHeight: 1000, dHash: 0, duplicateOf: nil,
        ocrState: .done))
    try f.writable.saveOCR(
      captureID: "expired", lines: [OCRLine(text: "Invented budget table", x: 0.1, y: 0.4, width: 0.5, height: 0.05)], milliseconds: 1)

    let problem = f.problem("screenshot", ["at": "2026-09-20 10:00:30"])
    #expect(problem?.contains("screenshots are kept for 14 days") == true)
    #expect(problem?.contains("text-only mode") == false)
    #expect(problem?.contains("Invented budget table") == true)
  }
}
