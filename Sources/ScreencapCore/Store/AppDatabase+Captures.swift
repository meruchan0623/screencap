import Foundation
import GRDB

extension AppDatabase {
  /// Writes a capture and its search row. The search body is filled when OCR arrives, and at once with the focused
  /// window's accessibility text when there is some (`ax`), which is stored with its secrets masked.
  public func insert(_ capture: Capture, ax: AXCapture? = nil) throws {
    let axLines = Self.scrubbed(ax?.lines ?? [])
    try writer.write { db in
      try capture.insert(db)
      try db.execute(
        sql: "INSERT INTO captureSearch (rowid, captureID, title, host, body) VALUES ((SELECT rowid FROM capture WHERE id = ?), ?, ?, ?, ?)",
        arguments: [
          capture.id, capture.id, SearchText.indexed(capture.context.windowTitle ?? ""),
          SearchText.indexed(capture.context.urlHost ?? ""), SearchText.indexed(CaptureText.searchBody(ocr: [], ax: axLines)),
        ])
      if !axLines.isEmpty {
        try db.execute(
          sql: "INSERT INTO captureText (captureID, lines, ocrMS, axText) VALUES (?, '[]', 0, ?)",
          arguments: [capture.id, axLines.joined(separator: "\n")])
      }
    }
  }

  /// Lines with secrets masked (`SecretScrubber`), each on one line.
  static func scrubbed(_ lines: [String]) -> [String] {
    lines.map { SecretScrubber.scrub($0.replacingOccurrences(of: "\n", with: " ")).text }.filter { !$0.isEmpty }
  }

  public func insert(_ marker: Marker) throws {
    var marker = marker
    try writer.write { db in try marker.insert(db) }
  }

  public func capture(id: String) throws -> Capture? {
    try reader.read { db in try Capture.fetchOne(db, key: id) }
  }

  public func captures(ids: [String]) throws -> [Capture] {
    try reader.read { db in try Capture.fetchAll(db, keys: ids) }.sorted { $0.at < $1.at }
  }

  /// Kept frames still waiting for OCR, oldest first.
  public func capturesAwaitingOCR(limit: Int) throws -> [Capture] {
    try reader.read { db in
      try Capture.fetchAll(
        db,
        sql: "SELECT * FROM capture WHERE ocrState = ? AND framePath IS NOT NULL ORDER BY at LIMIT ?",
        arguments: [OCRState.pending.rawValue, limit])
    }
  }

  /// Stores a frame's text with secrets masked (`SecretScrubber`), for search, prompts and agents alike.
  public func saveOCR(captureID: String, lines: [OCRLine], milliseconds: Int) throws {
    let lines = lines.map { line in
      var line = line
      line.text = SecretScrubber.scrub(line.text).text
      return line
    }
    let json = String(decoding: try JSONEncoder().encode(lines), as: UTF8.self)
    try writer.write { db in
      // The accessibility text stored with the capture stays; OCR fills in `lines` beside it.
      let ax = try Self.axLines(db, ownCaptureID: captureID)
      let body = SearchText.indexed(CaptureText.searchBody(ocr: lines, ax: ax))
      try db.execute(
        sql: """
          INSERT INTO captureText (captureID, lines, ocrMS) VALUES (?, ?, ?)
          ON CONFLICT(captureID) DO UPDATE SET lines = excluded.lines, ocrMS = excluded.ocrMS
          """,
        arguments: [captureID, json, milliseconds])
      try db.execute(
        sql: "UPDATE capture SET ocrState = ? WHERE id = ?", arguments: [OCRState.done.rawValue, captureID])
      try db.execute(
        sql: "UPDATE captureSearch SET body = ? WHERE rowid = (SELECT rowid FROM capture WHERE id = ?)",
        arguments: [body, captureID])
    }
  }

