import Foundation
import GRDB

/// What the tools need from outside the store: the person's settings, the shared capture pause and who is calling.
/// The MCP server fills it in for every call, since settings can change between two.
public struct AgentHost: Sendable {
  public var settings: Settings
  public var pauses: CapturePauseStore?
  /// The client, for `paused_by` and the pause's owner.
  public var client: String

  public init(settings: Settings = Settings(), pauses: CapturePauseStore? = nil, client: String = "agent") {
    self.settings = settings
    self.pauses = pauses
    self.client = client
  }
}

extension AgentTools {
  /// Screens this far behind the newest one, still outside any activity, mean the sorting is not keeping up.
  static let sortingLagAllowed: Double = 15 * 60
  /// Who owns a pause an agent set; `resume` ends only those.
  static let agentPausePrefix = "agent"

  // MARK: - status

  func status() throws -> Output {
    let t = now()
    let settings = host.settings
    let latest = try database.focusedCaptures(before: .greatestFiniteMagnitude, count: 1).last
    let marker = try latest.flatMap { try database.markers(from: $0.at, to: .greatestFiniteMagnitude).last }
    let pause = host.pauses?.current(at: t)
    let interval = max(1, settings.captureInterval)
    let state = Self.recordingState(latest: latest, marker: marker, pause: pause, interval: interval, now: t)

    let dayStart = time.startOfDay(t)
    struct Counts {
      var first: Double?
      var textPending = 0
      var todayScreens = 0
      var todayActivities = 0
      var sortedThrough: Double?
      var unsorted = 0
    }
    let counts = try database.reader.read { db -> Counts in
      var counts = Counts()
      counts.first = try Double.fetchOne(db, sql: "SELECT MIN(at) FROM capture WHERE isFocusedDisplay = 1")
      counts.textPending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM capture WHERE ocrState = ?", arguments: [OCRState.pending.rawValue]) ?? 0
      counts.todayScreens =
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM capture WHERE isFocusedDisplay = 1 AND at >= ?", arguments: [dayStart]) ?? 0
      counts.todayActivities =
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM activity WHERE endAt > ? AND startAt < ?", arguments: [dayStart, t]) ?? 0
      // The newest activity's last screen: everything after it waits for the next sorting pass.
      counts.sortedThrough = try Double.fetchOne(
        db,
        sql: """
          SELECT c.at FROM activity a JOIN capture c ON c.id = a.lastCaptureID ORDER BY a.startAt DESC LIMIT 1
          """)
      counts.unsorted =
        try Int.fetchOne(
          db, sql: "SELECT COUNT(*) FROM capture WHERE isFocusedDisplay = 1 AND at > ?", arguments: [counts.sortedThrough ?? -1]) ?? 0
      return counts
    }
    // Captures kept out today on purpose: an excluded app or site, a private window, a password field or prompt, a
    // pause. A quiet stretch with these is not a stretch where nothing happened.
    let blocked = try database.blockedCaptures(day: TimeFormatter(timeZone: time.timeZone).day(t))
    let blockedTotal = blocked.reduce(0) { $0 + $1.count }
    let unsortedSeconds = latest.map { max(0, $0.at - (counts.sortedThrough ?? counts.first ?? $0.at)) } ?? 0
    let keepingUp = counts.unsorted == 0 || unsortedSeconds <= Self.sortingLagAllowed
    let minutesAgo = latest.map { Int(((t - $0.at) / 60).rounded()) }

    var hint: String
    switch state.kind {
    case "empty":
      hint = "Nothing is recorded yet: Screencap starts recording once the person opens it and allows Screen Recording."
    case "paused":
      hint = "Capture is paused\(pause.map { " until \(time.minute($0.until))" } ?? ""); nothing after \(latest.map { time.minute($0.at) } ?? "then") is recorded."
    case "running":
      hint = "The history is current to \(latest.map { time.minute($0.at) } ?? "now")."
    default:
      hint = "Nothing is recorded after \(latest.map { time.minute($0.at) } ?? "then") (\(state.text)). Say so when the person asks about a later moment."
    }
    if !keepingUp {
      let reach = counts.sortedThrough.map { "Activities are sorted only up to \(time.minute($0))" } ?? "No screens are sorted into activities yet"
      hint += " \(reach): for later moments use `search`, `now` or `screenshot`, which see every screen."
    }
    if settings.textOnlyMode { hint += " Text-only mode is on: there are no screenshots, only screen text." }
    if blockedTotal > 0 {
      hint += " \(blockedTotal) capture\(blockedTotal == 1 ? " was" : "s were") kept out today on purpose (see `blocked_today`): those moments are missing, not empty."
    }

    let digests = try digestStatus(settings: settings, now: t)
    if digests["state"] == "running" || digests["state"] == "behind" || digests["state"] == "failing" || digests["state"] == "budget",
      let through = digests["summarized_through"]?.string
    {
      hint += " Hour summaries reach \(through); `periods` marks later active hours pending."
    }

    let fields: [(String, JSONValue?)] = [
      ("now", .string(time.minute(t))),
      ("time_zone", .string(time.zoneName(at: t))),
      ("state", .string(state.kind)),
      ("capture", .string(state.text)),
      ("paused_until", pause.map { .string(time.minute($0.until)) }),
      ("paused_by", pause?.by.map(JSONValue.string)),
      ("latest_screen", latest.map { .string(time.moment($0.at)) }),
      ("latest_screen_minutes_ago", minutesAgo.map { .number(Double($0)) }),
      ("history_since", counts.first.map { .string(time.minute($0)) }),
      (
        "understanding",
        .fields([
          ("sorted_through", counts.sortedThrough.map { .string(time.moment($0)) }),
          ("unsorted_screens", .number(Double(counts.unsorted))),
          ("unsorted_minutes", .number(Double(Int((unsortedSeconds / 60).rounded())))),
          ("keeping_up", .bool(keepingUp)),
        ])
      ),
      ("text_pending", .number(Double(counts.textPending))),
      ("today", ["screens": .number(Double(counts.todayScreens)), "activities": .number(Double(counts.todayActivities))]),
      (
        "blocked_today",
        .fields([
          ("total", .number(Double(blockedTotal))),
          ("last_at", blocked.map(\.lastAt).max().map { .string(time.moment($0)) }),
          ("by_reason", .fields(blocked.map { ($0.reason.rawValue, JSONValue.number(Double($0.count))) })),
        ])
      ),
      ("digests", digests),
      (
        "settings",
        .fields([
          ("text_only", .bool(settings.textOnlyMode)),
          ("excluded_sites", .number(Double(settings.excludedDomains.count))),
          ("capture_interval_seconds", .number(Double(Int(interval.rounded())))),
          // Days of screens this Mac keeps (`RetentionSettings`): older captures and their text are deleted every
          // hour, and screenshots go sooner when the person keeps them for less.
          ("retention_days", .number(Double(settings.retention.effectiveTextDays))),
          ("screenshot_retention_days", .number(Double(settings.retention.effectiveScreenshotDays))),
          ("screenshots_allowed", .bool(settings.agents.isEnabled && settings.agents.includesScreenshots)),
          ("capture_control_allowed", .bool(settings.agents.isEnabled && settings.agents.allowsCaptureControl)),
        ])
      ),
      ("hint", .string(hint)),
    ]
    return Output(structured: .fields(fields), image: nil, summary: "status: \(state.kind)")
  }

