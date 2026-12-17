import Foundation

/// A run of captures in one app or on one site, with no long break inside: how a day reads before (or without) its
/// activities, when nothing has sorted the captures yet.
public struct CaptureStretch: Sendable, Equatable, Identifiable {
  public var id: String { captures.first?.id ?? "\(start)" }
  public var bundleID: String?
  public var appName: String
  public var host: String?
  /// The window title it showed longest, else the app's name.
  public var title: String
  public var start: Double
  public var end: Double
  /// Every capture of it, duplicates included, oldest first.
  public var captures: [Capture]

  public var minutes: Double { (end - start) / 60 }
  /// The capture that stands for it.
  public var representative: Capture? { CaptureStretches.representative(among: captures) }
}

/// An app or a site, with the time spent in it over a set of captures.
public struct PlaceTime: Sendable, Equatable, Identifiable {
  public var id: String { key }
  public var key: String
  public var bundleID: String?
  public var appName: String
  public var host: String?
  public var seconds: Double
  /// Its window titles, most time first.
  public var titles: [String]
  /// The capture that stands for it.
  public var representative: Capture?
  public var lastSeenAt: Double

  public var minutes: Double { seconds / 60 }
}

public enum CaptureStretches {
  /// A capture stands for the time until the next one, at most this long.
  public static let cadence = 60.0
  /// Captures further apart than this are not one stretch.
  public static let breakGap = 300.0

  /// The focused captures that show a place (not Screencap's own window), oldest first, with the time each stands for.
  static func timed(_ captures: [Capture], until end: Double) -> [(capture: Capture, seconds: Double)] {
    let usable = captures.filter { $0.isFocusedDisplay && $0.context.bundleID != Moments.ownBundleID }.sorted { $0.at < $1.at }
    return usable.enumerated().map { index, capture in
      let next = index + 1 < usable.count ? usable[index + 1].at : min(capture.at + cadence, end)
      return (capture, max(0, min(cadence, next - capture.at)))
    }
  }

  /// `captures` as stretches of one place each, oldest first.
  public static func make(_ captures: [Capture], until end: Double = .greatestFiniteMagnitude) -> [CaptureStretch] {
    var groups: [[(capture: Capture, seconds: Double)]] = []
    for item in timed(captures, until: end) {
      if let last = groups.last?.last, last.capture.context.placeKey == item.capture.context.placeKey,
        item.capture.at - last.capture.at <= breakGap
      {
        groups[groups.count - 1].append(item)
      } else {
        groups.append([item])
      }
    }
    return groups.compactMap { items -> CaptureStretch? in
      guard let first = items.first, let last = items.last else { return nil }
      let context = first.capture.context
      let app = appName(context)
      return CaptureStretch(
        bundleID: context.bundleID, appName: app, host: context.urlHost, title: mostTime(items).map { trimmed($0, app: app) } ?? app, start: first.capture.at,
        end: last.capture.at + max(last.seconds, 1), captures: items.map(\.capture))
    }
  }

  /// The apps and sites of `captures`, most time first.
  public static func places(_ captures: [Capture], until end: Double = .greatestFiniteMagnitude) -> [PlaceTime] {
    let byPlace = Dictionary(grouping: timed(captures, until: end)) { $0.capture.context.placeKey }
    return byPlace.compactMap { key, items -> PlaceTime? in
      guard let first = items.first else { return nil }
      var titles: [String: Double] = [:]
      for item in items {
        let title = ForegroundContext.stableTitle(item.capture.context.windowTitle).trimmingCharacters(in: .whitespaces)
        if !title.isEmpty { titles[trimmed(title, app: appName(item.capture.context)), default: 0] += item.seconds }
      }
      return PlaceTime(
        key: key, bundleID: first.capture.context.bundleID, appName: appName(first.capture.context), host: first.capture.context.urlHost,
        seconds: items.reduce(0) { $0 + $1.seconds }, titles: titles.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key),
        representative: representative(among: items.map(\.capture)), lastSeenAt: items.map(\.capture.at).max() ?? 0)
    }
    .sorted { $0.seconds == $1.seconds ? $0.key < $1.key : $0.seconds > $1.seconds }
  }

  /// The captures no activity holds yet: those after the last activity, and those between activities.
  public static func unsorted(_ captures: [Capture], activities: [Activity]) -> [Capture] {
    guard !activities.isEmpty else { return captures }
    let spans = activities.map { $0.startAt...$0.endAt }.sorted { $0.lowerBound < $1.lowerBound }
    return captures.filter { capture in
      // The first span starting after the capture, and the one before it, are the only ones that can hold it.
      var low = 0, high = spans.count
      while low < high {
        let mid = (low + high) / 2
        if spans[mid].lowerBound <= capture.at { low = mid + 1 } else { high = mid }
      }
      return !spans[..<low].suffix(8).contains { $0.contains(capture.at) }
    }
  }

  /// The screen that stands for `captures`: one with a picture when any kept one, else one whose text was read, else
  /// any; nil when there is none but duplicates and Screencap's own window (see `Moments.representative`).
  public static func representative(among captures: [Capture]) -> Capture? {
    let kept = captures.filter { !$0.isDuplicate }
    let pictured = kept.filter { $0.framePath != nil }
    let read = kept.filter { $0.ocrState == .done }
    for pool in [pictured, read, captures] where !pool.isEmpty {
      if let found = Moments.representative(among: pool) { return found }
    }
    return nil
  }

  /// A window title without the app's name at its end ("Spec - Microsoft Edge" is "Spec").
  static func trimmed(_ title: String, app: String) -> String {
    for separator in [" - ", " — ", " – "] where title.hasSuffix(separator + app) && title.count > separator.count + app.count {
      return String(title.dropLast(separator.count + app.count))
    }
    return title
  }

  static func appName(_ context: ForegroundContext) -> String {
    if let name = context.appName, !name.isEmpty { return name }
    return context.bundleID?.split(separator: ".").last.map(String.init) ?? "Unknown app"
  }

  private static func mostTime(_ items: [(capture: Capture, seconds: Double)]) -> String? {
    var titles: [String: Double] = [:]
    for item in items {
      let title = ForegroundContext.stableTitle(item.capture.context.windowTitle).trimmingCharacters(in: .whitespaces)
      if !title.isEmpty { titles[title, default: 0] += max(item.seconds, 1) }
    }
    return titles.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
  }
}