  /// Masks secrets in what builds before `SecretScrubber` stored: screen text and its search copy, window titles
  /// and page paths. Runs once per store, in batches; returns how many captures changed.
  @discardableResult
  public func scrubStoredSecrets() throws -> Int {
    // "2": the pass again once labelled values (`password: …`, `密码：…`) were masked too.
    guard try meta("secrets.scrubbed") != Self.secretScrubVersion else { return 0 }
    var changed = 0
    var after: Int64 = 0
    while true {
      let rows = try reader.read { db in
        try Row.fetchAll(db, sql: "SELECT rowid, captureID, lines, axText FROM captureText WHERE rowid > ? ORDER BY rowid LIMIT 500", arguments: [after])
      }
      guard let last = rows.last else { break }
      after = last["rowid"]
      for row in rows {
        let id: String = row["captureID"]
        let json: String = row["lines"]
        guard var lines = try? JSONDecoder().decode([OCRLine].self, from: Data(json.utf8)) else { continue }
        var found = false
        for index in lines.indices {
          let result = SecretScrubber.scrub(lines[index].text)
          if result.found {
            lines[index].text = result.text
            found = true
          }
        }
        let storedAX = (row["axText"] as String?).map(Self.splitAX) ?? []
        let ax = storedAX.map { SecretScrubber.scrub($0).text }
        if ax != storedAX { found = true }
        guard found else { continue }
        let scrubbed = String(decoding: try JSONEncoder().encode(lines), as: UTF8.self)
        try writer.write { db in
          try db.execute(
            sql: "UPDATE captureText SET lines = ?, axText = ? WHERE captureID = ?",
            arguments: [scrubbed, ax.isEmpty ? nil : ax.joined(separator: "\n"), id])
          try db.execute(
            sql: "UPDATE captureSearch SET body = ? WHERE rowid = (SELECT rowid FROM capture WHERE id = ?)",
            arguments: [SearchText.indexed(CaptureText.searchBody(ocr: lines, ax: ax)), id])
        }
        changed += 1
      }
    }
    let contexts = try reader.read { db in
      try Row.fetchAll(db, sql: "SELECT id, windowTitle, urlPath FROM capture WHERE windowTitle IS NOT NULL OR urlPath IS NOT NULL")
    }
    for row in contexts {
      let title: String? = row["windowTitle"]
      let path: String? = row["urlPath"]
      let scrubbedTitle = title.map { SecretScrubber.scrub($0) }
      let scrubbedPath = path.map { SecretScrubber.scrub($0) }
      guard scrubbedTitle?.found == true || scrubbedPath?.found == true else { continue }
      let id: String = row["id"]
      try writer.write { db in
        try db.execute(
          sql: "UPDATE capture SET windowTitle = ?, urlPath = ? WHERE id = ?", arguments: [scrubbedTitle?.text, scrubbedPath?.text, id])
        try db.execute(
          sql: "UPDATE captureSearch SET title = ? WHERE rowid = (SELECT rowid FROM capture WHERE id = ?)",
          arguments: [SearchText.indexed(scrubbedTitle?.text ?? ""), id])
      }
      changed += 1
    }
    try setMeta("secrets.scrubbed", Self.secretScrubVersion)
    return changed
  }

  static let secretScrubVersion = "2"

  public func markOCRFailed(captureID: String) throws {
    try writer.write { db in
      try db.execute(
        sql: "UPDATE capture SET ocrState = ? WHERE id = ?", arguments: [OCRState.failed.rawValue, captureID])
    }
  }

  /// Puts one failed capture back in the OCR queue (the viewer's Retry). Only a capture whose frame is still stored
  /// can be read again; returns whether it was queued.
  @discardableResult
  public func retryOCR(captureID: String) throws -> Bool {
    try writer.write { db in
      try db.execute(
        sql: "UPDATE capture SET ocrState = ? WHERE id = ? AND ocrState = ? AND framePath IS NOT NULL",
        arguments: [OCRState.pending.rawValue, captureID, OCRState.failed.rawValue])
      return db.changesCount > 0
    }
  }

  /// At launch: failed captures whose frame is still stored, and that failed since the last launch's pass, go back
  /// in the queue once. `ocr.requeuedThrough` remembers how far the passes have reached, so a frame that fails again
  /// is not retried at every launch. Returns how many were queued.
  @discardableResult
  public func requeueFailedOCR(now: Double = Date().timeIntervalSince1970) throws -> Int {
    try writer.write { db in
      let through = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'ocr.requeuedThrough'")
        .flatMap(Double.init) ?? -Double.greatestFiniteMagnitude
      try db.execute(
        sql: "UPDATE capture SET ocrState = ? WHERE ocrState = ? AND framePath IS NOT NULL AND at > ? AND at <= ?",
        arguments: [OCRState.pending.rawValue, OCRState.failed.rawValue, through, now])
      let count = db.changesCount
      try db.execute(
        sql: "INSERT OR REPLACE INTO meta (key, value) VALUES ('ocr.requeuedThrough', ?)", arguments: [String(now)])
      return count
    }
  }

