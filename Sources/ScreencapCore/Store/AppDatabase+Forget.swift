import Foundation
import GRDB

/// What to forget: every capture from `start` to `end` (inclusive), on every display, optionally only those of one
/// app (`bundleID`) or one site (`host`). Duplicates of a forgotten frame go with it, wherever they fall: they show
/// the same pixels.
public struct ForgetRequest: Sendable, Equatable {
  public var start: Double
  public var end: Double
  public var bundleID: String?
  public var host: String?

  public init(start: Double, end: Double, bundleID: String? = nil, host: String? = nil) {
    self.start = start
    self.end = end
    self.bundleID = bundleID
    self.host = host
  }

  /// The last `seconds` up to `now`.
  public static func last(_ seconds: Double, now: Double = Date().timeIntervalSince1970) -> ForgetRequest {
    ForgetRequest(start: now - seconds, end: now)
  }

  /// From local midnight to `now`, optionally one app's or one site's captures only.
  public static func today(
    bundleID: String? = nil, host: String? = nil, now: Date = Date(), calendar: Calendar = .current
  ) -> ForgetRequest {
    ForgetRequest(
      start: calendar.startOfDay(for: now).timeIntervalSince1970, end: now.timeIntervalSince1970, bundleID: bundleID, host: host)
  }

  /// The WHERE clause (without `WHERE`) and its arguments that pick the request's own captures.
  var filter: (sql: String, arguments: [any DatabaseValueConvertible]) {
    var sql = "at >= ? AND at <= ?"
    var arguments: [any DatabaseValueConvertible] = [start, end]
    if let bundleID {
      sql += " AND bundleID = ?"
      arguments.append(bundleID)
    }
    if let host {
      sql += " AND urlHost = ?"
      arguments.append(host)
    }
    return (sql, arguments)
  }
}

/// What a forget removed or changed. `files` are the frames and thumbnails (paths relative to the store) the caller
/// deletes once the rows are gone; `removeFiles(in:)` does it.
public struct ForgetReport: Sendable, Equatable {
  public var captures = 0
  public var deletedActivities: [Int64] = []
  public var trimmedActivities: [Int64] = []
  public var reopenedActivity: Int64?
  public var deletedThreads: [Int64] = []
  public var files: [String] = []

  public init() {}

  /// Deletes the forgotten frames and thumbnails from disk; returns how many files went. Absolute paths (frames a
  /// replayed store points at elsewhere) are never touched, as in `Corrections.delete`.
  @discardableResult
  public func removeFiles(in location: StoreLocation) -> Int {
    var removed = 0
    for path in files where !path.hasPrefix("/") {
      if (try? FileManager.default.removeItem(at: location.url(path))) != nil { removed += 1 }
    }
    return removed
  }
}

/// One app the person used in a span, with the sites seen in it, most screens first: what the menu-bar menu offers
/// to forget or to stop capturing.
public struct RecentApp: Sendable, Hashable {
  public var bundleID: String
  public var name: String
  public var screens: Int
  public var lastSeenAt: Double
  public var hosts: [String]
}

