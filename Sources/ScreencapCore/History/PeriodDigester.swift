import Foundation
import GRDB

/// What the digester reads from Settings at the start of each pass (and of each explicit action).
public struct DigesterConfig: Sendable {
  public var tz: TimeZone
  public var language: AppLanguage
  public var textOnly: Bool
  public var excludedBundleIDs: Set<String>
  public var excludedDomains: [String]
  public var analysis: AnalysisSettings
  public var now: @Sendable () -> Double
  /// Where frames are read when the detailed tier may send a screenshot; nil sends none.
  public var location: StoreLocation?

  public init(
    tz: TimeZone = .current, language: AppLanguage = .system, textOnly: Bool = false, excludedBundleIDs: Set<String> = [],
    excludedDomains: [String] = [], analysis: AnalysisSettings = AnalysisSettings(), location: StoreLocation? = nil,
    now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }
  ) {
    self.tz = tz
    self.language = language
    self.textOnly = textOnly
    self.excludedBundleIDs = excludedBundleIDs
    self.excludedDomains = excludedDomains
    self.analysis = analysis
    self.location = location
    self.now = now
  }

  /// The configuration Settings describes.
  public init(settings: Settings, location: StoreLocation?, tz: TimeZone = .current) {
    self.init(
      tz: tz, language: settings.language, textOnly: settings.textOnlyMode, excludedBundleIDs: Set(settings.excludedBundleIDs),
      excludedDomains: settings.excludedDomains, analysis: settings.analysis, location: location)
  }
}

/// What one pass did.
public struct DigestPassReport: Sendable {
  /// Rows the model wrote.
  public var wroteHours = 0
  public var wroteDays = 0
  /// Rows written from the local template (unconfigured, low information, local tier, Forget rebuild, pre-prune).
  public var local = 0
  public var failed = 0
  public var deferred = 0
  public var didWork = false
  /// The service's failure that ended the pass early (breaker open, key refused, quota, network); rows stay pending.
  public var serviceError: String?

  public init() {}
}

/// The pipeline's state for Settings, the Day view and the MCP's `status`.
public struct DigestStatus: Sendable, Codable {
  /// `off`, `running`, `behind`, `failing`, `unconfigured` or `budget`.
  public var state: String
  public var tier: DigestTier
  /// End of the latest hour written (by the model or the local template).
  public var summarizedThrough: Double?
  /// `[start, end]` spans of hours sealed but not written yet.
  public var pendingRanges: [[Double]]
  public var lagMinutes: Int?
  public var stale: Int
  public var failedToday: Int
  public var lastError: String?
  public var model: String?
  public var spendToday: SpendTotals?
  public var hourRetentionDays: Int
  public var dayRetentionDays: Int

  public init(
    state: String, tier: DigestTier, summarizedThrough: Double? = nil, pendingRanges: [[Double]] = [], lagMinutes: Int? = nil,
    stale: Int = 0, failedToday: Int = 0, lastError: String? = nil, model: String? = nil, spendToday: SpendTotals? = nil,
    hourRetentionDays: Int, dayRetentionDays: Int
  ) {
    self.state = state
    self.tier = tier
    self.summarizedThrough = summarizedThrough
    self.pendingRanges = pendingRanges
    self.lagMinutes = lagMinutes
    self.stale = stale
    self.failedToday = failedToday
    self.lastError = lastError
    self.model = model
    self.spendToday = spendToday
    self.hourRetentionDays = hourRetentionDays
    self.dayRetentionDays = dayRetentionDays
  }
}

