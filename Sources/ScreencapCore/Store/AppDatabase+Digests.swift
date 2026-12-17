import Foundation
import GRDB

// MARK: - Types

/// Where a period digest stands (plan §11.2). `reason` on the row says why, for `local` especially.
public enum DigestState: String, Codable, Sendable {
  case pending, running, done, local, failed, deferred, stale
}

/// One row of `periodDigest`: an hour or a local day, its summary (written by the model or by the local template),
/// the local facts it was built from, and what the call cost.
///
/// The row's id never changes once inserted: the search index (`digestSearch`) uses it as its rowid, the lease
/// guards writes by it, and backup tombstones name it. New rows go in with `ON CONFLICT(level,startAt) DO UPDATE`,
/// rewrites with `UPDATE … WHERE id = ? AND claimToken = ?`; never `INSERT OR REPLACE` or delete-then-insert.
public struct PeriodDigestRow: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
  public static let databaseTableName = "periodDigest"

  public var id: Int64?
  public var level: DigestLevel
  public var startAt: Double
  public var endAt: Double
  /// The local day, `YYYY-MM-DD`, in `tzID`.
  public var day: String
  public var tzID: String
  public var tzOffset: Int
  public var tier: DigestTier
  public var state: DigestState
  public var reason: String
  public var partial: Bool
  public var promptVersion: Int
  public var inputDigest: String
  /// The digest epoch (`digestEpoch`) when the row was inserted or last claimed.
  public var epoch: Int
  public var claimToken: String?
  public var leaseUntil: Double?
  public var title: String?
  public var summary: String?
  /// The validated JSON body, as text.
  public var body: String?
  /// Local facts as JSON; top-level `bundleIDs`, `hosts` and `captureIDs` are read by Forget.
  public var facts: String
  public var usedImages: Int
  public var endpointID: String
  public var model: String
  /// Uncached input tokens; cache reads and writes are counted apart.
  public var inputTokens: Int?
  public var cacheReadTokens: Int?
  public var cacheWriteTokens: Int?
  public var outputTokens: Int?
  public var reasoningTokens: Int?
  public var costUSD: Double?
  public var latencyMS: Int?
  public var attempts: Int
  public var lastError: String?
  public var createdAt: Double

  public init(
    id: Int64? = nil, level: DigestLevel, startAt: Double, endAt: Double, day: String, tzID: String, tzOffset: Int,
    tier: DigestTier, state: DigestState, reason: String = "", partial: Bool = false, promptVersion: Int, inputDigest: String,
    epoch: Int, claimToken: String? = nil, leaseUntil: Double? = nil, title: String? = nil, summary: String? = nil,
    body: String? = nil, facts: String, usedImages: Int = 0, endpointID: String = "", model: String = "",
    inputTokens: Int? = nil, cacheReadTokens: Int? = nil, cacheWriteTokens: Int? = nil, outputTokens: Int? = nil,
    reasoningTokens: Int? = nil, costUSD: Double? = nil, latencyMS: Int? = nil, attempts: Int = 0, lastError: String? = nil,
    createdAt: Double
  ) {
    self.id = id
    self.level = level
    self.startAt = startAt
    self.endAt = endAt
    self.day = day
    self.tzID = tzID
    self.tzOffset = tzOffset
    self.tier = tier
    self.state = state
    self.reason = reason
    self.partial = partial
    self.promptVersion = promptVersion
    self.inputDigest = inputDigest
    self.epoch = epoch
    self.claimToken = claimToken
    self.leaseUntil = leaseUntil
    self.title = title
    self.summary = summary
    self.body = body
    self.facts = facts
    self.usedImages = usedImages
    self.endpointID = endpointID
    self.model = model
    self.inputTokens = inputTokens
    self.cacheReadTokens = cacheReadTokens
    self.cacheWriteTokens = cacheWriteTokens
    self.outputTokens = outputTokens
    self.reasoningTokens = reasoningTokens
    self.costUSD = costUSD
    self.latencyMS = latencyMS
    self.attempts = attempts
    self.lastError = lastError
    self.createdAt = createdAt
  }
}

/// What a finished call (or the local template) writes onto a claimed row.
public struct DigestWrite: Sendable {
  public var state: DigestState
  public var reason: String
  public var partial: Bool
  public var tier: DigestTier
  public var promptVersion: Int
  public var inputDigest: String
  public var title: String?
  public var summary: String?
  public var body: String?
  public var facts: String
  public var usedImages: Int
  public var endpointID: String
  public var model: String
  public var usage: LLMUsage?
  public var costUSD: Double?
  public var latencyMS: Int?
  public var lastError: String?

  public init(
    state: DigestState, reason: String = "", partial: Bool = false, tier: DigestTier, promptVersion: Int, inputDigest: String,
    title: String?, summary: String?, body: String?, facts: String, usedImages: Int = 0, endpointID: String = "",
    model: String = "", usage: LLMUsage? = nil, costUSD: Double? = nil, latencyMS: Int? = nil, lastError: String? = nil
  ) {
    self.state = state
    self.reason = reason
    self.partial = partial
    self.tier = tier
    self.promptVersion = promptVersion
    self.inputDigest = inputDigest
    self.title = title
    self.summary = summary
    self.body = body
    self.facts = facts
    self.usedImages = usedImages
    self.endpointID = endpointID
    self.model = model
    self.usage = usage
    self.costUSD = costUSD
    self.latencyMS = latencyMS
    self.lastError = lastError
  }
}