  /// At launch: text-only captures still waiting for text lost their in-memory picture when the app quit, so
  /// nothing can read them any more. They are marked failed rather than left pending for ever.
  @discardableResult
  public func failStrandedOCR() throws -> Int {
    try writer.write { db in
      try db.execute(
        sql: "UPDATE capture SET ocrState = ? WHERE ocrState = ? AND framePath IS NULL",
        arguments: [OCRState.failed.rawValue, OCRState.pending.rawValue])
      return db.changesCount
    }
  }

  /// The capture whose text stands for `captureID`: itself, or the frame it duplicates.
  public func ocrSource(captureID: String) throws -> Capture? {
    try reader.read { db in
      guard let capture = try Capture.fetchOne(db, key: captureID) else { return nil }
      guard let original = capture.duplicateOf else { return capture }
      return try Capture.fetchOne(db, key: original) ?? capture
    }
  }

  /// The latest capture on the same display, up to `window` seconds before `at`, whose text was read: what a capture
  /// whose own reading was skipped (the screen had barely changed) most likely showed.
  public func lastReadCapture(displayID: UInt32, atOrBefore at: Double, within window: Double = 900) throws -> Capture? {
    try reader.read { db in
      try Capture.fetchOne(
        db,
        sql: """
          SELECT * FROM capture WHERE displayID = ? AND at <= ? AND at >= ? AND ocrState = ?
          ORDER BY at DESC LIMIT 1
          """,
        arguments: [Int64(displayID), at, at - window, OCRState.done.rawValue])
    }
  }

  /// The read capture nearest `capture` in time that showed the same window (same app and title), within `window`
  /// seconds either side: what a capture whose own text was lost most likely showed.
  public func nearestReadCapture(sameWindowAs capture: Capture, within window: Double = 900) throws -> Capture? {
    try reader.read { db in
      try Capture.fetchOne(
        db,
        sql: """
          SELECT * FROM capture
          WHERE id != ? AND ocrState = ? AND bundleID IS ? AND windowTitle IS ? AND at BETWEEN ? AND ?
          ORDER BY abs(at - ?) LIMIT 1
          """,
        arguments: [
          capture.id, OCRState.done.rawValue, capture.context.bundleID, capture.context.windowTitle,
          capture.at - window, capture.at + window, capture.at,
        ])
    }
  }

  /// OCR lines of a capture, following a duplicate to the frame it repeats.
  public func ocrLines(captureID: String) throws -> [OCRLine] {
    try reader.read { db in try Self.ocrLines(db, captureID: captureID) }
  }

  /// The focused window's accessibility text stored with a capture (`AXText`), following a duplicate to the frame
  /// it repeats; empty when the app exposed none or Screencap could not read it.
  public func axLines(captureID: String) throws -> [String] {
    try reader.read { db in try Self.axLines(db, captureID: captureID) }
  }

  /// A capture's text from both sources, for `CaptureText.merged` and its kin.
  public func screenText(captureID: String) throws -> (ocr: [OCRLine], ax: [String]) {
    try reader.read { db in (try Self.ocrLines(db, captureID: captureID), try Self.axLines(db, captureID: captureID)) }
  }

  static func axLines(_ db: Database, captureID: String) throws -> [String] {
    let source =
      try String.fetchOne(db, sql: "SELECT COALESCE(duplicateOf, id) FROM capture WHERE id = ?", arguments: [captureID])
      ?? captureID
    return try axLines(db, ownCaptureID: source)
  }

  static func axLines(_ db: Database, ownCaptureID: String) throws -> [String] {
    try String.fetchOne(db, sql: "SELECT axText FROM captureText WHERE captureID = ?", arguments: [ownCaptureID])
      .map(splitAX) ?? []
  }

  static func splitAX(_ text: String) -> [String] {
    text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
  }