extension AppDatabase {
  /// How many captures `request` would forget (its own, not counting duplicates elsewhere): the menu offers only
  /// what holds something.
  public func forgettableCount(_ request: ForgetRequest) throws -> Int {
    let filter = request.filter
    return try reader.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM capture WHERE \(filter.sql)", arguments: StatementArguments(filter.arguments)) ?? 0
    }
  }

  /// The apps of the focused display's captures from `start` to `end`, most screens first, each with its most-seen
  /// sites.
  public func recentApps(from start: Double, to end: Double, limit: Int = 8, hostsPerApp: Int = 3) throws -> [RecentApp] {
    try reader.read { db in
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT bundleID, MAX(appName) AS name, COUNT(*) AS n, MAX(at) AS last FROM capture
          WHERE isFocusedDisplay = 1 AND at >= ? AND at <= ? AND bundleID IS NOT NULL AND bundleID != ''
          GROUP BY bundleID ORDER BY n DESC LIMIT ?
          """, arguments: [start, end, limit])
      return try rows.map { row in
        let bundleID: String = row["bundleID"]
        let hosts = try String.fetchAll(
          db,
          sql: """
            SELECT urlHost FROM capture
            WHERE isFocusedDisplay = 1 AND at >= ? AND at <= ? AND bundleID = ? AND urlHost IS NOT NULL AND urlHost != ''
            GROUP BY urlHost ORDER BY COUNT(*) DESC LIMIT ?
            """, arguments: [start, end, bundleID, hostsPerApp])
        let name: String? = row["name"]
        return RecentApp(
          bundleID: bundleID, name: name.flatMap { $0.isEmpty ? nil : $0 } ?? bundleID, screens: row["n"], lastSeenAt: row["last"],
          hosts: hosts)
      }
    }
  }

  /// Forgets what `request` names, in one transaction: the captures on every display with their text, search rows,
  /// boundaries and decisions; their frames' queued uploads (or, once uploaded, a delete of the object); and what the
  /// understanding built on them.
  ///
  /// Understanding stays consistent the way `Corrections.delete` keeps it: an activity whose captures are all
  /// forgotten is deleted with its caption (thread cards, the decision log) and a tombstone; one that keeps some is
  /// trimmed to what is left and loses its caption and title, which may describe what was forgotten, so the engine
  /// writes them again. When the newest activity lost its tail or the activity after it, and nothing came after, it
  /// is reopened if its last capture is recent enough to be continued (`hardGap`), so new captures can join it as
  /// they would have. A thread born in the forgotten span that is left with no activity goes too, and so do the
  /// places (`thing`) seen only then, and day stories written since `start`.
  ///
  /// Returns the frame and thumbnail paths for the caller to delete after the commit (`ForgetReport.removeFiles`).
  public func forget(
    _ request: ForgetRequest, now: Double = Date().timeIntervalSince1970, hardGap: Double = UnderstandingConfig().hardGap
  ) throws -> ForgetReport {
    try writer.write { db in try Self.forget(db, request, now: now, hardGap: hardGap) }
  }

  private static func forget(_ db: Database, _ request: ForgetRequest, now: Double, hardGap: Double) throws -> ForgetReport {
    var report = ForgetReport()
    guard request.start <= request.end else { return report }
    let filter = request.filter
    var targets = try Capture.fetchAll(
      db, sql: "SELECT * FROM capture WHERE \(filter.sql) ORDER BY at", arguments: StatementArguments(filter.arguments))
    guard !targets.isEmpty else {
      // Nothing captured is left there, but summaries of it may be: they go before returning (plan §12.3).
      try forgetDigests(db, request, now: now)
      return report
    }
    var ids = Set(targets.map(\.id))
    for chunk in Array(ids).chunked(500) {
      let duplicates = try Capture.fetchAll(
        db, sql: "SELECT * FROM capture WHERE duplicateOf IN (\(databaseQuestionMarks(count: chunk.count)))",
        arguments: StatementArguments(chunk))
      for duplicate in duplicates where !ids.contains(duplicate.id) {
        ids.insert(duplicate.id)
        targets.append(duplicate)
      }
    }
    let lowest = targets.map(\.at).min()!
    let highest = targets.map(\.at).max()!

    // Activities touched: any whose span holds a forgotten focused capture. Their captures are read before the rows go.
    let touched = try Activity.fetchAll(
      db, sql: "SELECT * FROM activity WHERE endAt >= ? AND startAt <= ? ORDER BY startAt", arguments: [lowest, highest])
    var plans: [(activity: Activity, remaining: [(id: String, at: Double)], lastAt: Double)] = []
    for activity in touched {
      let firstAt = try Double.fetchOne(db, sql: "SELECT at FROM capture WHERE id = ?", arguments: [activity.firstCaptureID]) ?? activity.startAt
      let lastAt = try Double.fetchOne(db, sql: "SELECT at FROM capture WHERE id = ?", arguments: [activity.lastCaptureID]) ?? activity.endAt
      let own = try Row.fetchAll(
        db, sql: "SELECT id, at FROM capture WHERE isFocusedDisplay = 1 AND at >= ? AND at <= ? ORDER BY at",
        arguments: [firstAt, lastAt]
      ).map { (id: $0["id"] as String, at: $0["at"] as Double) }
      guard own.contains(where: { ids.contains($0.id) }) else { continue }
      plans.append((activity, own.filter { !ids.contains($0.id) }, lastAt))
    }

    // The captures, as `Corrections.delete` removes them.
    try db.execute(sql: "INSERT INTO captureSearch(captureSearch, rank) VALUES('secure-delete', 1)")
    for target in targets {
      if let path = target.framePath, !path.hasPrefix("/") {
        let key = BackupKeys.frame(capture: target)
        // An upload still waiting never happens; one already made is deleted from the bucket.
        try db.execute(
          sql: "DELETE FROM backupOutbox WHERE objectKey = ? AND kind = ? AND state != 'done'",
          arguments: [key, BackupJobKind.frame.rawValue])
        if db.changesCount == 0 {
          try enqueueBackup(db, .delete, objectKey: key, localPath: nil, at: now)
        }
      }
      try addTombstone(db, kind: "capture", id: target.id, at: now)
      try db.execute(sql: "DELETE FROM captureSearch WHERE rowid = (SELECT rowid FROM capture WHERE id = ?)", arguments: [target.id])
      try db.execute(sql: "DELETE FROM decision WHERE kind IN ('boundary', 'join') AND subject = ?", arguments: [target.id])
      try db.execute(sql: "DELETE FROM capture WHERE id = ?", arguments: [target.id])
      report.files.append(contentsOf: [target.framePath, target.thumbPath].compactMap { $0 })
    }
    report.captures = targets.count

    // Summaries: every hour holding a forgotten frame (duplicates included, wherever they fall), and the days
    // holding those hours. For one app or site, only the hours that had it, since the targets are only its frames.
    try deleteDigests(db, ids: try digestIDs(db, containing: targets.map(\.at)), now: now)
    try bumpDigestEpoch(db)

    // Activities.
    var removedCaptions: [String] = []
    var threadLosses: [Int64: Int] = [:]
    var affectedThreads = Set<Int64>()
    for plan in plans {
      var activity = plan.activity
      guard let id = activity.id else { continue }
      if let caption = activity.caption, !caption.isEmpty { removedCaptions.append(caption) }
      if let thread = activity.threadID { affectedThreads.insert(thread) }
      guard let first = plan.remaining.first, let last = plan.remaining.last else {
        if let thread = activity.threadID { threadLosses[thread, default: 0] += 1 }
        try db.execute(sql: "DELETE FROM decision WHERE subject = ?", arguments: ["activity:\(id)"])
        try db.execute(sql: "DELETE FROM activity WHERE id = ?", arguments: [id])
        try addTombstone(db, kind: "activity", id: String(id), at: now)
        report.deletedActivities.append(id)
        continue
      }
      if activity.firstCaptureID != first.id {
        activity.firstCaptureID = first.id
        activity.startAt = first.at
      }
      if activity.lastCaptureID != last.id {
        activity.lastCaptureID = last.id
        // The same share past its last capture as before: the cadence while open, up to the next activity once closed.
        activity.endAt = last.at + max(0, activity.endAt - plan.lastAt)
      }
      activity.captureCount = plan.remaining.count
      activity.caption = nil
      activity.title = nil
      try activity.update(db)
      try db.execute(sql: "DELETE FROM decision WHERE kind IN ('caption', 'title') AND subject = ?", arguments: ["activity:\(id)"])
      report.trimmedActivities.append(id)
    }

    // The newest activity, if it lost its tail or what followed it, may be continued by what is captured next.
    let changed = !plans.isEmpty
    if changed, var tail = try Activity.fetchOne(db, sql: "SELECT * FROM activity ORDER BY startAt DESC LIMIT 1"), !tail.isOpen,
      let tailID = tail.id, lostItsSuccessorOrTail(tail: tail, plans: plans, deleted: report.deletedActivities),
      let lastAt = try Double.fetchOne(db, sql: "SELECT at FROM capture WHERE id = ?", arguments: [tail.lastCaptureID]),
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM capture WHERE isFocusedDisplay = 1 AND at > ?", arguments: [lastAt]) == 0,
      now - lastAt <= hardGap,
      try Int.fetchOne(
        db, sql: "SELECT COUNT(*) FROM marker WHERE at > ? AND at <= ? AND kind IN (\(databaseQuestionMarks(count: breakKinds.count)))",
        arguments: StatementArguments([lastAt, now] + breakKinds)) == 0
    {
      if let caption = tail.caption, !caption.isEmpty { removedCaptions.append(caption) }
      tail.isOpen = true
      tail.caption = nil
      tail.title = nil
      try tail.update(db)
      try db.execute(sql: "DELETE FROM decision WHERE kind IN ('caption', 'title') AND subject = ?", arguments: ["activity:\(tailID)"])
      report.reopenedActivity = tailID
    }

    // Thread cards: no forgotten caption stays in them, and counts and last-seen times follow what is left.
    if changed {
      let captions = Set(removedCaptions)
      for var thread in try ActivityThread.fetchAll(db) {
        guard let threadID = thread.id else { continue }
        let before = thread
        if !captions.isEmpty {
          thread.captions.removeAll { captions.contains($0) }
          thread.includes.removeAll { captions.contains($0) }
          thread.excludes.removeAll { captions.contains($0) }
        }
        if let lost = threadLosses[threadID] { thread.activityCount = max(0, thread.activityCount - lost) }
        if affectedThreads.contains(threadID),
          let latest = try Double.fetchOne(db, sql: "SELECT MAX(endAt) FROM activity WHERE threadID = ?", arguments: [threadID])
        {
          thread.lastSeenAt = latest
        }
        if thread != before { try thread.update(db) }
      }
      // A thread that began in the forgotten span and has nothing left was made from it: its name and card go too.
      for threadID in affectedThreads.sorted() {
        let remaining = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM activity WHERE threadID = ?", arguments: [threadID]) ?? 0
        let absorbed = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM thread WHERE mergedInto = ?", arguments: [threadID]) ?? 0
        guard remaining == 0, absorbed == 0,
          let createdAt = try Double.fetchOne(db, sql: "SELECT createdAt FROM thread WHERE id = ?", arguments: [threadID]),
          createdAt >= request.start
        else { continue }
        try db.execute(sql: "DELETE FROM decision WHERE subject = ?", arguments: ["thread:\(threadID)"])
        try db.execute(sql: "DELETE FROM thread WHERE id = ?", arguments: [threadID])
        report.deletedThreads.append(threadID)
      }
    }

    // Places seen only in the forgotten span, and day stories that may retell it (written again on demand).
    var thingSQL = "DELETE FROM thing WHERE firstSeenAt >= ? AND lastSeenAt <= ?"
    var thingArguments: [any DatabaseValueConvertible] = [request.start, request.end]
    if let bundleID = request.bundleID {
      thingSQL += " AND bundleID = ?"
      thingArguments.append(bundleID)
    }
    if request.host == nil { try db.execute(sql: thingSQL, arguments: StatementArguments(thingArguments)) }
    try db.execute(sql: "DELETE FROM decision WHERE kind = 'day-story' AND createdAt >= ?", arguments: [request.start])

    var correction = Correction(
      kind: .delete,
      payload: "forget \(report.captures) captures from \(Int(request.start)) to \(Int(request.end))"
        + (request.bundleID.map { " of \($0)" } ?? "") + (request.host.map { " on \($0)" } ?? ""),
      at: now)
    try correction.insert(db)

    // The backup: changed days' row files again, the tombstone list, and a fresh snapshot without the rows.
    var days = Set(targets.map { BackupKeys.day($0.at) })
    for plan in plans { days.insert(BackupKeys.day(plan.activity.startAt)) }
    for day in days { try enqueueBackup(db, .rows, objectKey: BackupKeys.rows(day: day), localPath: nil, at: now) }
    try enqueueBackup(db, .tombstones, objectKey: BackupKeys.tombstones, localPath: nil, at: now)
    try enqueueBackup(db, .snapshot, objectKey: BackupKeys.snapshot(week: BackupKeys.week(now)), localPath: nil, at: now)
    return report
  }

  /// A forget that found no captures still removes the summaries written about the span: all that overlap it, or
  /// for one app or site only the hours whose facts name it, with the days holding them. The epoch moves on either
  /// way, so a call claimed before cannot write back what was asked to be forgotten.
  private static func forgetDigests(_ db: Database, _ request: ForgetRequest, now: Double) throws {
    let ids =
      request.bundleID == nil && request.host == nil
      ? try digestIDs(db, overlapping: request.start, request.end)
      : try digestIDs(db, from: request.start, to: request.end, bundleID: request.bundleID, host: request.host)
    try deleteDigests(db, ids: ids, now: now)
    try bumpDigestEpoch(db)
  }

  private static let breakKinds: [String] = MarkerKind.allCases.filter(\.breaksActivity).map(\.rawValue)

  /// Whether the newest activity's end is what was forgotten: its last captures, or an activity after it.
  private static func lostItsSuccessorOrTail(
    tail: Activity, plans: [(activity: Activity, remaining: [(id: String, at: Double)], lastAt: Double)], deleted: [Int64]
  ) -> Bool {
    for plan in plans {
      if plan.activity.id == tail.id, plan.activity.lastCaptureID != tail.lastCaptureID { return true }
      if let id = plan.activity.id, deleted.contains(id), plan.activity.startAt > tail.startAt { return true }
    }
    return false
  }

  /// Puts right any activity whose first or last capture no longer exists, as when a pass that read it before a
  /// forget wrote it back after: it is trimmed to the focused captures left in its span, or deleted when none are.
  /// The engine continues from the newest activity's last capture, so a dangling one would stall it. Returns how many
  /// activities changed.
  @discardableResult
  public func repairDanglingActivities(now: Double = Date().timeIntervalSince1970) throws -> Int {
    try writer.write { db in
      let dangling = try Activity.fetchAll(
        db,
        sql: """
          SELECT * FROM activity a
          WHERE NOT EXISTS (SELECT 1 FROM capture c WHERE c.id = a.firstCaptureID)
             OR NOT EXISTS (SELECT 1 FROM capture c WHERE c.id = a.lastCaptureID)
          """)
      for var activity in dangling {
        guard let id = activity.id else { continue }
        let own = try Row.fetchAll(
          db, sql: "SELECT id, at FROM capture WHERE isFocusedDisplay = 1 AND at >= ? AND at < ? ORDER BY at",
          arguments: [activity.startAt, activity.endAt])
        guard let first = own.first, let last = own.last else {
          try db.execute(sql: "DELETE FROM decision WHERE subject = ?", arguments: ["activity:\(id)"])
          try db.execute(sql: "DELETE FROM activity WHERE id = ?", arguments: [id])
          try db.execute(sql: "UPDATE thread SET activityCount = MAX(0, activityCount - 1) WHERE id = ?", arguments: [activity.threadID])
          try Self.addTombstone(db, kind: "activity", id: String(id), at: now)
          continue
        }
        activity.firstCaptureID = first["id"]
        activity.startAt = first["at"]
        activity.lastCaptureID = last["id"]
        activity.captureCount = own.count
        activity.caption = nil
        activity.title = nil
        try activity.update(db)
        try db.execute(sql: "DELETE FROM decision WHERE kind IN ('caption', 'title') AND subject = ?", arguments: ["activity:\(id)"])
      }
      return dangling.count
    }
  }
}