/// Model spend over a day or a span of days, summed over endpoints and purposes.
public struct SpendTotals: Sendable, Hashable, Codable {
  public var calls = 0
  /// Tokens reserved by calls not settled yet, or whose real usage is unknown.
  public var reserved = 0
  /// Uncached input tokens.
  public var input = 0
  public var cacheRead = 0
  public var cacheWrite = 0
  public var output = 0
  public var reasoning = 0
  public var costUSD: Double = 0
  /// Calls that may have been billed but whose usage never came back (a lost lease, a dropped connection).
  public var unknownCalls = 0

  public init() {}

  /// What the daily token cap is compared with: every input and output token known, plus what is still reserved.
  public var tokens: Int { input + cacheRead + cacheWrite + output + reserved }
}

/// What a model call was for, one `modelSpend` row per purpose.
public enum SpendPurpose: String, Sendable {
  case hour, day, probe, repair, backfill, deepen
}

// MARK: - Schema

extension AppDatabase {
  /// The `meta` key of the digest epoch: a counter every Forget, `Corrections.delete` and digest delete moves on, so
  /// a call claimed before can tell that what it read may be gone (plan §12.4). Not a clock, which can go back.
  static let digestEpochKey = "digestEpoch"

  /// Migration `v12-period-digests` (plan §12.1). No foreign keys: activities and threads can vanish at any time
  /// (retention, Forget), so their ids live only in `facts` and are looked up when read.
  static func createPeriodDigests(_ db: Database) throws {
    try db.execute(
      sql: """
        CREATE TABLE periodDigest (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          level TEXT NOT NULL,
          startAt REAL NOT NULL,
          endAt REAL NOT NULL,
          day TEXT NOT NULL,
          tzID TEXT NOT NULL,
          tzOffset INTEGER NOT NULL,
          tier TEXT NOT NULL,
          state TEXT NOT NULL,
          reason TEXT NOT NULL DEFAULT '',
          partial INTEGER NOT NULL DEFAULT 0,
          promptVersion INTEGER NOT NULL,
          inputDigest TEXT NOT NULL,
          epoch INTEGER NOT NULL,
          claimToken TEXT,
          leaseUntil REAL,
          title TEXT,
          summary TEXT,
          body TEXT,
          facts TEXT NOT NULL,
          usedImages INTEGER NOT NULL DEFAULT 0,
          endpointID TEXT NOT NULL DEFAULT '',
          model TEXT NOT NULL DEFAULT '',
          inputTokens INTEGER,
          cacheReadTokens INTEGER,
          cacheWriteTokens INTEGER,
          outputTokens INTEGER,
          reasoningTokens INTEGER,
          costUSD REAL,
          latencyMS INTEGER,
          attempts INTEGER NOT NULL DEFAULT 0,
          lastError TEXT,
          createdAt REAL NOT NULL,
          reservation TEXT,
          UNIQUE (level, startAt))
        """)
    // `reservation` is local bookkeeping, not part of `PeriodDigestRow`: the spend a claim reserved, as JSON, so a
    // lease that runs out can be counted as spent-but-unknown on the right `modelSpend` row.
    try db.execute(sql: "CREATE INDEX periodDigest_range ON periodDigest(level, startAt, endAt)")
    try db.execute(sql: "CREATE INDEX periodDigest_end ON periodDigest(endAt)")
    try db.execute(sql: "CREATE INDEX periodDigest_state ON periodDigest(state)")
    // As `captureSearch`: rowid = periodDigest.id, kept in step by hand in the same transaction, CJK split by
    // `SearchText`, and deleted rows wiped from the index's pages.
    try db.create(virtualTable: "digestSearch", using: FTS5()) { t in
      t.tokenizer = .unicode61(diacritics: .remove)
      t.column("title")
      t.column("summary")
      t.column("body")
    }
    try db.execute(sql: "INSERT INTO digestSearch(digestSearch, rank) VALUES('secure-delete', 1)")
    // Local accounting only, never backed up, and no text.
    try db.execute(
      sql: """
        CREATE TABLE modelSpend (
          day TEXT NOT NULL,
          endpointID TEXT NOT NULL,
          purpose TEXT NOT NULL,
          calls INTEGER NOT NULL DEFAULT 0,
          reservedTokens INTEGER NOT NULL DEFAULT 0,
          inputTokens INTEGER,
          cacheReadTokens INTEGER,
          cacheWriteTokens INTEGER,
          outputTokens INTEGER,
          reasoningTokens INTEGER,
          costUSD REAL,
          unknownSpendCalls INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (day, endpointID, purpose)) WITHOUT ROWID
        """)
  }
}

// MARK: - Epoch