  static func ocrLines(_ db: Database, captureID: String) throws -> [OCRLine] {
    let source =
      try String.fetchOne(db, sql: "SELECT COALESCE(duplicateOf, id) FROM capture WHERE id = ?", arguments: [captureID])
      ?? captureID
    guard let json = try String.fetchOne(db, sql: "SELECT lines FROM captureText WHERE captureID = ?", arguments: [source])
    else { return [] }
    return (try? JSONDecoder().decode([OCRLine].self, from: Data(json.utf8))) ?? []
  }

  /// The most recent kept frame on a display, used to recognise duplicates after a restart.
  public func lastKeptCapture(displayID: UInt32) throws -> Capture? {
    try reader.read { db in
      try Capture.fetchOne(
        db,
        sql: "SELECT * FROM capture WHERE displayID = ? AND duplicateOf IS NULL ORDER BY at DESC LIMIT 1",
        arguments: [Int64(displayID)])
    }
  }

  public func markers(from start: Double, to end: Double) throws -> [Marker] {
    try reader.read { db in
      try Marker.fetchAll(
        db, sql: "SELECT * FROM marker WHERE at > ? AND at <= ? ORDER BY at", arguments: [start, end])
    }
  }

  public func latestMarker(before at: Double) throws -> Marker? {
    try reader.read { db in
      try Marker.fetchOne(db, sql: "SELECT * FROM marker WHERE at <= ? ORDER BY at DESC LIMIT 1", arguments: [at])
    }
  }

  // MARK: Captures kept out

  /// Counts one capture refused for `reason` on the local day of `at`. Reasons that are absence (idle, locked) are
  /// not counted (`BlockReason.isCounted`).
  public func countBlockedCapture(_ reason: CaptureGate.BlockReason, at: Double, timeZone: TimeZone = .current) throws {
    guard reason.isCounted else { return }
    let day = TimeFormatter(timeZone: timeZone).day(at)
    try writer.write { db in
      try db.execute(
        sql: """
          INSERT INTO blockedCapture (day, reason, count, lastAt) VALUES (?, ?, 1, ?)
          ON CONFLICT(day, reason) DO UPDATE SET count = count + 1, lastAt = MAX(lastAt, excluded.lastAt)
          """,
        arguments: [day, reason.rawValue, at])
    }
  }

  /// Captures refused on `day` (`YYYY-MM-DD`, local), by reason, most first; with when the last one was refused.
  public func blockedCaptures(day: String) throws -> [(reason: CaptureGate.BlockReason, count: Int, lastAt: Double)] {
    try reader.read { db in
      // A store opened read-only from a build that predates the table has none.
      guard try db.tableExists("blockedCapture") else { return [] }
      return try Row.fetchAll(
        db, sql: "SELECT reason, count, lastAt FROM blockedCapture WHERE day = ? ORDER BY count DESC, reason", arguments: [day]
      ).compactMap { row in
        guard let reason = CaptureGate.BlockReason(rawValue: row["reason"]) else { return nil }
        return (reason, row["count"], row["lastAt"])
      }
    }
  }

  /// Drops counts of days before `day`, so the table holds weeks, not years.
  public func pruneBlockedCaptures(before day: String) throws {
    try writer.write { db in try db.execute(sql: "DELETE FROM blockedCapture WHERE day < ?", arguments: [day]) }
  }