  /// Where hour and day summaries stand: the digester's own state (`DigestStatusReader`), with `summarized_through`
  /// and `pending_ranges` counted for today as `periods` counts them (active hours with no row are pending too).
  /// Reads the store and the settings only: the key stays in the Keychain, so "configured" means an endpoint and a
  /// model are set and turned on.
  func digestStatus(settings: Settings, now t: Double) throws -> JSONValue {
    let analysis = settings.analysis
    let configured = analysis.enabled && AnalysisEndpoint.resolve(analysis, environment: nil, key: { "configured" }) != nil
    let status = try DigestStatusReader.status(database: database, analysis: analysis, configured: configured, now: t, tz: time.timeZone)
    let dayStart = time.startOfDay(t)
    let progress = try PeriodLedger(tools: self, from: dayStart, to: t).progress(from: dayStart, to: t)
    let lag = progress.through.map { max(0, Int(((t - $0) / 60).rounded())) }
    let spend = status.spendToday
    return .fields([
      ("state", .string(status.state)),
      ("tier", .string(status.tier.rawValue)),
      ("summarized_through", progress.through.map { .string(time.minute($0)) }),
      ("pending_ranges", .array(progress.pending.map { ["from": .string(time.minute($0.0)), "to": .string(time.minute($0.1))] })),
      ("lag_minutes", lag.map { .number(Double($0)) }),
      ("stale", .number(Double(status.stale))),
      ("failed_today", .number(Double(status.failedToday))),
      ("last_error", status.lastError.map(JSONValue.string)),
      ("model", status.model.map(JSONValue.string)),
      (
        "spend_today",
        spend.map { totals in
          .fields([
            ("calls", .number(Double(totals.calls))), ("tokens", .number(Double(totals.tokens))),
            ("cost_usd", totals.costUSD > 0 ? .number((totals.costUSD * 10_000).rounded() / 10_000) : nil),
          ])
        }
      ),
      ("digest_retention_days", ["hour": .number(Double(status.hourRetentionDays)), "day": .number(Double(status.dayRetentionDays))]),
    ])
  }