extension AppDatabase {
  public func digestEpoch() throws -> Int {
    try reader.read { db in try Self.digestEpoch(db) }
  }

  public func bumpDigestEpoch() throws {
    try writer.write { db in try Self.bumpDigestEpoch(db) }
  }

  static func digestEpoch(_ db: Database) throws -> Int {
    try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = ?", arguments: [digestEpochKey]).flatMap { Int($0) } ?? 0
  }

  /// Moves the epoch on inside the caller's transaction.
  static func bumpDigestEpoch(_ db: Database) throws {
    let next = try digestEpoch(db) + 1
    try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arguments: [digestEpochKey, String(next)])
  }
}

// MARK: - Rows

extension AppDatabase {
  /// Inserts the row for a sealed window, or refreshes the facts of the one already there. A new row starts in
  /// `state`; an existing one keeps its state, id, summary and lease (facts are hints that never trigger a call).
  @discardableResult
  public func upsertDigestShell(
    level: DigestLevel, window: HourWindow, tier: DigestTier, state: DigestState, reason: String, promptVersion: Int,
    inputDigest: String, facts: String, now: Double
  ) throws -> PeriodDigestRow {
    try writer.write { db in
      let epoch = try Self.digestEpoch(db)
      try db.execute(
        sql: """
          INSERT INTO periodDigest (level, startAt, endAt, day, tzID, tzOffset, tier, state, reason, promptVersion, inputDigest,
            epoch, facts, createdAt)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(level, startAt) DO UPDATE SET facts = excluded.facts
          """,
        arguments: [
          level.rawValue, window.start, window.end, window.day, window.tzID, window.tzOffset, tier.rawValue, state.rawValue,
          reason, promptVersion, inputDigest, epoch, facts, now,
        ])
      return try PeriodDigestRow.fetchOne(
        db, sql: "SELECT * FROM periodDigest WHERE level = ? AND startAt = ?", arguments: [level.rawValue, window.start])!
    }
  }

  public func digest(level: DigestLevel, startAt: Double) throws -> PeriodDigestRow? {
    try reader.read { db in
      try PeriodDigestRow.fetchOne(
        db, sql: "SELECT * FROM periodDigest WHERE level = ? AND startAt = ?", arguments: [level.rawValue, startAt])
    }
  }

  public func digest(id: Int64) throws -> PeriodDigestRow? {
    try reader.read { db in try PeriodDigestRow.fetchOne(db, key: id) }
  }

  /// Rows overlapping `[from, to)`, of one level or both, in time order (days before their hours).
  public func digests(level: DigestLevel?, from: Double, to: Double) throws -> [PeriodDigestRow] {
    try reader.read { db in
      var sql = "SELECT * FROM periodDigest WHERE endAt > ? AND startAt < ?"
      var arguments: StatementArguments = [from, to]
      if let level {
        sql += " AND level = ?"
        arguments += [level.rawValue]
      }
      return try PeriodDigestRow.fetchAll(db, sql: sql + " ORDER BY startAt, level DESC", arguments: arguments)
    }
  }

  /// Rows waiting for a call (pending, stale, or deferred by the budget) that have begun by `now`, newest first.
  public func digestsNeedingWork(now: Double, limit: Int) throws -> [PeriodDigestRow] {
    try reader.read { db in
      try PeriodDigestRow.fetchAll(
        db,
        sql: """
          SELECT * FROM periodDigest WHERE state IN ('pending', 'stale', 'deferred') AND startAt <= ?
          ORDER BY startAt DESC, level LIMIT ?
          """, arguments: [now, limit])
    }
  }

  /// Marks finished rows overlapping `[from, to)` stale, keeping their summary until a rewrite replaces it. Rows
  /// waiting or running are left alone: the running one checks its input digest when it writes back.
  public func markDigestsStale(level: DigestLevel, from: Double, to: Double) throws {
    try writer.write { db in
      try db.execute(
        sql: """
          UPDATE periodDigest SET state = 'stale'
          WHERE level = ? AND endAt > ? AND startAt < ? AND state IN ('done', 'local', 'failed', 'deferred')
          """, arguments: [level.rawValue, from, to])
    }
  }
}

// MARK: - Lease and spend

/// What a claim reserved, kept on the row until the call is settled.
private struct SpendReservation: Codable {
  var day: String
  var endpointID: String
  var purpose: String
  var tokens: Int
}

