import Foundation

/// Local hours and days as UTC instants, cut by `Calendar`, so 23- and 25-hour daylight-saving days come out right
/// (`DayTimeline.grid`'s 144 × 600 s would skip or shift an hour on those days). Slots are 10 minutes aligned to UTC,
/// which matches local time in every zone a multiple of 10 minutes from UTC (+05:30 included).
public enum HourClock {
  public static let slotSeconds: Double = 600

  static func calendar(_ tz: TimeZone) -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = tz
    return calendar
  }

  static func dayString(_ date: Date, calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }

  static func window(_ interval: DateInterval, tz: TimeZone, calendar: Calendar) -> HourWindow {
    HourWindow(
      start: interval.start.timeIntervalSince1970, end: interval.end.timeIntervalSince1970,
      day: dayString(interval.start, calendar: calendar), tzID: tz.identifier,
      tzOffset: tz.secondsFromGMT(for: interval.start))
  }

  /// The local day containing `t`: its `YYYY-MM-DD` and its bounds.
  public static func day(containing t: Double, tz: TimeZone) -> (day: String, start: Double, end: Double) {
    let calendar = calendar(tz)
    let date = Date(timeIntervalSince1970: t)
    guard let interval = calendar.dateInterval(of: .day, for: date) else {
      let start = (t / 86_400).rounded(.down) * 86_400
      return (dayString(date, calendar: calendar), start, start + 86_400)
    }
    return (dayString(interval.start, calendar: calendar), interval.start.timeIntervalSince1970, interval.end.timeIntervalSince1970)
  }

  /// The local hour containing `t`. On the night clocks go back, the repeated hour comes twice, as two windows.
  public static func hour(containing t: Double, tz: TimeZone) -> HourWindow {
    let calendar = calendar(tz)
    let date = Date(timeIntervalSince1970: t)
    let interval = calendar.dateInterval(of: .hour, for: date)
      ?? DateInterval(start: Date(timeIntervalSince1970: (t / 3600).rounded(.down) * 3600), duration: 3600)
    return window(interval, tz: tz, calendar: calendar)
  }

  /// `hour(containing:tz:)` after a change of time zone: a window never starts before the previous one ended, so an
  /// hour cut in the new zone (`+05:30` after `+08:00`) starts where the old zone's last hour stopped.
  public static func hour(containing t: Double, tz: TimeZone, notBefore: Double?) -> HourWindow {
    var window = hour(containing: t, tz: tz)
    if let notBefore, notBefore > window.start, notBefore < window.end { window.start = notBefore }
    return window
  }

  /// Every local hour of `day` (`YYYY-MM-DD`): 23, 24 or 25 of them. Empty when `day` is not a date.
  public static func hours(of day: String, in tz: TimeZone) -> [HourWindow] {
    let calendar = calendar(tz)
    let parts = day.split(separator: "-").compactMap { Int($0) }
    guard parts.count == 3,
      let noon = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12)),
      let dayInterval = calendar.dateInterval(of: .day, for: noon)
    else { return [] }
    var result: [HourWindow] = []
    var cursor = dayInterval.start
    while cursor < dayInterval.end, result.count < 26 {
      guard let interval = calendar.dateInterval(of: .hour, for: cursor), interval.end > cursor else { break }
      let clipped = DateInterval(start: max(interval.start, dayInterval.start), end: min(interval.end, dayInterval.end))
      var window = window(clipped, tz: tz, calendar: calendar)
      window.day = day
      result.append(window)
      cursor = interval.end
    }
    return result
  }

  /// The UTC-aligned 10-minute slots overlapping a window, clipped to it.
  public static func slots(of window: HourWindow) -> [(start: Double, end: Double)] {
    var result: [(start: Double, end: Double)] = []
    var start = window.start
    while start < window.end {
      let next = min(((start / slotSeconds).rounded(.down) + 1) * slotSeconds, window.end)
      result.append((start, next))
      start = next
    }
    return result
  }
}