  /// The recording state, from the shared pause, the last marker after the newest screen and that screen's age.
  static func recordingState(
    latest: Capture?, marker: Marker?, pause: CapturePauseStore.State?, interval: Double, now: Double
  ) -> (kind: String, text: String) {
    guard let latest else { return ("empty", "nothing captured yet") }
    if pause != nil { return ("paused", "paused") }
    let text = captureState(latest: latest, marker: marker, now: now)
    switch marker?.kind {
    case .paused: return ("paused", text)
    case .quit, .permissionLost: return ("stopped", text)
    case .sleep, .screenLocked, .idle: return ("away", text)
    case .secureInput, .excluded: return ("blocked", text)
    default:
      // A dwell capture comes with any change on screen and a timer one every interval; three intervals (at least
      // three minutes) without either means the app is not capturing.
      let fresh = now - latest.at <= max(180, 3 * interval)
      return fresh ? ("running", "capturing") : ("stopped", text)
    }
  }

  // MARK: - pause and resume

  func pause(_ args: Arguments) throws -> Output {
    guard let pauses = host.pauses else { throw Problem("Screencap cannot be paused from here.") }
    let minutes = try args.int("minutes", default: 30, range: 1...Int(CapturePauseStore.longestAgentPause / 60))
    let t = now()
    if let current = pauses.current(at: t), !(current.by ?? "").hasPrefix(Self.agentPausePrefix) {
      // The person's own pause stays as they set it; an agent can neither shorten nor replace it.
      return Output(
        structured: ["state": "paused", "paused_until": .string(time.minute(current.until)), "minutes": .number(Double(minutes))],
        image: nil, summary: "pause: already paused by the person")
    }
    let until = t + Double(minutes) * 60
    pauses.pause(until: until, by: "\(Self.agentPausePrefix): \(host.client)")
    return Output(
      structured: ["state": "paused", "paused_until": .string(time.minute(until)), "minutes": .number(Double(minutes))],
      image: nil, summary: "paused capture for \(minutes) min")
  }

  func resume() throws -> Output {
    guard let pauses = host.pauses else { throw Problem("Screencap cannot be resumed from here.") }
    let t = now()
    guard let current = pauses.current(at: t) else {
      return Output(structured: ["state": "running"], image: nil, summary: "resume: was not paused")
    }
    guard (current.by ?? "").hasPrefix(Self.agentPausePrefix) else {
      throw Problem(
        "The person paused capture themselves until \(time.minute(current.until)); only they can resume it, from Screencap's menu-bar icon.")
    }
    pauses.resume()
    return Output(
      structured: ["state": "running", "was_paused_until": .string(time.minute(current.until))], image: nil, summary: "resumed capture")
  }
}