  public func meta(_ key: String) throws -> String? {
    try reader.read { db in try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [key]) }
  }

  public func setMeta(_ key: String, _ value: String) throws {
    try writer.write { db in
      try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arguments: [key, value])
    }
  }

  /// Removes captures recorded before `cutoffTimestamp` along with their FTS rows and cascaded children.
  /// Returns deleted frame/thumb relative paths so callers can remove the backing files after commit.
  public func pruneCaptures(
    before cutoffTimestamp: Double,
    batchSize: Int = 500
  ) throws -> [(id: String, framePath: String?, thumbPath: String?)] {
    let rows = try reader.read { db in
      try Row.fetchAll(
        db,
        sql: "SELECT id, framePath, thumbPath FROM capture WHERE at < ? ORDER BY at ASC",
        arguments: [cutoffTimestamp])
    }
    guard !rows.isEmpty else { return [] }
    let targets: [(id: String, framePath: String?, thumbPath: String?)] = rows.map {
      ($0["id"], $0["framePath"], $0["thumbPath"])
    }
    for start in stride(from: 0, to: targets.count, by: max(1, batchSize)) {
      let end = min(start + max(1, batchSize), targets.count)
      let batch = targets[start..<end]
      try writer.write { db in
        for item in batch {
          // By rowid (the capture's): `captureID` is an unindexed FTS column, and matching it scans the whole table.
          try db.execute(
            sql: "DELETE FROM captureSearch WHERE rowid = (SELECT rowid FROM capture WHERE id = ?)", arguments: [item.id])
          try db.execute(sql: "DELETE FROM capture WHERE id = ?", arguments: [item.id])
        }
      }
    }
    return targets
  }

  /// Takes the screenshots away from captures recorded before `cutoffTimestamp`: their frame and thumbnail paths go
  /// NULL while the rows, screen text and search entries stay, so search still finds those moments. Kept back:
  /// a frame still waiting for its text (it would be lost unread), and a frame that a capture at or after the cutoff
  /// repeats (`duplicateOf`), since a duplicate has no file of its own and shows its original's.
  /// Returns the relative paths that were cleared so the caller can remove the files after commit.
  public func pruneFrames(
    before cutoffTimestamp: Double,
    batchSize: Int = 500
  ) throws -> [(id: String, framePath: String?, thumbPath: String?)] {
    let candidates = try reader.read { db in
      try String.fetchAll(
        db,
        sql: """
          SELECT id FROM capture
          WHERE at < ? AND (framePath IS NOT NULL OR thumbPath IS NOT NULL) AND ocrState != ?
          ORDER BY at ASC
          """,
        arguments: [cutoffTimestamp, OCRState.pending.rawValue])
    }
    guard !candidates.isEmpty else { return [] }
    var cleared: [(id: String, framePath: String?, thumbPath: String?)] = []
    for start in stride(from: 0, to: candidates.count, by: max(1, batchSize)) {
      let batch = candidates[start..<min(start + max(1, batchSize), candidates.count)]
      cleared += try writer.write { db -> [(id: String, framePath: String?, thumbPath: String?)] in
        // Read again inside the write: a capture may have gone back in the OCR queue, or gained a duplicate, since.
        let shown = try Set(
          String.fetchAll(
            db, sql: "SELECT DISTINCT duplicateOf FROM capture WHERE duplicateOf IS NOT NULL AND at >= ?",
            arguments: [cutoffTimestamp]))
        var done: [(id: String, framePath: String?, thumbPath: String?)] = []
        for id in batch where !shown.contains(id) {
          guard
            let row = try Row.fetchOne(
              db,
              sql: """
                SELECT framePath, thumbPath FROM capture
                WHERE id = ? AND at < ? AND (framePath IS NOT NULL OR thumbPath IS NOT NULL) AND ocrState != ?
                """,
              arguments: [id, cutoffTimestamp, OCRState.pending.rawValue])
          else { continue }
          try db.execute(sql: "UPDATE capture SET framePath = NULL, thumbPath = NULL WHERE id = ?", arguments: [id])
          done.append((id, row["framePath"], row["thumbPath"]))
        }
        return done
      }
    }
    return cleared
  }
}

/// One search result: a capture and its rank (lower is better, bm25).
public struct SearchHit: Sendable, Hashable {
  public var captureID: String
  public var rank: Double
}

extension AppDatabase {
  /// Full-text search over window titles, hosts and screen text: every word must match, a Latin word as a prefix
  /// and CJK text anywhere (`SearchText.pattern`).
  public func search(_ query: String, limit: Int = 200) throws -> [SearchHit] {
    guard let pattern = SearchText.pattern(query) else { return [] }
    return try reader.read { db in
      try Row.fetchAll(
        db,
        sql: """
          SELECT captureID, bm25(captureSearch, 0, 4.0, 2.0, 1.0) AS rank FROM captureSearch
          WHERE captureSearch MATCH ? ORDER BY rank LIMIT ?
          """,
        arguments: [pattern, limit]
      ).map { SearchHit(captureID: $0["captureID"], rank: $0["rank"]) }
    }
  }
}