/// Writes the hourly and daily period digests (plan §6, §9, §11, §12): seals hours once they are ready, writes each
/// with the person's model service or the local template, keeps to the day's budget, and guards every write with a
/// lease and the digest epoch so that a Forget racing a call never brings text back. The app and the command line
/// may run one each on the same store: the claim in the database makes sure an hour is asked for once.
public actor PeriodDigester {
  let database: AppDatabase
  let client: @Sendable () -> (any LLMClient)?
  let config: @Sendable () -> DigesterConfig

  /// Hour rows seen in the last pass: one gone since was deleted (Forget, a deleted summary) and is rebuilt from the
  /// captures left with the local template.
  var knownHours: Set<Double> = []
  var lastEpoch: Int?
  /// A cheap fingerprint of each sealed hour's captures, so its input digest is recomputed only when it may differ.
  var fingerprints: [Double: String] = [:]
  /// When an hour of a day was last rewritten, so a stale day waits for the changes to settle (30 minutes).
  var dayTouched: [Double: Double] = [:]

  static let realtimeWindow: Double = 86_400
  static let deferredWindow: Double = 2 * 86_400
  static let maxAttempts = 3
  static let maxCallsPerPass = 12
  static let imagesPerDay = 20
  static let dayCallCap = 4
  static let staleMerge: Double = 1_800
  static let finalDelay: Double = 4 * 3_600
  static let refreshNewHours = 3

  public init(
    database: AppDatabase, client: @escaping @Sendable () -> (any LLMClient)?, config: @escaping @Sendable () -> DigesterConfig
  ) {
    self.database = database
    self.client = client
    self.config = config
  }

  // MARK: - Passes

  /// One scheduling round: reclaims expired leases, seals ready hours of the last 24 hours, writes hours newest first,
  /// then today's and yesterday's day digests.
  public func advance() async throws -> DigestPassReport {
    let cfg = config()
    let now = cfg.now()
    let client = client()
    var report = DigestPassReport()
    // Analysis off and no model from the environment: nothing is written, not even local templates.
    guard cfg.analysis.enabled || client != nil else { return report }
    try database.reclaimExpiredDigestLeases(now: now)
    let epoch = try database.digestEpoch()
    let cache = EvidenceCache()
    try requeue(cfg: cfg, now: now, client: client)
    try seal(cfg: cfg, now: now, cache: cache, epochChanged: lastEpoch.map { $0 != epoch } ?? false, report: &report)
    lastEpoch = epoch

    let today = HourClock.day(containing: now, tz: cfg.tz)
    let rows = try database.digestsNeedingWork(now: now, limit: 500).filter { row in
      guard row.level == .hour, row.endAt <= now else { return false }
      switch row.state {
      case .deferred: return row.endAt >= now - Self.deferredWindow
      default: return row.endAt >= now - Self.realtimeWindow
      }
    }
    let ordered = rows.filter { $0.startAt >= today.start } + rows.filter { $0.startAt < today.start }
    var calls = 0
    var didToday = false
    for row in ordered {
      if !didToday, row.startAt < today.start {
        didToday = true
        try await processDay(containing: today.start, cfg: cfg, now: now, client: client, purpose: .day, cache: cache, report: &report)
      }
      guard report.serviceError == nil, calls < Self.maxCallsPerPass else { break }
      let outcome = try await processHour(row, mode: .realtime, cfg: cfg, client: client, cache: cache, report: &report)
      if outcome.called { calls += 1 }
    }
    if report.serviceError == nil {
      if !didToday {
        try await processDay(containing: today.start, cfg: cfg, now: now, client: client, purpose: .day, cache: cache, report: &report)
      }
      try await processDay(containing: today.start - 3_600, cfg: cfg, now: now, client: client, purpose: .day, cache: cache, report: &report)
    }
    return report
  }

  /// Rewrites one hour at the detailed tier, from the separate budget (plan §9.3). Its day is marked stale.
  public func deepen(hourStart: Double) async throws {
    let cfg = config()
    var report = DigestPassReport()
    let cache = EvidenceCache()
    guard let row = try rowForExplicitAction(hourStart: hourStart, cfg: cfg, cache: cache) else { return }
    // Its own budget, as backfill's: at most half again the estimate of this hour's call, retries included.
    let outcome = try await processHour(row, mode: .deepen, cfg: cfg, client: client(), cache: cache, report: &report)
    try rethrowServiceError(report)
    if outcome.refused { throw DigestError.service(Self.explicitBudgetError) }
  }

  static let explicitBudgetError = "over the budget confirmed for this rewrite"

  /// Asks the model again for an hour rebuilt locally after a Forget ("re-analyse").
  public func reanalyze(hourStart: Double) async throws {
    let cfg = config()
    var report = DigestPassReport()
    let cache = EvidenceCache()
    guard let row = try rowForExplicitAction(hourStart: hourStart, cfg: cfg, cache: cache) else { return }
    _ = try await processHour(row, mode: .reanalyze, cfg: cfg, client: client(), cache: cache, report: &report)
    try rethrowServiceError(report)
  }

  /// Writes the hours of `[from, to)` that have no model digest yet at `tier`, and their days, from the separate
  /// backfill budget: at most half again the estimate made at the start.
  public func backfill(from: Double, to: Double, tier: DigestTier) async throws -> DigestPassReport {
    let cfg = config()
    let now = cfg.now()
    let client = client()
    var report = DigestPassReport()
    let estimate = try await self.estimate(from: from, to: to, tier: tier)
    let cap = Int(Double(estimate.inputTokens + estimate.outputTokens) * 1.5) + 1
    try database.reclaimExpiredDigestLeases(now: now)
    let cache = EvidenceCache()
    let deleted = try deletedRanges()
    var spent = 0
    for window in Self.windows(from: from, to: min(to, now), tz: cfg.tz) where window.end + PeriodPlanner.settleDelay <= now {
      guard report.serviceError == nil, spent < cap else { break }
      var row = try database.digest(level: .hour, startAt: window.start)
      if row == nil {
        // A summary deleted on purpose stays deleted, even from the captures left.
        guard !Self.isDeleted(window, in: deleted), try isReady(window, now: now) else { continue }
        row = try sealHour(window, cfg: cfg, reason: "", cache: cache, now: now, report: &report)
      }
      guard let row else { continue }
      let eligible: Bool
      switch row.state {
      case .pending, .stale, .deferred, .failed: eligible = true
      case .local: eligible = row.reason == "unconfigured" || row.reason == "tier_local"
      case .done: eligible = Self.rank(tier) > Self.rank(row.tier)
      case .running: eligible = false
      }
      guard eligible else { continue }
      let outcome = try await processHour(
        row, mode: .backfill(tier), cfg: cfg, client: client, cache: cache, cap: cap - spent, report: &report)
      spent += outcome.reserved
      if outcome.refused { break }
    }
    if report.serviceError == nil, spent < cap {
      var seen: Set<Double> = []
      for window in Self.windows(from: from, to: min(to, now), tz: cfg.tz) {
        let day = HourClock.day(containing: window.start, tz: cfg.tz)
        guard seen.insert(day.start).inserted, report.serviceError == nil else { continue }
        try await processDay(containing: day.start, cfg: cfg, now: now, client: client, purpose: .backfill, cache: cache, report: &report)
      }
    }
    return report
  }

  /// What `backfill` would cost, from local renders only: no request, no write, no key needed (plan §9.5).
  public func estimate(from: Double, to: Double, tier: DigestTier) async throws -> (calls: Int, inputTokens: Int, outputTokens: Int) {
    let cfg = config()
    let now = cfg.now()
    let client = client()
    let cache = EvidenceCache()
    var calls = 0
    var input = 0
    var output = 0
    var days: [String: [DigestRecordView]] = [:]
    guard tier != .local else { return (0, 0, 0) }
    let deleted = try deletedRanges()
    for window in Self.windows(from: from, to: min(to, now), tz: cfg.tz) where window.end + PeriodPlanner.settleDelay <= now {
      let row = try database.digest(level: .hour, startAt: window.start)
      if row == nil, Self.isDeleted(window, in: deleted) { continue }
      if let row {
        switch row.state {
        case .pending, .stale, .deferred, .failed: break
        case .local where row.reason == "unconfigured" || row.reason == "tier_local": break
        case .done where Self.rank(tier) > Self.rank(row.tier): break
        default: continue
        }
      }
      let source = try loadSource(window, cfg: cfg, stored: row.flatMap { HourFacts.decode($0.facts) }, cache: cache)
      guard !source.captures.isEmpty else { continue }
      let rendered = render(source, tier: tier, cfg: cfg, client: client, rowID: row?.id, placeholderImages: true)
      guard !rendered.facts.lowInfo else { continue }
      calls += 1
      input += rendered.estimatedTokens
      output += Self.typicalOutput(tier)
      let local = LocalDigest.hour(rendered.facts, plan: rendered.facts.plan, language: cfg.language)
      days[window.day, default: []].append(
        DigestRecordView(start: window.start, end: window.end, title: local.title, summary: local.summary, body: local.body, isLocal: false))
    }
    for (day, hours) in days {
      let rendered = DayInput.render(day: day, hours: hours, language: cfg.language, timeZone: cfg.tz)
      calls += 1
      input += rendered.estimatedTokens
      output += Self.typicalDayOutput
    }
    return (calls, input, output)
  }

  /// What the hour call would send, built in memory only ("preview what is sent").
  public func preview(hourStart: Double) async throws -> RenderedInput {
    let cfg = config()
    let client = client()
    let row = try database.digest(level: .hour, startAt: hourStart)
    let window = row.map(Self.window(of:)) ?? HourClock.hour(containing: hourStart, tz: cfg.tz)
    let source = try loadSource(window, cfg: cfg, stored: row.flatMap { HourFacts.decode($0.facts) }, cache: EvidenceCache())
    let budget = try self.budget(cfg: cfg, now: cfg.now())
    let tier = Self.stepped(cfg.analysis.tier == .local ? .standard : cfg.analysis.tier, fraction: budget.fraction)
    return render(source, tier: tier, cfg: cfg, client: client, rowID: row?.id, placeholderImages: false)
  }

  /// Before retention deletes captures older than `before`: hours with captures and no digest, or one still waiting,
  /// get the local template (`reason = pre_prune`) so the history keeps a line for them (plan §11.4). Returns how many.
  @discardableResult
  public func fillLocalBeforePrune(before: Double) async throws -> Int {
    let cfg = config()
    let now = cfg.now()
    guard let earliest = try await database.reader.read({ db in
      try Double.fetchOne(db, sql: "SELECT MIN(at) FROM capture WHERE isFocusedDisplay = 1 AND at < ?", arguments: [before])
    }) else { return 0 }
    var report = DigestPassReport()
    let cache = EvidenceCache()
    let deleted = try deletedRanges()
    var written = 0
    for window in Self.windows(from: earliest, to: before, tz: cfg.tz) where window.start < before {
      let row = try database.digest(level: .hour, startAt: window.start)
      if let row, row.state != .pending { continue }
      // A summary deleted on purpose gets no local line either.
      if row == nil, Self.isDeleted(window, in: deleted) { continue }
      let source = try loadSource(window, cfg: cfg, stored: row.flatMap { HourFacts.decode($0.facts) }, cache: cache, references: false)
      guard !source.captures.isEmpty else { continue }
      let plan = PeriodPlanner.plan(source)
      let facts = PeriodPlanner.facts(source, plan: plan)
      let digest = HourInput.inputDigest(source, plan: plan, frozen: facts.frozen)
      let target: PeriodDigestRow
      if let row {
        target = row
      } else {
        target = try database.upsertDigestShell(
          level: .hour, window: window, tier: .local, state: .pending, reason: "", promptVersion: DigestPrompts.version,
          inputDigest: digest, facts: facts.json(), now: now)
      }
      if try writeLocal(
        target, token: nil, state: .local, reason: "pre_prune", facts: facts, inputDigest: digest, cfg: cfg, report: &report)
      {
        written += 1
      }
    }
    return written
  }

  /// Deletes the digests overlapping `[from, to)` (both levels) and keeps the digester from sealing those hours again
  /// from the captures still there: a deleted summary stays deleted. Only hours that could have had a summary at the
  /// moment of deletion are kept from coming back (those past the settle delay, and any whose row went): an hour still
  /// settling or not yet over is written later as usual, so deleting today's summaries leaves the rest of today alone.
  /// Returns how many rows went.
  @discardableResult
  public func forget(from: Double, to: Double) throws -> Int {
    let cfg = config()
    let now = cfg.now()
    guard to > from else { return 0 }
    let rows = try database.digests(level: .hour, from: from, to: to)
    let deleted = try database.deleteDigests(from: from, to: to, levels: [.hour, .day])
    var added = rows.map { [$0.startAt, $0.endAt] }
    let start = HourClock.hour(containing: from, tz: cfg.tz).start
    // Hours ending by the start of the hour holding `now - settle` had settled when the summaries were deleted.
    let settled = HourClock.hour(containing: now - PeriodPlanner.settleDelay, tz: cfg.tz).start
    let end = min(HourClock.hour(containing: to - 0.001, tz: cfg.tz).end, settled)
    if end > start { added.append([start, end]) }
    try saveDeletedRanges(Self.merged(try deletedRanges() + added), cfg: cfg, now: now)
    knownHours.subtract(knownHours.filter { $0 >= from && $0 < to })
    return deleted
  }

  /// `[start, end)` ranges of hours whose summaries were deleted on purpose (JSON, merged, oldest first): an hour
  /// window inside one is not sealed again from the captures left, by the realtime pass, backfill, or the local line
  /// written before retention.
  static let deletedRangesKey = "digest.deletedRanges"
  /// The single high-water mark an earlier development build kept instead; dropped when found.
  static let legacySealAfterKey = "digest.sealAfter"
  static let maxDeletedRanges = 1_000

  func deletedRanges() throws -> [[Double]] {
    guard let text = try database.meta(Self.deletedRangesKey),
      let ranges = try? JSONDecoder().decode([[Double]].self, from: Data(text.utf8))
    else { return [] }
    return ranges.filter { $0.count == 2 && $0[1] > $0[0] }
  }

  /// Stores the ranges, dropping those past hour retention (their captures and summaries are gone) and, past the cap,
  /// the oldest; removes the legacy key.
  func saveDeletedRanges(_ ranges: [[Double]], cfg: DigesterConfig, now: Double) throws {
    var kept = ranges
    if cfg.analysis.hourRetentionDays > 0 {
      let horizon = now - Double(cfg.analysis.hourRetentionDays) * 86_400
      kept = kept.filter { $0[1] > horizon }
    }
    if kept.count > Self.maxDeletedRanges { kept = Array(kept.suffix(Self.maxDeletedRanges)) }
    let data = try JSONEncoder().encode(kept)
    let text = String(decoding: data, as: UTF8.self)
    try database.writer.write { db in
      try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", arguments: [Self.deletedRangesKey, text])
      try db.execute(sql: "DELETE FROM meta WHERE key = ?", arguments: [Self.legacySealAfterKey])
    }
  }

  /// Sorted, with overlapping and touching ranges joined.
  static func merged(_ ranges: [[Double]]) -> [[Double]] {
    var result: [[Double]] = []
    for range in ranges.filter({ $0.count == 2 && $0[1] > $0[0] }).sorted(by: { $0[0] < $1[0] }) {
      if let last = result.last, range[0] <= last[1] {
        result[result.count - 1][1] = max(last[1], range[1])
      } else {
        result.append(range)
      }
    }
    return result
  }

  static func isDeleted(_ window: HourWindow, in ranges: [[Double]]) -> Bool {
    ranges.contains { $0[0] <= window.start && window.end <= $0[1] }
  }

  // MARK: - Sealing

  /// Marks rows for another call when what they were written with changed: a model was configured (unconfigured
  /// rows of the last 24 hours, plan §11.4), the model or the prompt changed (failed rows), or the default tier or the
  /// prompt version changed (rows written at the default tier, plan §12.2).
  func requeue(cfg: DigesterConfig, now: Double, client: (any LLMClient)?) throws {
    guard let client, cfg.analysis.tier != .local else { return }
    let since = now - Self.realtimeWindow
    try database.writer.write { db in
      try db.execute(
        sql: """
          UPDATE periodDigest SET state = 'pending', reason = '' WHERE level = 'hour' AND state = 'local'
            AND reason IN ('unconfigured', 'tier_local') AND endAt >= ?
          """, arguments: [since])
      try db.execute(
        sql: """
          UPDATE periodDigest SET state = 'pending', attempts = 0 WHERE level = 'hour' AND state = 'failed' AND endAt >= ?
            AND (endpointID != ? OR promptVersion != ?)
          """, arguments: [since, client.endpoint.id, DigestPrompts.version])
      try db.execute(
        sql: """
          UPDATE periodDigest SET state = 'stale' WHERE level = 'hour' AND state = 'done' AND reason = '' AND endAt >= ?
            AND (tier != ? OR promptVersion != ?)
          """, arguments: [since, cfg.analysis.tier.rawValue, DigestPrompts.version])
    }
  }

  /// Seals every ready hour of the last 24 hours that has captures and no row yet, and marks a sealed hour stale when
  /// its own input changed (late OCR, changed exclusions).
  func seal(cfg: DigesterConfig, now: Double, cache: EvidenceCache, epochChanged: Bool, report: inout DigestPassReport) throws {
    var seen: Set<Double> = []
    let deleted = try deletedRanges()
    for window in Self.windows(from: now - Self.realtimeWindow, to: now, tz: cfg.tz) where window.end + PeriodPlanner.settleDelay <= now {
      if let row = try database.digest(level: .hour, startAt: window.start) {
        seen.insert(window.start)
        try checkInput(row, cfg: cfg, now: now, cache: cache)
        continue
      }
      guard !Self.isDeleted(window, in: deleted), try isReady(window, now: now) else { continue }
      let forgotten = epochChanged && knownHours.contains(window.start)
      if try sealHour(window, cfg: cfg, reason: forgotten ? "forget_rebuild" : "", cache: cache, now: now, report: &report) != nil {
        seen.insert(window.start)
      }
    }
    knownHours = seen
  }

  func isReady(_ window: HourWindow, now: Double) throws -> Bool {
    let ids = try captureIDs(window)
    guard !ids.isEmpty else { return false }
    let resolved = try database.ocrResolved(ids: ids).count == ids.count
    return PeriodPlanner.isReady(window: window, now: now, ocrResolved: resolved)
  }

  @discardableResult
  func sealHour(
    _ window: HourWindow, cfg: DigesterConfig, reason: String, cache: EvidenceCache, now: Double, report: inout DigestPassReport
  ) throws -> PeriodDigestRow? {
    let source = try loadSource(window, cfg: cfg, stored: nil, cache: cache)
    guard !source.captures.isEmpty else { return nil }
    let plan = PeriodPlanner.plan(source)
    let facts = PeriodPlanner.facts(source, plan: plan)
    let digest = HourInput.inputDigest(source, plan: plan, frozen: facts.frozen)
    report.didWork = true
    return try database.upsertDigestShell(
      level: .hour, window: window, tier: cfg.analysis.tier, state: .pending, reason: reason, promptVersion: DigestPrompts.version,
      inputDigest: digest, facts: facts.json(), now: now)
  }

  /// A sealed hour whose own input changed goes stale (plan §12.2); hints (threads, captions) never do.
  func checkInput(_ row: PeriodDigestRow, cfg: DigesterConfig, now: Double, cache: EvidenceCache) throws {
    guard [.done, .local, .failed, .deferred].contains(row.state), row.reason != "pre_prune" else { return }
    let window = Self.window(of: row)
    let print = try fingerprint(window, cfg: cfg)
    guard fingerprints[row.startAt] != print else { return }
    fingerprints[row.startAt] = print
    let source = try loadSource(window, cfg: cfg, stored: HourFacts.decode(row.facts), cache: cache)
    // Captures gone (retention): the row is all that is left of the hour.
    guard !source.captures.isEmpty else { return }
    let plan = PeriodPlanner.plan(source)
    let frozen = source.frozen ?? PeriodPlanner.frozenReferences(source, plan: plan)
    guard HourInput.inputDigest(source, plan: plan, frozen: frozen) != row.inputDigest else { return }
    try database.markDigestsStale(level: .hour, from: row.startAt, to: row.endAt)
    try touchDay(of: row, cfg: cfg, now: now)
  }

  func fingerprint(_ window: HourWindow, cfg: DigesterConfig) throws -> String {
    let counts = try database.reader.read { db in
      try Row.fetchOne(
        db,
        sql: """
          SELECT COUNT(*) AS n, COALESCE(SUM(ocrState = 'pending'), 0) AS pending, COALESCE(SUM(ocrState = 'done'), 0) AS done,
            COALESCE(MAX(at), 0) AS last
          FROM capture WHERE isFocusedDisplay = 1 AND at >= ? AND at < ?
          """, arguments: [window.start, window.end])
    }
    let n: Int = counts?["n"] ?? 0
    let pending: Int = counts?["pending"] ?? 0
    let done: Int = counts?["done"] ?? 0
    let last: Double = counts?["last"] ?? 0
    return [
      "\(n)", "\(pending)", "\(done)", "\(last)", cfg.excludedBundleIDs.sorted().joined(separator: ","),
      cfg.excludedDomains.sorted().joined(separator: ","),
    ].joined(separator: "|")
  }

  // MARK: - Hours

  enum Mode: Sendable, Equatable {
    case realtime, deepen, reanalyze
    case backfill(DigestTier)

    var purpose: SpendPurpose {
      switch self {
      case .realtime, .reanalyze: .hour
      case .deepen: .deepen
      case .backfill: .backfill
      }
    }

    var usesRealtimeBudget: Bool { self == .realtime || self == .reanalyze }
  }

  struct Outcome {
    var called = false
    var reserved = 0
    /// Not sent, or not retried: the backfill or deepen budget would have been passed.
    var refused = false
  }

  /// Writes one hour row: the local template when no model may be asked, otherwise one claimed call (retried once
  /// with half the array caps when cut off), validated, and written back only if the hour is still as it was read.
  /// Backfill passes what is left of its budget as `cap`; a deepen's own budget is half again its estimate (plan
  /// §9.4). Every send, the retry included, must fit what is left, or the hour stays as it was (`refused`).
  func processHour(
    _ row: PeriodDigestRow, mode: Mode, cfg: DigesterConfig, client: (any LLMClient)?, cache: EvidenceCache, cap: Int? = nil,
    report: inout DigestPassReport
  ) async throws -> Outcome {
    let window = Self.window(of: row)
    let stored = HourFacts.decode(row.facts)
    let source = try loadSource(window, cfg: cfg, stored: stored, cache: cache)
    guard !source.captures.isEmpty else {
      // The captures are gone; a row still waiting keeps a line of what is known.
      if row.state == .pending, let stored {
        try writeLocal(row, token: nil, state: .local, reason: "pre_prune", facts: stored, inputDigest: row.inputDigest, cfg: cfg, report: &report)
      }
      return Outcome()
    }
    let plan = PeriodPlanner.plan(source)
    let facts = PeriodPlanner.facts(source, plan: plan)
    let digest = HourInput.inputDigest(source, plan: plan, frozen: facts.frozen)

    // Too many tries (interruptions count): the local template, marked failed.
    if mode == .realtime, row.attempts >= Self.maxAttempts {
      try writeLocal(
        row, token: nil, state: .failed, reason: "attempts", facts: facts, inputDigest: digest, cfg: cfg, endpointID: client?.endpoint.id ?? "",
        lastError: row.lastError, report: &report)
      return Outcome()
    }

    // Local decisions.
    let localReason: String? = {
      guard client != nil else { return "unconfigured" }
      if facts.lowInfo { return "low_info" }
      switch mode {
      case .backfill(let tier) where tier == .local: return "tier_local"
      case .realtime, .reanalyze: if cfg.analysis.tier == .local { return "tier_local" }
      default: break
      }
      if mode == .realtime, row.reason == "forget_rebuild", !cfg.analysis.reanalyzeAfterForget { return "forget_rebuild" }
      return nil
    }()
    if let localReason {
      try writeLocal(row, token: nil, state: .local, reason: localReason, facts: facts, inputDigest: digest, cfg: cfg, report: &report)
      return Outcome()
    }
    guard let client else { return Outcome() }

    // Tier and budget.
    let now = cfg.now()
    var tier: DigestTier
    var reason = ""
    switch mode {
    case .realtime, .reanalyze:
      let budget = try self.budget(cfg: cfg, now: now)
      if budget.fraction >= 1 {
        if row.state == .pending {
          try writeLocal(row, token: nil, state: .deferred, reason: "budget", facts: facts, inputDigest: digest, cfg: cfg, report: &report)
        }
        return Outcome()
      }
      tier = Self.stepped(cfg.analysis.tier, fraction: budget.fraction)
      if tier != cfg.analysis.tier { reason = "stepdown" }
    case .deepen:
      tier = .detailed
      reason = "deepen"
    case .backfill(let backfillTier):
      tier = backfillTier
      if backfillTier != cfg.analysis.tier { reason = "backfill" }
    }

    var input = render(source, tier: tier, cfg: cfg, client: client, rowID: row.id, placeholderImages: false)
    let reserve = input.estimatedTokens + input.limits.visibleTokens
    let limit: Int? = mode == .deepen ? Int(Double(reserve) * 1.5) + 1 : (mode.usesRealtimeBudget ? nil : cap)
    if let limit, reserve > limit { return Outcome(refused: true) }
    let spendDay = HourClock.day(containing: now, tz: cfg.tz).day
    let endpointID = client.endpoint.id
    let purpose = mode.purpose
    let token = UUID().uuidString
    let claimEpoch = try database.digestEpoch()
    guard let id = row.id,
      try database.claimDigest(
        id: id, token: token, leaseUntil: now + Self.lease(client), epoch: claimEpoch,
        reserve: (spendDay, endpointID, purpose, reserve), force: mode != .realtime)
    else { return Outcome() }
    var outcome = Outcome(called: false, reserved: reserve)

    // The claim reserved the estimate; another process may have reserved too. Over the cap, give it back.
    if mode.usesRealtimeBudget, cfg.analysis.dailyTokenCap > 0 {
      let totals = try realtimeSpend(day: spendDay)
      if totals.tokens > cfg.analysis.dailyTokenCap {
        _ = try database.releaseDigest(id: id, token: token, to: row.state, attemptsDelta: 0, lastError: nil, refund: true)
        if row.state == .pending, let fresh = try database.digest(id: id) {
          try writeLocal(fresh, token: nil, state: .deferred, reason: "budget", facts: facts, inputDigest: digest, cfg: cfg, report: &report)
        }
        return Outcome()
      }
    }

    let typed = HourInput.typedCommands(source)
    var usage = LLMUsage()
    var latency = 0
    var sent = false
    var halved = false
    var model = client.endpoint.model
    var validated: ValidatedDigest?
    func settle() -> (day: String, endpointID: String, purpose: SpendPurpose, reserved: Int, usage: LLMUsage?, costUSD: Double?, unknown: Bool) {
      (spendDay, endpointID, purpose, reserve, usage, cost(usage, cfg: cfg), false)
    }

    while validated == nil {
      if let limit, sent, Self.tokens(usage) + input.estimatedTokens + input.limits.visibleTokens > limit {
        // The retry would pass the budget confirmed for this run: the hour keeps what it had.
        _ = try database.releaseDigestSettled(id: id, token: token, to: row.state, attemptsDelta: 0, lastError: nil, spend: settle())
        outcome.refused = true
        return outcome
      }
      guard try database.renewDigestLease(id: id, token: token, until: cfg.now() + Self.lease(client)) else {
        // Deleted (Forget) or taken over: drop what we have, settle what was spent.
        try settleLost(id: id, spendDay, endpointID, purpose, reserve: reserve, usage: usage, sent: sent, inFlight: false, cfg: cfg)
        return outcome
      }
      do {
        outcome.called = true
        let request = LLMRequest(
          system: input.system, parts: input.parts, schema: input.schema, maxOutputTokens: input.limits.maxOutputTokens,
          effort: .low, cacheKey: input.cacheKey)
        sent = true
        let response = try await completeHoldingLease(client, request, id: id, token: token, cfg: cfg)
        usage = usage.adding(response.usage)
        latency += response.latencyMS
        model = response.model.isEmpty ? model : response.model
        do {
          validated = try DigestValidator.hour(response.json, facts: input.facts, input: input, tier: tier, typedCommands: typed, language: cfg.language)
        } catch {
          try itemFailure(
            row, id: id, token: token, summary: "the answer did not match the digest form", facts: facts, digest: digest,
            cfg: cfg, endpointID: endpointID, spend: settle(), report: &report)
          return outcome
        }
      } catch let error as LLMError {
        switch error {
        case .truncated where !halved:
          halved = true
          usage = usage.adding(LLMUsage(uncached: input.estimatedTokens, output: input.limits.maxOutputTokens))
          input = Self.halved(input)
          continue
        case _ where error.isItemFailure || error == .contextTooLong:
          usage = usage.adding(LLMUsage(uncached: input.estimatedTokens))
          try itemFailure(
            row, id: id, token: token, summary: error.summary, facts: facts, digest: digest, cfg: cfg, endpointID: endpointID,
            spend: settle(), report: &report)
          return outcome
        default:
          // The service's failure: the row keeps what it had and waits (plan §11.2), never blanked.
          if case .circuitOpen = error, !halved, usage == LLMUsage() {
            outcome.called = false
            _ = try database.releaseDigest(id: id, token: token, to: row.state, attemptsDelta: 0, lastError: error.summary, refund: true)
          } else if case .notConfigured = error {
            outcome.called = false
            _ = try database.releaseDigest(id: id, token: token, to: row.state, attemptsDelta: 0, lastError: error.summary, refund: true)
          } else {
            _ = try database.releaseDigestSettled(
              id: id, token: token, to: row.state, attemptsDelta: 0, lastError: error.summary, spend: settle())
          }
          report.serviceError = error.summary
          Log.understanding.error("digest call failed: \(error.summary, privacy: .public)")
          return outcome
        }
      } catch is CancellationError {
        // Interrupted: counts as an attempt; what was reserved stays counted as spent but unknown.
        _ = try database.releaseDigest(id: id, token: token, to: row.state, attemptsDelta: 1, lastError: "interrupted", refund: !sent)
        throw CancellationError()
      } catch is LeaseLost {
        // Deleted (Forget) or taken over mid-call: the call was stopped and its answer is dropped.
        try settleLost(id: id, spendDay, endpointID, purpose, reserve: reserve, usage: usage, sent: true, inFlight: true, cfg: cfg)
        return outcome
      } catch {
        _ = try database.releaseDigestSettled(
          id: id, token: token, to: row.state, attemptsDelta: 0, lastError: "network error", spend: settle())
        report.serviceError = "network error"
        return outcome
      }
    }
    guard let validated else { return outcome }

    // Write back only what still matches the hour (plan §12.4): an unrelated Forget moves the epoch but leaves the
    // input as it was; a Forget of this hour deletes the row, so the write below finds nothing.
    if try database.digestEpoch() != claimEpoch {
      let fresh = try loadSource(window, cfg: cfg, stored: stored, cache: EvidenceCache())
      let freshPlan = PeriodPlanner.plan(fresh)
      let frozen = fresh.frozen ?? PeriodPlanner.frozenReferences(fresh, plan: freshPlan)
      if fresh.captures.isEmpty || HourInput.inputDigest(fresh, plan: freshPlan, frozen: frozen) != input.inputDigest {
        _ = try database.releaseDigestSettled(id: id, token: token, to: .pending, attemptsDelta: 0, lastError: nil, spend: settle())
        return outcome
      }
    }
    let write = DigestWrite(
      state: .done, reason: reason, partial: false, tier: tier, promptVersion: DigestPrompts.version, inputDigest: input.inputDigest,
      title: validated.title, summary: validated.summary, body: validated.body.serialized(), facts: input.facts.json(),
      usedImages: input.imageCaptureIDs.count, endpointID: endpointID, model: model, usage: usage, costUSD: cost(usage, cfg: cfg),
      latencyMS: latency, lastError: nil)
    guard try database.finishDigest(id: id, token: token, write: write, spend: settle(), now: cfg.now()) else { return outcome }
    report.wroteHours += 1
    report.didWork = true
    fingerprints[row.startAt] = nil

    // §15: local captions of activities ending this hour, compare-and-set against what the call read.
    if cfg.analysis.rewritesCaptions {
      for rewrite in validated.activityRewrites where source.rewritableActivityIDs.contains(rewrite.activityID) {
        guard let activity = source.activities.first(where: { $0.id == rewrite.activityID }),
          let caption = UnderstandingEngine.written(rewrite.caption, limit: UnderstandingEngine.captionLimit), !caption.isEmpty,
          let title = UnderstandingEngine.written(rewrite.title, limit: UnderstandingEngine.nameLimit), !title.isEmpty
        else { continue }
        _ = try database.rewriteLocalCaption(
          activityID: rewrite.activityID, lastCaptureID: activity.lastCaptureID, oldCaption: activity.caption,
          oldTitle: activity.title, caption: caption, title: title, model: model, at: cfg.now())
      }
    }
    if row.state != .pending || mode != .realtime {
      try touchDay(of: row, cfg: cfg, now: cfg.now())
    }
    return outcome
  }

  /// One more failed try: back to pending, or after the third the local template, marked failed (plan §11.3).
  func itemFailure(
    _ row: PeriodDigestRow, id: Int64, token: String, summary: String, facts: HourFacts, digest: String, cfg: DigesterConfig,
    endpointID: String,
    spend: (day: String, endpointID: String, purpose: SpendPurpose, reserved: Int, usage: LLMUsage?, costUSD: Double?, unknown: Bool),
    report: inout DigestPassReport
  ) throws {
    Log.understanding.error("digest answer unusable: \(summary, privacy: .public)")
    // An explicit rewrite of a written hour that fails leaves the hour as it was.
    if [.done, .local].contains(row.state) {
      _ = try database.releaseDigestSettled(id: id, token: token, to: row.state, attemptsDelta: 0, lastError: summary, spend: spend)
      return
    }
    if row.attempts + 1 >= Self.maxAttempts {
      let local = LocalDigest.hour(facts, plan: facts.plan, language: cfg.language)
      let write = DigestWrite(
        state: .failed, reason: "attempts", tier: .local, promptVersion: DigestPrompts.version, inputDigest: digest,
        title: local.title, summary: local.summary, body: local.body.serialized(), facts: facts.json(), endpointID: endpointID,
        model: UnderstandingModels.localModel, lastError: summary)
      if try database.finishDigest(id: id, token: token, write: write, spend: spend, now: cfg.now()) {
        try database.writer.write { db in
          try db.execute(sql: "UPDATE periodDigest SET attempts = ? WHERE id = ?", arguments: [row.attempts + 1, id])
        }
        report.failed += 1
        report.didWork = true
      }
    } else {
      _ = try database.releaseDigestSettled(
        id: id, token: token, to: row.state == .running ? .pending : row.state, attemptsDelta: 1, lastError: summary, spend: spend)
    }
  }

  /// Writes the local template onto a row (claiming it first unless `token` is ours already).
  @discardableResult
  func writeLocal(
    _ row: PeriodDigestRow, token: String?, state: DigestState, reason: String, facts: HourFacts, inputDigest: String,
    cfg: DigesterConfig, endpointID: String = "", lastError: String? = nil, report: inout DigestPassReport
  ) throws -> Bool {
    guard let id = row.id else { return false }
    var claimToken = token
    if claimToken == nil {
      let fresh = UUID().uuidString
      guard
        try database.claimDigest(
          id: id, token: fresh, leaseUntil: cfg.now() + 60, epoch: try database.digestEpoch(), reserve: nil, force: true)
      else { return false }
      claimToken = fresh
    }
    let local = LocalDigest.hour(facts, plan: facts.plan, language: cfg.language)
    let write = DigestWrite(
      state: state, reason: reason, tier: .local, promptVersion: DigestPrompts.version, inputDigest: inputDigest, title: local.title,
      summary: local.summary, body: local.body.serialized(), facts: facts.json(), endpointID: endpointID,
      model: UnderstandingModels.localModel, lastError: lastError)
    guard try database.finishDigest(id: id, token: claimToken!, write: write, spend: nil, now: cfg.now()) else { return false }
    switch state {
    case .failed: report.failed += 1
    case .deferred: report.deferred += 1
    default: report.local += 1
    }
    report.didWork = true
    return true
  }

  /// The claim was lost. Taken over (its lease was reclaimed), the reclaim already counted the reservation as spent
  /// but unknown. Deleted, the reservation went with the row and is settled here: with the usage known so far, or,
  /// for a call stopped in flight, as spent but unknown.
  func settleLost(
    id: Int64, _ day: String, _ endpointID: String, _ purpose: SpendPurpose, reserve: Int, usage: LLMUsage, sent: Bool, inFlight: Bool,
    cfg: DigesterConfig
  ) throws {
    guard try database.digest(id: id) == nil else { return }
    if inFlight {
      try database.writer.write { db in
        try AppDatabase.settleSpend(
          db, day: day, endpointID: endpointID, purpose: purpose.rawValue, reserved: reserve, usage: nil, costUSD: nil, unknown: true)
      }
      return
    }
    try settleOrphan(day, endpointID, purpose, reserve: reserve, usage: usage, sent: sent, cfg: cfg)
  }

  /// The row was deleted under the call: its reservation went with it, so the spend row is settled here.
  func settleOrphan(_ day: String, _ endpointID: String, _ purpose: SpendPurpose, reserve: Int, usage: LLMUsage, sent: Bool, cfg: DigesterConfig) throws {
    try database.writer.write { db in
      if sent {
        try AppDatabase.settleSpend(
          db, day: day, endpointID: endpointID, purpose: purpose.rawValue, reserved: reserve, usage: usage, costUSD: cost(usage, cfg: cfg),
          unknown: false)
      } else {
        try db.execute(
          sql: """
            UPDATE modelSpend SET calls = MAX(0, calls - 1), reservedTokens = MAX(0, reservedTokens - ?)
            WHERE day = ? AND endpointID = ? AND purpose = ?
            """, arguments: [reserve, day, endpointID, purpose.rawValue])
      }
    }
  }

  // MARK: - Days

  enum DayWant { case final, refresh, stale, complete }

  struct DayMeta: Codable {
    var calls = 0
    var refreshes = 0
    var final = false
    /// Sealed hours when the day was last written.
    var hours = 0
  }

  static func dayMetaKey(_ day: String) -> String { "digest.day.\(day)" }

  func dayMeta(_ day: String) throws -> DayMeta {
    guard let text = try database.meta(Self.dayMetaKey(day)), let meta = try? JSONDecoder().decode(DayMeta.self, from: Data(text.utf8))
    else { return DayMeta() }
    return meta
  }

  func saveDayMeta(_ day: String, _ meta: DayMeta) throws {
    let data = try JSONEncoder().encode(meta)
    try database.setMeta(Self.dayMetaKey(day), String(decoding: data, as: UTF8.self))
  }

  /// The day digest of the local day containing `t` (plan §6.5): the final one after 04:00 the next day, at most two
  /// refreshes of today (after 12:00 and 18:00, each with three new hours), a stale one once its hours have settled
  /// for 30 minutes; at most four model calls a day, local templates past that or without a model.
  func processDay(
    containing t: Double, cfg: DigesterConfig, now: Double, client: (any LLMClient)?, purpose: SpendPurpose, cache: EvidenceCache,
    report: inout DigestPassReport
  ) async throws {
    let day = HourClock.day(containing: t, tz: cfg.tz)
    let hours = try database.digests(level: .hour, from: day.start, to: day.end).filter { $0.startAt >= day.start }
    guard !hours.isEmpty else { return }
    let existing = try database.digest(level: .day, startAt: day.start)
    if existing?.state == .running { return }
    var meta = try dayMeta(day.day)
    let isToday = now < day.end
    let finalAt = day.end + Self.finalDelay
    let complete = hours.allSatisfy { [.done, .local, .stale].contains($0.state) }

    var want: DayWant?
    if !isToday, now >= finalAt, !meta.final || existing == nil {
      want = .final
    } else if existing?.state == .stale, now - (dayTouched[day.start] ?? 0) >= Self.staleMerge {
      want = .stale
    } else if existing?.state == .deferred || existing?.state == .pending {
      want = isToday ? .refresh : (now >= finalAt ? .final : nil)
    } else if meta.final, existing?.partial == true, complete, now >= finalAt {
      want = .complete
    } else if isToday, cfg.analysis.refreshesTodayDigest {
      let hour = HourClock.calendar(cfg.tz).component(.hour, from: Date(timeIntervalSince1970: now))
      let slot = hour >= 18 ? 2 : (hour >= 12 ? 1 : 0)
      if meta.refreshes < slot, hours.count - meta.hours >= Self.refreshNewHours { want = .refresh }
    }
    if purpose == .backfill, !isToday, existing == nil || existing?.partial == true || existing?.state == .stale { want = want ?? .final }
    guard let want else { return }

    let views = hours.map { Self.view($0, language: cfg.language) }
    let partial = isToday || !hours.allSatisfy { [.done, .local, .stale].contains($0.state) }
    let window = HourWindow(
      start: day.start, end: day.end, day: day.day, tzID: cfg.tz.identifier,
      tzOffset: cfg.tz.secondsFromGMT(for: Date(timeIntervalSince1970: day.start)))
    let hourFacts = hours.compactMap { HourFacts.decode($0.facts) }
    let facts = DayInput.facts(day: day.day, hours: views, hourFacts: hourFacts).json()
    let input = DayInput.render(day: day.day, hours: views, language: cfg.language, timeZone: cfg.tz)

    func shell() throws -> PeriodDigestRow {
      try existing
        ?? database.upsertDigestShell(
          level: .day, window: window, tier: cfg.analysis.tier, state: .pending, reason: "", promptVersion: DigestPrompts.version,
          inputDigest: input.inputDigest, facts: facts, now: now)
    }
    func writeLocalDay(state: DigestState, reason: String) throws {
      let row = try shell()
      guard let id = row.id else { return }
      let token = UUID().uuidString
      guard try database.claimDigest(id: id, token: token, leaseUntil: now + 60, epoch: try database.digestEpoch(), reserve: nil, force: true)
      else { return }
      let local = LocalDigest.day(views, language: cfg.language)
      let write = DigestWrite(
        state: state, reason: reason, partial: partial, tier: .local, promptVersion: DigestPrompts.version, inputDigest: input.inputDigest,
        title: local.title, summary: local.summary, body: local.body.serialized(), facts: facts, model: UnderstandingModels.localModel)
      guard try database.finishDigest(id: id, token: token, write: write, spend: nil, now: cfg.now()) else { return }
      if state == .deferred { report.deferred += 1 } else { report.local += 1 }
      report.didWork = true
      if want == .final { meta.final = true }
      if want == .refresh { meta.refreshes += 1 }
      meta.hours = hours.count
      try saveDayMeta(day.day, meta)
    }

    guard let client, cfg.analysis.tier != .local else {
      try writeLocalDay(state: .local, reason: client == nil ? "unconfigured" : "tier_local")
      return
    }
    if meta.calls >= Self.dayCallCap {
      // Past the day's cap: only marked stale locally, until someone asks for a rewrite.
      if want == .final, existing == nil { try writeLocalDay(state: .local, reason: "cap") }
      return
    }
    if purpose == .day {
      let budget = try self.budget(cfg: cfg, now: now)
      if budget.fraction >= 1 {
        if existing == nil || existing?.state == .pending { try writeLocalDay(state: .deferred, reason: "budget") }
        return
      }
    }

    let row = try shell()
    guard let id = row.id else { return }
    let reserve = input.estimatedTokens + input.limits.visibleTokens
    let spendDay = HourClock.day(containing: now, tz: cfg.tz).day
    let endpointID = client.endpoint.id
    let token = UUID().uuidString
    let claimEpoch = try database.digestEpoch()
    guard
      try database.claimDigest(
        id: id, token: token, leaseUntil: now + Self.lease(client), epoch: claimEpoch, reserve: (spendDay, endpointID, purpose, reserve),
        force: true)
    else { return }
    if purpose == .day, cfg.analysis.dailyTokenCap > 0, try realtimeSpend(day: spendDay).tokens > cfg.analysis.dailyTokenCap {
      _ = try database.releaseDigest(id: id, token: token, to: row.state, attemptsDelta: 0, lastError: nil, refund: true)
      return
    }
    meta.calls += 1
    try saveDayMeta(day.day, meta)
    var usage = LLMUsage()
    let settle = { (usage: LLMUsage) in
      (day: spendDay, endpointID: endpointID, purpose: purpose, reserved: reserve, usage: Optional(usage), costUSD: self.cost(usage, cfg: cfg), unknown: false)
    }
    do {
      let response = try await completeHoldingLease(
        client,
        LLMRequest(
          system: input.system, parts: input.parts, schema: input.schema, maxOutputTokens: input.limits.maxOutputTokens, effort: .low,
          cacheKey: input.cacheKey), id: id, token: token, cfg: cfg)
      usage = response.usage
      let validated: ValidatedDigest
      do {
        validated = try DigestValidator.day(response.json, hours: views)
      } catch {
        try dayFailure(row, id: id, token: token, summary: "the answer did not match the digest form", views: views, partial: partial, facts: facts, input: input, cfg: cfg, endpointID: endpointID, spend: settle(usage), report: &report)
        return
      }
      let write = DigestWrite(
        state: .done, reason: "", partial: partial, tier: cfg.analysis.tier, promptVersion: DigestPrompts.version,
        inputDigest: input.inputDigest, title: validated.title, summary: validated.summary, body: validated.body.serialized(),
        facts: facts, endpointID: endpointID, model: response.model.isEmpty ? client.endpoint.model : response.model, usage: usage,
        costUSD: cost(usage, cfg: cfg), latencyMS: response.latencyMS)
      guard try database.finishDigest(id: id, token: token, write: write, spend: settle(usage), now: cfg.now()) else { return }
      report.wroteDays += 1
      report.didWork = true
      if want == .final { meta.final = true }
      if want == .refresh { meta.refreshes += 1 }
      meta.hours = hours.count
      try saveDayMeta(day.day, meta)
      dayTouched[day.start] = nil
    } catch let error as LLMError {
      if error.isItemFailure || error == .contextTooLong {
        usage = usage.adding(LLMUsage(uncached: input.estimatedTokens))
        try dayFailure(row, id: id, token: token, summary: error.summary, views: views, partial: partial, facts: facts, input: input, cfg: cfg, endpointID: endpointID, spend: settle(usage), report: &report)
      } else {
        let noSend: Bool = {
          if case .circuitOpen = error { return true }
          return error == .notConfigured
        }()
        if noSend {
          meta.calls = max(0, meta.calls - 1)
          try saveDayMeta(day.day, meta)
          _ = try database.releaseDigest(id: id, token: token, to: row.state, attemptsDelta: 0, lastError: error.summary, refund: true)
        } else {
          _ = try database.releaseDigestSettled(id: id, token: token, to: row.state, attemptsDelta: 0, lastError: error.summary, spend: settle(usage))
        }
        report.serviceError = error.summary
      }
    } catch is LeaseLost {
      try settleLost(id: id, spendDay, endpointID, purpose, reserve: reserve, usage: usage, sent: true, inFlight: true, cfg: cfg)
    } catch is CancellationError {
      _ = try database.releaseDigest(id: id, token: token, to: row.state, attemptsDelta: 0, lastError: "interrupted", refund: false)
      throw CancellationError()
    }
  }

  func dayFailure(
    _ row: PeriodDigestRow, id: Int64, token: String, summary: String, views: [DigestRecordView], partial: Bool, facts: String,
    input: RenderedInput, cfg: DigesterConfig, endpointID: String,
    spend: (day: String, endpointID: String, purpose: SpendPurpose, reserved: Int, usage: LLMUsage?, costUSD: Double?, unknown: Bool),
    report: inout DigestPassReport
  ) throws {
    if row.attempts + 1 >= Self.maxAttempts {
      let local = LocalDigest.day(views, language: cfg.language)
      let write = DigestWrite(
        state: .failed, reason: "attempts", partial: partial, tier: .local, promptVersion: DigestPrompts.version,
        inputDigest: input.inputDigest, title: local.title, summary: local.summary, body: local.body.serialized(), facts: facts,
        endpointID: endpointID, model: UnderstandingModels.localModel, lastError: summary)
      if try database.finishDigest(id: id, token: token, write: write, spend: spend, now: cfg.now()) {
        try database.writer.write { db in
          try db.execute(sql: "UPDATE periodDigest SET attempts = ? WHERE id = ?", arguments: [row.attempts + 1, id])
        }
        report.failed += 1
        report.didWork = true
      }
    } else {
      _ = try database.releaseDigestSettled(
        id: id, token: token, to: [.done, .local, .failed, .stale].contains(row.state) ? .stale : .pending, attemptsDelta: 1,
        lastError: summary, spend: spend)
    }
  }

  /// An hour row of a day was rewritten: its day digest is stale, refreshed once changes settle.
  func touchDay(of row: PeriodDigestRow, cfg: DigesterConfig, now: Double) throws {
    let day = HourClock.day(containing: row.startAt, tz: Self.window(of: row).timeZone)
    try database.markDigestsStale(level: .day, from: day.start, to: day.end)
    dayTouched[day.start] = now
  }

  /// An hour row as the day call reads it; a row without its own text shows the local template.
  static func view(_ row: PeriodDigestRow, language: AppLanguage) -> DigestRecordView {
    let waiting = [DigestState.pending, .running, .failed, .deferred].contains(row.state)
    if let title = row.title {
      return DigestRecordView(
        start: row.startAt, end: row.endAt, title: title, summary: row.summary ?? "", body: row.body.flatMap { try? JSONValue.parse($0) },
        isLocal: waiting || row.model == UnderstandingModels.localModel)
    }
    let facts = HourFacts.decode(row.facts) ?? .empty
    let template = LocalDigest.hour(facts, plan: facts.plan, language: language)
    return DigestRecordView(start: row.startAt, end: row.endAt, title: template.title, summary: template.summary, body: template.body, isLocal: true)
  }

  // MARK: - Budget

  struct Budget {
    var fraction: Double
  }

  /// Today's realtime spend (hour, day and repair calls; backfill and deepen have their own budget).
  func realtimeSpend(day: String) throws -> SpendTotals {
    try database.reader.read { db in
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT COALESCE(SUM(calls), 0) AS calls, COALESCE(SUM(reservedTokens), 0) AS reserved,
            COALESCE(SUM(inputTokens), 0) AS input, COALESCE(SUM(cacheReadTokens), 0) AS cacheRead,
            COALESCE(SUM(cacheWriteTokens), 0) AS cacheWrite, COALESCE(SUM(outputTokens), 0) AS output,
            COALESCE(SUM(reasoningTokens), 0) AS reasoning, COALESCE(SUM(costUSD), 0) AS cost,
            COALESCE(SUM(unknownSpendCalls), 0) AS unknownCalls
          FROM modelSpend WHERE day = ? AND purpose IN ('hour', 'day', 'repair')
          """, arguments: [day])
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

  func budget(cfg: DigesterConfig, now: Double) throws -> Budget {
    let totals = try realtimeSpend(day: HourClock.day(containing: now, tz: cfg.tz).day)
    var fraction = cfg.analysis.dailyTokenCap > 0 ? Double(totals.tokens) / Double(cfg.analysis.dailyTokenCap) : 0
    if let usd = cfg.analysis.dailyUSDCap, usd > 0 { fraction = max(fraction, totals.costUSD / usd) }
    return Budget(fraction: fraction)
  }

  /// One tier down at 80% of the day's budget, two at 90%, never below lean (plan §9.4).
  static func stepped(_ base: DigestTier, fraction: Double) -> DigestTier {
    let steps = fraction >= 0.9 ? 2 : (fraction >= 0.8 ? 1 : 0)
    var tier = base
    for _ in 0..<steps {
      switch tier {
      case .detailed: tier = .standard
      case .standard: tier = .lean
      case .lean, .local: break
      }
    }
    return tier
  }

  static func rank(_ tier: DigestTier) -> Int {
    switch tier {
    case .local: 0
    case .lean: 1
    case .standard: 2
    case .detailed: 3
    }
  }

  /// Typical visible output of an hour call (plan §9.1), for estimates.
  static func typicalOutput(_ tier: DigestTier) -> Int {
    switch tier {
    case .local: 0
    case .lean: 700
    case .standard: 2_000
    case .detailed: 3_500
    }
  }

  static let typicalDayOutput = 1_200

  func cost(_ usage: LLMUsage, cfg: DigesterConfig) -> Double? {
    Pricing.costUSD(usage, inputPerMTok: cfg.analysis.inputPricePerMTok, outputPerMTok: cfg.analysis.outputPricePerMTok)
  }

  /// A lease long enough for one call with the service's own retries and fallbacks; renewed before each of ours, and
  /// by a heartbeat while a call is in flight (one call may retry and wait out `Retry-After` past any fixed lease).
  static func lease(_ client: any LLMClient) -> Double { client.endpoint.timeout * 2 + 30 }

  /// How often the heartbeat renews: a quarter of the lease, so two missed beats still leave time.
  var heartbeatInterval: Double?
  func setHeartbeatInterval(_ seconds: Double?) { heartbeatInterval = seconds }

  /// The claim was lost while a call was in flight; the call was cancelled and its answer is dropped.
  struct LeaseLost: Error {}

  /// Sends `request` while a heartbeat renews the row's lease. A renewal that finds the row deleted or taken over
  /// cancels the call and throws `LeaseLost`.
  func completeHoldingLease(
    _ client: any LLMClient, _ request: LLMRequest, id: Int64, token: String, cfg: DigesterConfig
  ) async throws -> LLMResponse {
    let database = self.database
    let lease = Self.lease(client)
    let interval = max(0.01, heartbeatInterval ?? lease / 4)
    let now = cfg.now
    return try await withThrowingTaskGroup(of: LLMResponse?.self) { group in
      group.addTask { try await client.complete(request) }
      group.addTask {
        while true {
          try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
          guard try database.renewDigestLease(id: id, token: token, until: now() + lease) else { throw LeaseLost() }
        }
      }
      defer { group.cancelAll() }
      while let result = try await group.next() {
        if let response = result { return response }
      }
      throw CancellationError()
    }
  }

  static func tokens(_ usage: LLMUsage) -> Int {
    (usage.uncached ?? 0) + (usage.cacheRead ?? 0) + (usage.cacheWrite ?? 0) + (usage.output ?? 0)
  }

  // MARK: - Input

  /// Rendered at `tier`: screenshots only per plan §7.6 (detailed tier, Settings allow it, not Text-only mode, the
  /// model reads them, at most 20 a day of history) and never a frame whose text held a key or a card number.
  func render(
    _ source: HourSource, tier: DigestTier, cfg: DigesterConfig, client: (any LLMClient)?, rowID: Int64?, placeholderImages: Bool
  ) -> RenderedInput {
    let readsImages = client?.readsImages ?? false
    let wantsImages = tier == .detailed && cfg.analysis.sendsImages && !cfg.textOnly && (readsImages || placeholderImages)
    var remaining = 0
    if wantsImages {
      let used = (try? imagesUsed(day: source.window.day, excluding: rowID)) ?? Self.imagesPerDay
      remaining = max(0, Self.imagesPerDay - used)
    }
    let captures = Dictionary(source.captures.map { ($0.capture.id, $0.capture) }, uniquingKeysWith: { a, _ in a })
    let database = self.database
    let location = cfg.location
    return HourInput.render(
      source, tier: tier, language: cfg.language, endpointIsLocal: client?.endpoint.isLocal ?? false, chatPolicy: cfg.analysis.chatPolicy,
      sendsImages: cfg.analysis.sendsImages, textOnly: cfg.textOnly, readsImages: readsImages || placeholderImages
    ) { id in
      guard wantsImages, !cfg.textOnly, remaining > 0, let capture = captures[id] else { return nil }
      let image: Data?
      if placeholderImages {
        image = Self.allowsImage(capture, database: database) ? Data() : nil
      } else {
        image = location.flatMap { Self.modelImage(capture, database: database, location: $0) }
      }
      guard let image else { return nil }
      remaining -= 1
      return image
    }
  }

  func imagesUsed(day: String, excluding id: Int64?) throws -> Int {
    try database.reader.read { db in
      try Int.fetchOne(
        db, sql: "SELECT COALESCE(SUM(usedImages), 0) FROM periodDigest WHERE level = 'hour' AND day = ? AND id IS NOT ?",
        arguments: [day, id]) ?? 0
    }
  }

  /// Whether a frame may go to a model: OCR done, and no key or card number in its text.
  nonisolated static func allowsImage(_ capture: Capture, database: AppDatabase) -> Bool {
    guard let text = try? database.screenText(captureID: capture.id) else { return false }
    return !UnderstandingEngine.hadSecret(text)
  }

  /// The JPEG a model sees for a capture (a duplicate shows the frame it repeats), or nil.
  nonisolated static func modelImage(_ capture: Capture, database: AppDatabase, location: StoreLocation) -> Data? {
    var frame = capture
    if frame.framePath == nil, let original = frame.duplicateOf, let source = try? database.capture(id: original) { frame = source }
    guard frame.ocrState == .done, let path = frame.framePath else { return nil }
    let url = location.url(path)
    guard FileManager.default.fileExists(atPath: url.path), allowsImage(frame, database: database), allowsImage(capture, database: database)
    else { return nil }
    return try? FrameEncoder.modelJPEG(from: url)
  }

  /// The input asked again after a cut-off answer: every array cap halved, the output limit unchanged (plan §11.3).
  static func halved(_ input: RenderedInput) -> RenderedInput {
    var input = input
    var l = input.limits
    l.hourThreads = max(1, l.hourThreads / 2)
    l.outcomes = max(1, l.outcomes / 2)
    l.open = l.open / 2
    l.leafThreads = l.leafThreads / 2
    l.artifacts = l.artifacts / 2
    l.people = l.people / 2
    l.dayThreads = max(1, l.dayThreads / 2)
    l.dayOpenLoops = l.dayOpenLoops / 2
    input.limits = l
    input.parts.append(
      .text(
        "The previous answer was cut off. Write less: hour threads ≤\(l.hourThreads), outcomes ≤\(l.outcomes), open ≤\(l.open); "
          + "per leaf threads ≤\(l.leafThreads), artifacts ≤\(l.artifacts), people ≤\(l.people)."))
    return input
  }

  // MARK: - Loading

  /// Evidence loaded once per pass: earlier hours' text is read by every later hour of the day.
  final class EvidenceCache {
    var items: [String: CaptureEvidence] = [:]
  }

  func captureIDs(_ window: HourWindow) throws -> [String] {
    try database.reader.read { db in
      try String.fetchAll(
        db, sql: "SELECT id FROM capture WHERE isFocusedDisplay = 1 AND at >= ? AND at < ? ORDER BY at", arguments: [window.start, window.end])
    }
  }

  func focusedCaptures(_ from: Double, _ to: Double) throws -> [Capture] {
    try database.reader.read { db in
      try Capture.fetchAll(db, sql: "SELECT * FROM capture WHERE isFocusedDisplay = 1 AND at >= ? AND at < ? ORDER BY at", arguments: [from, to])
    }
  }

  /// Captures with the merged reading order (accessibility text, then OCR lines it does not cover), already scrubbed.
  func evidence(_ captures: [Capture], cache: EvidenceCache) throws -> [CaptureEvidence] {
    let missing = captures.filter { cache.items[$0.id] == nil }
    if !missing.isEmpty {
      let loaded = try database.reader.read { db in
        try missing.map { capture in
          let evidence = CaptureEvidence(capture: capture, lines: try AppDatabase.ocrLines(db, captureID: capture.id))
          return UnderstandingEngine.merging(evidence, ax: try AppDatabase.axLines(db, captureID: capture.id))
        }
      }
      for item in loaded { cache.items[item.capture.id] = item }
    }
    return captures.compactMap { cache.items[$0.id] }
  }

  /// Everything the planner needs about one hour. With `stored` facts whose capture set still matches, the sealed
  /// partition and frozen references are reused, and earlier hours are not read at all.
  func loadSource(
    _ window: HourWindow, cfg: DigesterConfig, stored: HourFacts?, cache: EvidenceCache, references: Bool = true
  ) throws -> HourSource {
    let captures = try evidence(focusedCaptures(window.start, window.end), cache: cache)
    let markers = try database.markers(from: window.start - 0.001, to: window.end)
      .filter { $0.at >= window.start && $0.at < window.end }
      .map { (at: $0.at, kind: $0.kind) }
    let activities = try database.activities(from: window.start, to: window.end)
    var threads: [ActivityThread] = []
    var seen: Set<Int64> = []
    for id in activities.compactMap(\.threadID) {
      guard let thread = try resolvedThread(id), let threadID = thread.id, seen.insert(threadID).inserted else { continue }
      threads.append(thread)
    }
    for thread in try database.liveThreads(now: window.end, days: 30, limit: 12) {
      guard let id = thread.id, seen.insert(id).inserted else { continue }
      threads.append(thread)
    }
    let previousStart = window.start - 3_600
    var previousNames: [String] = []
    for activity in try database.activities(from: previousStart, to: window.start) {
      guard let id = activity.threadID, let thread = try resolvedThread(id), !previousNames.contains(thread.name) else { continue }
      previousNames.append(thread.name)
    }

    let hash = PeriodPlanner.captureIDsHash(captures)
    var frozen: FrozenReferences?
    var sealedPlan: HourPlan?
    if let stored, stored.plan.captureIDsHash == hash, !stored.frozen.salt.isEmpty {
      frozen = stored.frozen
      sealedPlan = stored.plan
    }
    var previous: [CaptureEvidence] = []
    var earlier: [CaptureEvidence] = []
    if frozen == nil {
      if references {
        let dayStart = HourClock.day(containing: window.start, tz: window.timeZone).start
        let before = try evidence(focusedCaptures(min(dayStart, previousStart), window.start), cache: cache)
        previous = before.filter { $0.capture.at >= previousStart }
        earlier = before.filter { $0.capture.at >= dayStart }
      } else {
        frozen = FrozenReferences(salt: PeriodPlanner.salt(window, captureIDsHash: hash), previousHour: [], chrome: [])
      }
    }

    var rewritable: Set<Int64> = []
    if cfg.analysis.rewritesCaptions {
      for activity in activities {
        guard let id = activity.id, !activity.isOpen, activity.caption != nil, activity.endAt >= window.start, activity.endAt < window.end
        else { continue }
        if try database.latestCaptionModel(activityID: id) == UnderstandingModels.localModel { rewritable.insert(id) }
      }
    }

    return HourSource(
      window: window, captures: captures,
      typingCaptureIDs: Set(captures.filter { $0.capture.trigger == .typing }.map(\.capture.id)), markers: markers,
      activities: activities, threads: threads, previousHourThreadNames: previousNames, previousHourCaptures: previous,
      earlierTodayCaptures: earlier, excludedBundleIDs: cfg.excludedBundleIDs, excludedDomains: cfg.excludedDomains,
      frozen: frozen, sealedPlan: sealedPlan, rewritableActivityIDs: rewritable)
  }

  /// A thread, or the one it was merged into.
  func resolvedThread(_ id: Int64) throws -> ActivityThread? {
    var seen: Set<Int64> = []
    var current = try database.thread(id: id)
    while let thread = current, let next = thread.mergedInto, seen.insert(next).inserted {
      current = try database.thread(id: next)
    }
    return current
  }

  func rowForExplicitAction(hourStart: Double, cfg: DigesterConfig, cache: EvidenceCache) throws -> PeriodDigestRow? {
    if let row = try database.digest(level: .hour, startAt: hourStart) { return row }
    let window = HourClock.hour(containing: hourStart, tz: cfg.tz)
    var report = DigestPassReport()
    return try sealHour(window, cfg: cfg, reason: "", cache: cache, now: cfg.now(), report: &report)
  }

  func rethrowServiceError(_ report: DigestPassReport) throws {
    if let error = report.serviceError { throw DigestError.service(error) }
  }

  // MARK: - Time

  static func window(of row: PeriodDigestRow) -> HourWindow {
    HourWindow(start: row.startAt, end: row.endAt, day: row.day, tzID: row.tzID, tzOffset: row.tzOffset)
  }

  /// The local hours from the one containing `from` until `to`.
  static func windows(from: Double, to: Double, tz: TimeZone) -> [HourWindow] {
    var result: [HourWindow] = []
    var cursor = from
    var previousEnd: Double?
    while cursor < to, result.count < 24 * 400 {
      let window = HourClock.hour(containing: cursor, tz: tz, notBefore: previousEnd)
      guard window.end > cursor else { break }
      result.append(window)
      previousEnd = window.end
      cursor = window.end
    }
    return result
  }
}

/// A failure an explicit action (deepen, re-analyse) reports; its text names no part of a request.
public enum DigestError: Error, Sendable, CustomStringConvertible {
  case service(String)

  public var description: String {
    switch self {
    case .service(let summary): summary
    }
  }
}

// MARK: - Status

/// The digest pipeline's state from the database alone. Reads only, so it works on the MCP server's read-only
/// connection, and on a store from before the digest tables (everything empty).
public enum DigestStatusReader {
  public static func status(database: AppDatabase, analysis: AnalysisSettings, configured: Bool, now: Double, tz: TimeZone) throws -> DigestStatus {
    var status = DigestStatus(
      state: "off", tier: analysis.tier, hourRetentionDays: analysis.hourRetentionDays, dayRetentionDays: analysis.dayRetentionDays)
    guard analysis.enabled || configured else { return status }
    status.state = configured ? "running" : "unconfigured"
    status.model = configured && !analysis.model.isEmpty ? analysis.model : nil
    let hasTables = try database.reader.read { db in
      let digests = try db.tableExists("periodDigest")
      let spend = try db.tableExists("modelSpend")
      return digests && spend
    }
    guard hasTables else { return status }
    let today = HourClock.day(containing: now, tz: tz)
    let summary = try database.reader.read { db -> (through: Double?, pending: [[Double]], stale: Int, failed: Int, error: String?, running: Bool) in
      let through = try Double.fetchOne(
        db,
        sql: "SELECT MAX(endAt) FROM periodDigest WHERE level = 'hour' AND state IN ('done', 'local', 'failed', 'deferred', 'stale')")
      let waiting = try Row.fetchAll(
        db, sql: "SELECT startAt, endAt FROM periodDigest WHERE level = 'hour' AND state IN ('pending', 'running') ORDER BY startAt")
      var ranges: [[Double]] = []
      for row in waiting {
        let start: Double = row["startAt"]
        let end: Double = row["endAt"]
        if let last = ranges.last, abs(last[1] - start) < 1 {
          ranges[ranges.count - 1][1] = end
        } else {
          ranges.append([start, end])
        }
      }
      let stale = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM periodDigest WHERE state = 'stale'") ?? 0
      let failed =
        try Int.fetchOne(
          db, sql: "SELECT COUNT(*) FROM periodDigest WHERE level = 'hour' AND state = 'failed' AND startAt >= ? AND startAt < ?",
          arguments: [today.start, today.end]) ?? 0
      let error = try String.fetchOne(
        db,
        sql: """
          SELECT lastError FROM periodDigest WHERE state IN ('pending', 'stale', 'deferred') AND lastError IS NOT NULL
            AND endAt >= ? ORDER BY endAt DESC LIMIT 1
          """, arguments: [now - 86_400])
      let running = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM periodDigest WHERE state = 'running'") ?? 0
      return (through, ranges, stale, failed, error, running > 0)
    }
    status.summarizedThrough = summary.through
    status.pendingRanges = summary.pending
    status.stale = summary.stale
    status.failedToday = summary.failed
    status.lastError = summary.error
    if let through = summary.through { status.lagMinutes = max(0, Int((now - through) / 60)) }
    let spend = try database.spend(day: today.day)
    status.spendToday = spend
    guard configured else { return status }
    let realtime = try database.reader.read { db -> (tokens: Int, costUSD: Double) in
      let row = try Row.fetchOne(
        db,
        sql: """
          SELECT COALESCE(SUM(COALESCE(inputTokens, 0) + COALESCE(cacheReadTokens, 0) + COALESCE(cacheWriteTokens, 0)
            + COALESCE(outputTokens, 0) + reservedTokens), 0) AS tokens, COALESCE(SUM(COALESCE(costUSD, 0)), 0) AS cost
          FROM modelSpend WHERE day = ? AND purpose IN ('hour', 'day', 'repair')
          """, arguments: [today.day])
      return (row?["tokens"] ?? 0, row?["cost"] ?? 0)
    }
    let overTokens = analysis.dailyTokenCap > 0 && realtime.tokens >= analysis.dailyTokenCap
    let overUSD = (analysis.dailyUSDCap ?? 0) > 0 && realtime.costUSD >= (analysis.dailyUSDCap ?? 0)
    if overTokens || overUSD {
      status.state = "budget"
    } else if summary.error != nil {
      status.state = "failing"
    } else if let lag = status.lagMinutes, lag > 90, !summary.pending.isEmpty {
      status.state = "behind"
    }
    return status
  }
}

// MARK: - Store helpers

extension AppDatabase {
  /// `releaseDigest` for a call whose usage is known: the spend row is settled with it instead of being counted as
  /// spent-but-unknown.
  func releaseDigestSettled(
    id: Int64, token: String, to state: DigestState, attemptsDelta: Int, lastError: String?,
    spend: (day: String, endpointID: String, purpose: SpendPurpose, reserved: Int, usage: LLMUsage?, costUSD: Double?, unknown: Bool)
  ) throws -> Bool {
    try writer.write { db in
      try Self.settleSpend(
        db, day: spend.day, endpointID: spend.endpointID, purpose: spend.purpose.rawValue, reserved: spend.reserved, usage: spend.usage,
        costUSD: spend.costUSD, unknown: spend.unknown)
      try db.execute(
        sql: """
          UPDATE periodDigest SET state = ?, attempts = attempts + ?, lastError = ?, claimToken = NULL, leaseUntil = NULL,
            reservation = NULL
          WHERE id = ? AND claimToken = ?
          """, arguments: [state.rawValue, attemptsDelta, lastError, id, token])
      return db.changesCount == 1
    }
  }
}