extension AppDatabase {
  /// Takes the row for one call, in one short transaction: `running`, a random `token`, the lease and the epoch at
  /// claim time, and (when `reserve` is given) the estimated tokens reserved in `modelSpend`, so two processes can
  /// neither call for the same hour nor both spend the last of the budget. Only rows waiting for work are taken
  /// (pending, stale, deferred); with `force`, any row not running (a failed row after a model change, a local one
  /// on "re-analyse", a deeper rewrite). Returns false when someone else holds it or it is gone.
  public func claimDigest(
    id: Int64, token: String, leaseUntil: Double, epoch: Int,
    reserve: (day: String, endpointID: String, purpose: SpendPurpose, tokens: Int)?, force: Bool = false
  ) throws -> Bool {
    try writer.write { db in
      let states = force ? "state != 'running'" : "state IN ('pending', 'stale', 'deferred')"
      let reservation = try reserve.map {
        String(
          decoding: try JSONEncoder().encode(
            SpendReservation(day: $0.day, endpointID: $0.endpointID, purpose: $0.purpose.rawValue, tokens: max(0, $0.tokens))),
          as: UTF8.self)
      }
      try db.execute(
        sql: """
          UPDATE periodDigest SET state = 'running', claimToken = ?, leaseUntil = ?, epoch = ?, reservation = ?
          WHERE id = ? AND \(states)
          """, arguments: [token, leaseUntil, epoch, reservation, id])
      guard db.changesCount == 1 else { return false }
      if let reserve {
        try db.execute(
          sql: """
            INSERT INTO modelSpend (day, endpointID, purpose, calls, reservedTokens) VALUES (?, ?, ?, 1, ?)
            ON CONFLICT(day, endpointID, purpose) DO UPDATE SET calls = calls + 1, reservedTokens = reservedTokens + excluded.reservedTokens
            """, arguments: [reserve.day, reserve.endpointID, reserve.purpose.rawValue, max(0, reserve.tokens)])
      }
      return true
    }
  }

  /// Extends the lease before each retry, fallback, repair or probe. False means the row was deleted or taken over:
  /// stop at once.
  public func renewDigestLease(id: Int64, token: String, until: Double) throws -> Bool {
    try writer.write { db in
      try db.execute(
        sql: "UPDATE periodDigest SET leaseUntil = ? WHERE id = ? AND claimToken = ? AND state = 'running'",
        arguments: [until, id, token])
      return db.changesCount == 1
    }
  }

  /// Writes the result onto the claimed row (`WHERE id = ? AND claimToken = ?`), clears the claim, brings the search
  /// index in step and queues the row's UTC day file. Spend is settled whatever happens to the row: the call was
  /// made. Returns false when the row was deleted or taken over meanwhile, and the result is dropped.
  ///
  /// `spend` settles the reservation made at claim time: `reserved` is released and the real usage added, or, when
  /// `unknown`, the reservation stays counted and the call is marked spent-but-unknown. Without `spend`, a pending
  /// reservation is treated as unknown.
  public func finishDigest(
    id: Int64, token: String, write: DigestWrite,
    spend: (day: String, endpointID: String, purpose: SpendPurpose, reserved: Int, usage: LLMUsage?, costUSD: Double?, unknown: Bool)?,
    now: Double = Date().timeIntervalSince1970
  ) throws -> Bool {
    try writer.write { db in
      let held = try Row.fetchOne(
        db, sql: "SELECT startAt, reservation FROM periodDigest WHERE id = ? AND claimToken = ?", arguments: [id, token])
      if let spend {
        try Self.settleSpend(
          db, day: spend.day, endpointID: spend.endpointID, purpose: spend.purpose.rawValue, reserved: spend.reserved,
          usage: spend.usage, costUSD: spend.costUSD, unknown: spend.unknown)
      } else if let held {
        try Self.settleReservation(db, held["reservation"], refund: false)
      }
      guard let held else { return false }
      let usage = write.usage
      try db.execute(
        sql: """
          UPDATE periodDigest SET state = ?, reason = ?, partial = ?, tier = ?, promptVersion = ?, inputDigest = ?, title = ?,
            summary = ?, body = ?, facts = ?, usedImages = ?, endpointID = ?, model = ?, inputTokens = ?, cacheReadTokens = ?,
            cacheWriteTokens = ?, outputTokens = ?, reasoningTokens = ?, costUSD = ?, latencyMS = ?, lastError = ?,
            claimToken = NULL, leaseUntil = NULL, reservation = NULL
          WHERE id = ? AND claimToken = ?
          """,
        arguments: [
          write.state.rawValue, write.reason, write.partial, write.tier.rawValue, write.promptVersion, write.inputDigest,
          write.title, write.summary, write.body, write.facts, write.usedImages, write.endpointID, write.model,
          usage?.uncached, usage?.cacheRead, usage?.cacheWrite, usage?.output, usage?.reasoning, write.costUSD, write.latencyMS,
          write.lastError, id, token,
        ])
      guard db.changesCount == 1 else { return false }
      try Self.indexDigest(db, id: id, title: write.title, summary: write.summary, body: write.body)
      let startAt: Double = held["startAt"]
      try Self.enqueueBackup(db, .rows, objectKey: BackupKeys.rows(day: BackupKeys.day(startAt)), localPath: nil, at: now)
      return true
    }
  }

