import Foundation

/// How long this Mac keeps screenshots and screen text. Older ones are deleted every hour, oldest first; activities
/// and threads stay. Hour and day summaries keep their own days in `AnalysisSettings`.
public struct RetentionSettings: Sendable, Equatable, Codable {
  /// Days a screenshot (and its thumbnail) is kept. The capture's screen text stays after the picture goes.
  public var screenshotDays = 14
  /// Days a capture is kept at all: its row, screen text and search entry, and its screenshot if still there.
  public var textDays = 14

  /// The longest any value may be: beyond ten years a typo, not a choice, and date arithmetic stays far from overflow.
  public static let longestDays = 3650

  public init() {}

  public init(screenshotDays: Int, textDays: Int) {
    self.screenshotDays = screenshotDays
    self.textDays = textDays
  }

  /// Missing, unreadable or out-of-range values keep their defaults, so settings saved by an older build (or edited
  /// by hand) still load and never turn into "delete everything now".
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = RetentionSettings()
    func days(_ key: CodingKeys, _ fallback: Int) -> Int {
      guard let value = (try? c.decodeIfPresent(Int.self, forKey: key)) ?? nil, (1...Self.longestDays).contains(value) else {
        return fallback
      }
      return value
    }
    screenshotDays = days(.screenshotDays, d.screenshotDays)
    textDays = days(.textDays, d.textDays)
  }

  /// A screenshot cannot outlive its capture: deleting the capture deletes the picture too.
  public var effectiveScreenshotDays: Int { min(Self.clamped(screenshotDays), effectiveTextDays) }
  public var effectiveTextDays: Int { Self.clamped(textDays) }

  static func clamped(_ days: Int) -> Int { min(max(1, days), longestDays) }
}