  /// Gives the row back without a result, to `state` (pending when the breaker opened, failed after the last try,
  /// deferred when the budget ran out). A reservation is refunded when `refund` (no request was sent), otherwise
  /// counted as spent-but-unknown.
  public func releaseDigest(
    id: Int64, token: String, to state: DigestState, attemptsDelta: Int, lastError: String?, refund: Bool = false
  ) throws -> Bool {
    try writer.write { db in
      guard let held = try Row.fetchOne(db, sql: "SELECT reservation FROM periodDigest WHERE id = ? AND claimToken = ?", arguments: [id, token])
      else { return false }
      try Self.settleReservation(db, held["reservation"], refund: refund)
      try db.execute(
        sql: """
          UPDATE periodDigest SET state = ?, attempts = attempts + ?, lastError = ?, claimToken = NULL, leaseUntil = NULL,
            reservation = NULL
          WHERE id = ? AND claimToken = ?
          """, arguments: [state.rawValue, attemptsDelta, lastError, id, token])
      return db.changesCount == 1
    }
  }

  /// Rows whose lease ran out (a crash, a process killed mid-call) go back to pending with one more attempt, and
  /// their reservation is counted as spent-but-unknown. Run at the start of every scheduling round.
  @discardableResult
  public func reclaimExpiredDigestLeases(now: Double) throws -> Int {
    try writer.write { db in
      let expired = try Row.fetchAll(
        db, sql: "SELECT id, reservation FROM periodDigest WHERE state = 'running' AND (leaseUntil IS NULL OR leaseUntil < ?)",
        arguments: [now])
      for row in expired {
        try Self.settleReservation(db, row["reservation"], refund: false)
        try db.execute(
          sql: """
            UPDATE periodDigest SET state = 'pending', attempts = attempts + 1, claimToken = NULL, leaseUntil = NULL,
              reservation = NULL
            WHERE id = ?
            """, arguments: [row["id"] as Int64])
      }
      return expired.count
    }
  }

  /// Settles one call on its `modelSpend` row.
  static func settleSpend(
    _ db: Database, day: String, endpointID: String, purpose: String, reserved: Int, usage: LLMUsage?, costUSD: Double?,
    unknown: Bool
  ) throws {
    try db.execute(
      sql: "INSERT OR IGNORE INTO modelSpend (day, endpointID, purpose, calls, reservedTokens) VALUES (?, ?, ?, 1, ?)",
      arguments: [day, endpointID, purpose, unknown ? max(0, reserved) : 0])
    if unknown {
      try db.execute(
        sql: "UPDATE modelSpend SET unknownSpendCalls = unknownSpendCalls + 1 WHERE day = ? AND endpointID = ? AND purpose = ?",
        arguments: [day, endpointID, purpose])
      return
    }
    try db.execute(
      sql: """
        UPDATE modelSpend SET reservedTokens = MAX(0, reservedTokens - ?),
          inputTokens = COALESCE(inputTokens, 0) + ?, cacheReadTokens = COALESCE(cacheReadTokens, 0) + ?,
          cacheWriteTokens = COALESCE(cacheWriteTokens, 0) + ?, outputTokens = COALESCE(outputTokens, 0) + ?,
          reasoningTokens = COALESCE(reasoningTokens, 0) + ?, costUSD = COALESCE(costUSD, 0) + ?
        WHERE day = ? AND endpointID = ? AND purpose = ?
        """,
      arguments: [
        max(0, reserved), usage?.uncached ?? 0, usage?.cacheRead ?? 0, usage?.cacheWrite ?? 0, usage?.output ?? 0,
        usage?.reasoning ?? 0, costUSD ?? 0, day, endpointID, purpose,
      ])
  }

  /// Settles the reservation a claim left on its row: refunded (the call never went out) or spent-but-unknown.
  static func settleReservation(_ db: Database, _ json: String?, refund: Bool) throws {
    guard let json, let reservation = try? JSONDecoder().decode(SpendReservation.self, from: Data(json.utf8)) else { return }
    if refund {
      try db.execute(
        sql: """
          UPDATE modelSpend SET calls = MAX(0, calls - 1), reservedTokens = MAX(0, reservedTokens - ?)
          WHERE day = ? AND endpointID = ? AND purpose = ?
          """, arguments: [reservation.tokens, reservation.day, reservation.endpointID, reservation.purpose])
    } else {
      try db.execute(
        sql: "UPDATE modelSpend SET unknownSpendCalls = unknownSpendCalls + 1 WHERE day = ? AND endpointID = ? AND purpose = ?",
        arguments: [reservation.day, reservation.endpointID, reservation.purpose])
    }
  }

  public func spend(day: String) throws -> SpendTotals {
    try spend(fromDay: day, toDay: day)
  }

  /// Spend from `fromDay` to `toDay`, both included (`YYYY-MM-DD`).
  public func spend(fromDay: String, toDay: String) throws -> SpendTotals {
    try reader.read { db in
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT COALESCE(SUM(calls), 0) AS calls, COALESCE(SUM(reservedTokens), 0) AS reserved,
            COALESCE(SUM(inputTokens), 0) AS input, COALESCE(SUM(cacheReadTokens), 0) AS cacheRead,
            COALESCE(SUM(cacheWriteTokens), 0) AS cacheWrite, COALESCE(SUM(outputTokens), 0) AS output,
            COALESCE(SUM(reasoningTokens), 0) AS reasoning, COALESCE(SUM(costUSD), 0) AS cost,
            COALESCE(SUM(unknownSpendCalls), 0) AS unknownCalls
          FROM modelSpend WHERE day >= ? AND day <= ?
          """, arguments: [fromDay, toDay])
      var totals = SpendTotals()
      guard let row else { return totals }
      totals.calls = row["calls"]
      totals.reserved = row["reserved"]
      totals.input = row["input"]
      totals.cacheRead = row["cacheRead"]
      totals.cacheWrite = row["cacheWrite"]
      totals.output = row["output"]
      totals.reasoning = row["reasoning"]
      totals.costUSD = row["cost"]
      totals.unknownCalls = row["unknownCalls"]
      return totals
    }
  }
}

// MARK: - Search index

extension AppDatabase {
  /// Replaces the row's entry in `digestSearch` (rowid = periodDigest.id). Rows without text have none.
  static func indexDigest(_ db: Database, id: Int64, title: String?, summary: String?, body: String?) throws {
    try db.execute(sql: "DELETE FROM digestSearch WHERE rowid = ?", arguments: [id])
    let text = (title ?? "", summary ?? "", body.map(searchableBody) ?? "")
    guard !(text.0.isEmpty && text.1.isEmpty && text.2.isEmpty) else { return }
    try db.execute(
      sql: "INSERT INTO digestSearch (rowid, title, summary, body) VALUES (?, ?, ?, ?)",
      arguments: [id, SearchText.indexed(text.0), SearchText.indexed(text.1), SearchText.indexed(text.2)])
  }

  /// The words of a body: the string values of its JSON (not its keys, nor the segment refs' structure), or the text
  /// itself when it is not JSON.
  static func searchableBody(_ body: String) -> String {
    guard let object = try? JSONSerialization.jsonObject(with: Data(body.utf8), options: [.fragmentsAllowed]) else { return body }
    var strings: [String] = []
    func collect(_ value: Any) {
      switch value {
      case let string as String: strings.append(string)
      case let array as [Any]: array.forEach(collect)
      case let dictionary as [String: Any]: dictionary.keys.sorted().forEach { collect(dictionary[$0]!) }
      default: break
      }
    }
    collect(object)
    return strings.joined(separator: " ")
  }

  /// Rebuilds `digestSearch` from the rows, as after a restore.
  public func rebuildDigestSearch() throws {
    try writer.write { db in try Self.rebuildDigestSearch(db) }
  }

  static func rebuildDigestSearch(_ db: Database) throws {
    try db.execute(sql: "DELETE FROM digestSearch")
    let rows = try Row.fetchAll(db, sql: "SELECT id, title, summary, body FROM periodDigest ORDER BY id")
    for row in rows {
      try indexDigest(db, id: row["id"], title: row["title"], summary: row["summary"], body: row["body"])
    }
  }

  /// Full-text search over digest titles, summaries and bodies, matched as capture search is (`SearchText.pattern`:
  /// Latin words by prefix, CJK anywhere), best first, optionally only rows overlapping `[from, to)`.
  public func searchDigests(_ query: String, from: Double?, to: Double?, limit: Int, offset: Int) throws -> [PeriodDigestRow] {
    guard let pattern = SearchText.pattern(query) else { return [] }
    return try reader.read { db in
      var sql = """
        SELECT p.* FROM digestSearch JOIN periodDigest p ON p.id = digestSearch.rowid
        WHERE digestSearch MATCH ?
        """
      var arguments: StatementArguments = [pattern]
      if let from {
        sql += " AND p.endAt > ?"
        arguments += [from]
      }
      if let to {
        sql += " AND p.startAt < ?"
        arguments += [to]
      }
      sql += " ORDER BY bm25(digestSearch, 4.0, 2.0, 1.0), p.startAt DESC LIMIT ? OFFSET ?"
      arguments += [limit, offset]
      return try PeriodDigestRow.fetchAll(db, sql: sql, arguments: arguments)
    }
  }
}

// MARK: - Deleting

extension AppDatabase {
  /// Deletes digests overlapping `[from, to)` of the given levels, with their search rows, tombstones and day
  /// files queued again, and moves the epoch on. Returns how many rows went.
  @discardableResult
  public func deleteDigests(from: Double, to: Double, levels: Set<DigestLevel>, now: Double = Date().timeIntervalSince1970) throws -> Int {
    guard !levels.isEmpty else { return 0 }
    return try writer.write { db in
      let ids = try Int64.fetchAll(
        db,
        sql: """
          SELECT id FROM periodDigest WHERE endAt > ? AND startAt < ?
            AND level IN (\(databaseQuestionMarks(count: levels.count)))
          """,
        arguments: StatementArguments([from, to] + levels.map { $0.rawValue as any DatabaseValueConvertible }))
      try Self.deleteDigests(db, ids: ids, now: now)
      try Self.bumpDigestEpoch(db)
      return ids.count
    }
  }

  /// Deletes every digest ("clear all summaries"). Returns how many rows went.
  @discardableResult
  public func deleteAllDigests(now: Double = Date().timeIntervalSince1970) throws -> Int {
    try writer.write { db in
      let ids = try Int64.fetchAll(db, sql: "SELECT id FROM periodDigest")
      try Self.deleteDigests(db, ids: ids, now: now)
      try Self.bumpDigestEpoch(db)
      return ids.count
    }
  }

  /// Retention: hours ending before `hourBefore` and days ending before `dayBefore` go, as old captures do (no
  /// tombstones: an expired row is not a deletion the backup must replay). Returns how many rows went.
  @discardableResult
  public func pruneDigests(hourBefore: Double, dayBefore: Double) throws -> Int {
    try writer.write { db in
      let ids = try Int64.fetchAll(
        db, sql: "SELECT id FROM periodDigest WHERE (level = 'hour' AND endAt < ?) OR (level = 'day' AND endAt < ?)",
        arguments: [hourBefore, dayBefore])
      guard !ids.isEmpty else { return 0 }
      try db.execute(sql: "INSERT INTO digestSearch(digestSearch, rank) VALUES('secure-delete', 1)")
      for chunk in ids.chunked(500) {
        let marks = databaseQuestionMarks(count: chunk.count)
        try db.execute(sql: "DELETE FROM digestSearch WHERE rowid IN (\(marks))", arguments: StatementArguments(chunk))
        try db.execute(sql: "DELETE FROM periodDigest WHERE id IN (\(marks))", arguments: StatementArguments(chunk))
      }
      return ids.count
    }
  }

  /// Deletes these rows inside the caller's transaction: their search entries (wiped from the index's pages), the
  /// rows, a tombstone each so a restore does not bring them back, and their UTC days' files, the tombstone list
  /// and a snapshot queued again. The caller moves the epoch on (`bumpDigestEpoch(_:)`).
  static func deleteDigests(_ db: Database, ids: [Int64], now: Double) throws {
    guard !ids.isEmpty else { return }
    try db.execute(sql: "INSERT INTO digestSearch(digestSearch, rank) VALUES('secure-delete', 1)")
    var days = Set<String>()
    for chunk in ids.chunked(500) {
      let marks = databaseQuestionMarks(count: chunk.count)
      let starts = try Double.fetchAll(db, sql: "SELECT startAt FROM periodDigest WHERE id IN (\(marks))", arguments: StatementArguments(chunk))
      days.formUnion(starts.map { BackupKeys.day($0) })
      try db.execute(sql: "DELETE FROM digestSearch WHERE rowid IN (\(marks))", arguments: StatementArguments(chunk))
      try db.execute(sql: "DELETE FROM periodDigest WHERE id IN (\(marks))", arguments: StatementArguments(chunk))
    }
    for id in ids { try addTombstone(db, kind: "digest", id: String(id), at: now) }
    for day in days.sorted() { try enqueueBackup(db, .rows, objectKey: BackupKeys.rows(day: day), localPath: nil, at: now) }
    try enqueueBackup(db, .tombstones, objectKey: BackupKeys.tombstones, localPath: nil, at: now)
    try enqueueBackup(db, .snapshot, objectKey: BackupKeys.snapshot(week: BackupKeys.week(now)), localPath: nil, at: now)
  }

  /// The ids of hour rows whose `[startAt, endAt)` holds any of `times`, and of day rows holding any of them or any
  /// of those hours: what a forget of captures at `times` invalidates (plan §12.3).
  static func digestIDs(_ db: Database, containing times: [Double]) throws -> [Int64] {
    guard let lowest = times.min(), let highest = times.max() else { return [] }
    let sorted = times.sorted()
    func holdsAny(_ start: Double, _ end: Double) -> Bool {
      // The first time at or after `start`.
      var low = 0
      var high = sorted.count
      while low < high {
        let mid = (low + high) / 2
        if sorted[mid] < start { low = mid + 1 } else { high = mid }
      }
      return low < sorted.count && sorted[low] < end
    }
    let rows = try Row.fetchAll(
      db, sql: "SELECT id, level, startAt, endAt FROM periodDigest WHERE endAt > ? AND startAt <= ?", arguments: [lowest, highest])
    var ids: [Int64] = []
    var hourStarts: [Double] = []
    for row in rows where (row["level"] as String) == DigestLevel.hour.rawValue && holdsAny(row["startAt"], row["endAt"]) {
      ids.append(row["id"])
      hourStarts.append(row["startAt"])
    }
    ids += try dayIDs(db, holdingAny: times + hourStarts)
    return ids
  }

  /// The ids of day rows whose `[startAt, endAt)` holds any of `times`.
  static func dayIDs(_ db: Database, holdingAny times: [Double]) throws -> [Int64] {
    guard let lowest = times.min(), let highest = times.max() else { return [] }
    let days = try Row.fetchAll(
      db, sql: "SELECT id, startAt, endAt FROM periodDigest WHERE level = 'day' AND endAt > ? AND startAt <= ?",
      arguments: [lowest, highest])
    return days.filter { day in times.contains { $0 >= (day["startAt"] as Double) && $0 < (day["endAt"] as Double) } }
      .map { $0["id"] as Int64 }
  }

  /// The top-level keys of `facts` a filtered forget looks at; missing keys are empty.
  private struct ForgetFacts: Decodable {
    var bundleIDs: [String]?
    var hosts: [String]?
  }

  /// The ids of hour rows overlapping `[from, to]` whose facts name the site (when `host` is given) or else the app,
  /// with the day rows holding them: a filtered forget that found no captures left (plan §12.3).
  static func digestIDs(_ db: Database, from: Double, to: Double, bundleID: String?, host: String?) throws -> [Int64] {
    let rows = try Row.fetchAll(
      db, sql: "SELECT id, startAt, facts FROM periodDigest WHERE level = 'hour' AND endAt > ? AND startAt <= ?", arguments: [from, to])
    var ids: [Int64] = []
    var starts: [Double] = []
    let decoder = JSONDecoder()
    for row in rows {
      let facts = (try? decoder.decode(ForgetFacts.self, from: Data((row["facts"] as String).utf8)))
      let matches: Bool
      if let host {
        matches = facts?.hosts?.contains(host) ?? false
      } else if let bundleID {
        matches = facts?.bundleIDs?.contains(bundleID) ?? false
      } else {
        matches = true
      }
      guard matches else { continue }
      ids.append(row["id"])
      starts.append(row["startAt"])
    }
    return ids + (try dayIDs(db, holdingAny: starts))
  }

  /// The ids of every digest overlapping `[from, to]`.
  static func digestIDs(_ db: Database, overlapping from: Double, _ to: Double) throws -> [Int64] {
    try Int64.fetchAll(db, sql: "SELECT id FROM periodDigest WHERE endAt > ? AND startAt <= ?", arguments: [from, to])
  }
}

// MARK: - Caption rewrite (plan §15)

extension AppDatabase {
  /// Replaces a local-template caption and title with the ones the hour call wrote, only if the activity is exactly
  /// as the call read it: same last capture, same caption, same title. A caption written meanwhile (by the engine,
  /// the user, or a forget that cleared it) is never overwritten. In the same transaction the old caption is replaced
  /// by the new one in the activity's thread card, so a later forget that removes the new text leaves no old copy,
  /// and `caption` and `title` decisions are recorded under `model`, so Forget and `repairDanglingActivities` find
  /// them by kind as before; the day files holding the changed rows are queued for backup. Returns whether the
  /// rewrite was written.
  public func rewriteLocalCaption(
    activityID: Int64, lastCaptureID: String, oldCaption: String?, oldTitle: String?, caption: String, title: String,
    model: String, at: Double
  ) throws -> Bool {
    try writer.write { db in
      try db.execute(
        sql: "UPDATE activity SET caption = ?, title = ? WHERE id = ? AND lastCaptureID = ? AND caption IS ? AND title IS ?",
        arguments: [caption, title, activityID, lastCaptureID, oldCaption, oldTitle])
      guard db.changesCount == 1 else { return false }
      if let oldCaption, !oldCaption.isEmpty, oldCaption != caption,
        let threadID = try Int64.fetchOne(db, sql: "SELECT threadID FROM activity WHERE id = ?", arguments: [activityID]),
        var thread = try ActivityThread.fetchOne(db, key: threadID)
      {
        // An activity follows its thread when merged; the card it fed may be the survivor's.
        var seen: Set<Int64> = [threadID]
        while let next = thread.mergedInto, !seen.contains(next), let survivor = try ActivityThread.fetchOne(db, key: next) {
          seen.insert(next)
          thread = survivor
        }
        let before = thread
        // Only the last copy: the same template text may stand for another activity in the same card.
        func replace(_ list: inout [String]) {
          if let index = list.lastIndex(of: oldCaption) { list[index] = caption }
        }
        replace(&thread.captions)
        replace(&thread.includes)
        replace(&thread.excludes)
        if thread != before { try thread.update(db) }
      }
      for (kind, answer) in [("caption", caption), ("title", title)] {
        var decision = DecisionRecord(
          kind: kind, subject: "activity:\(activityID)", answer: answer, probability: nil, model: model, inputTokens: 0,
          costUSD: 0, latencyMS: 0, createdAt: at)
        try decision.insert(db)
      }
      // The activity's UTC day file (and that of the decisions, by when they were made) is written again.
      let startAt = try Double.fetchOne(db, sql: "SELECT startAt FROM activity WHERE id = ?", arguments: [activityID]) ?? at
      for day in Set([BackupKeys.day(startAt), BackupKeys.day(at)]).sorted() {
        try Self.enqueueBackup(db, .rows, objectKey: BackupKeys.rows(day: day), localPath: nil, at: at)
      }
      return true
    }
  }

  /// The model that wrote the activity's current caption (`local` for the template), from its latest caption
  /// decision; nil when none was recorded.
  public func latestCaptionModel(activityID: Int64) throws -> String? {
    try reader.read { db in
      try String.fetchOne(
        db, sql: "SELECT model FROM decision WHERE kind = 'caption' AND subject = ? ORDER BY id DESC LIMIT 1",
        arguments: ["activity:\(activityID)"])
    }
  }
}
