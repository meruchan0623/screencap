import Foundation
import GRDB
import Testing

@testable import ScreencapCore

/// Period digests written straight into a store, with invented data. Times are UTC: day 1 is [0, 86 400), its hours
/// [3600 × n, 3600 × (n + 1)).
enum DigestFixture {
  static func hour(_ n: Int) -> HourWindow {
    let start = Double(n) * 3600
    return HourWindow(start: start, end: start + 3600, day: day(of: start), tzID: "UTC", tzOffset: 0)
  }

  static func day(_ n: Int) -> HourWindow {
    let start = Double(n) * 86_400
    return HourWindow(start: start, end: start + 86_400, day: day(of: start), tzID: "UTC", tzOffset: 0)
  }

  static func day(of at: Double) -> String { TimeFormatter(timeZone: TimeZone(identifier: "UTC")!).day(at) }

  static func facts(bundleIDs: [String] = [], hosts: [String] = []) -> String {
    let object: [String: Any] = ["bundleIDs": bundleIDs, "hosts": hosts, "captureIDs": []]
    return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
  }

  /// A row written as the digester writes one: shell, claim, finish.
  @discardableResult
  static func written(
    _ database: AppDatabase, _ level: DigestLevel = .hour, _ window: HourWindow, title: String, summary: String = "",
    body: String = #"{"hour":{"topics":[]}}"#, facts: String = facts(), token: String = UUID().uuidString
  ) throws -> PeriodDigestRow {
    let shell = try database.upsertDigestShell(
      level: level, window: window, tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
      facts: facts, now: 1)
    let id = try #require(shell.id)
    #expect(try database.claimDigest(id: id, token: token, leaseUntil: 1_000_000, epoch: try database.digestEpoch(), reserve: nil, force: true))
    #expect(
      try database.finishDigest(
        id: id, token: token,
        write: DigestWrite(
          state: .done, tier: .standard, promptVersion: 1, inputDigest: "in", title: title, summary: summary, body: body,
          facts: facts, endpointID: "e1", model: "model-a"),
        spend: nil))
    return try #require(try database.digest(id: id))
  }

  static func capture(
    _ database: AppDatabase, _ id: String, at: Double, bundleID: String = "app.Notes", host: String? = nil,
    duplicateOf: String? = nil
  ) throws {
    try database.insert(
      Capture(
        id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
        context: ForegroundContext(bundleID: bundleID, appName: "Notes", windowTitle: "Kyoto trip", urlHost: host),
        framePath: nil, thumbPath: nil, pixelWidth: 1, pixelHeight: 1, dHash: 0, duplicateOf: duplicateOf,
        ocrState: duplicateOf == nil ? .done : .notNeeded))
  }

  static func count(_ database: AppDatabase, _ sql: String) throws -> Int {
    try database.reader.read { db in try Int.fetchOne(db, sql: sql) ?? 0 }
  }
}

@Suite struct DigestStoreTests {
  typealias F = DigestFixture

  @Test func theMigrationCreatesTheTables() throws {
    let (_, database) = try temporaryStore()
    let tables = try database.reader.read { db in
      try Row.fetchAll(db, sql: "SELECT name, sql FROM sqlite_master WHERE name IN ('periodDigest', 'digestSearch', 'modelSpend')")
    }
    #expect(Set(tables.map { $0["name"] as String }) == ["periodDigest", "digestSearch", "modelSpend"])
    let spend = try #require(tables.first { ($0["name"] as String) == "modelSpend" })
    #expect((spend["sql"] as String).contains("WITHOUT ROWID"))
    #expect(try database.digestEpoch() == 0)
  }

  @Test func anUpsertKeepsTheIDAndTheSearchIndexFollowsRewrites() throws {
    let (_, database) = try temporaryStore()
    let first = try database.upsertDigestShell(
      level: .hour, window: F.hour(1), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
      facts: F.facts(bundleIDs: ["app.Notes"]), now: 1)
    let again = try database.upsertDigestShell(
      level: .hour, window: F.hour(1), tier: .lean, state: .local, reason: "unconfigured", promptVersion: 2, inputDigest: "other",
      facts: F.facts(bundleIDs: ["app.Mail"]), now: 2)
    #expect(again.id == first.id)
    #expect(again.state == .pending && again.tier == .standard && again.inputDigest == "in")
    #expect(again.facts.contains("app.Mail"))

    let written = try F.written(database, .hour, F.hour(1), title: "Planned the Kyoto trip")
    #expect(written.id == first.id && written.state == .done && written.claimToken == nil)
    #expect(try database.searchDigests("Kyoto", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [first.id])

    let rewritten = try F.written(database, .hour, F.hour(1), title: "Tuned the tokenizer")
    #expect(rewritten.id == first.id)
    #expect(try database.searchDigests("Kyoto", from: nil, to: nil, limit: 10, offset: 0).isEmpty)
    #expect(try database.searchDigests("tokenizer", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [first.id])
    #expect(try F.count(database, "SELECT COUNT(*) FROM digestSearch") == 1)
    #expect(try F.count(database, "SELECT COUNT(*) FROM periodDigest") == 1)
  }

  @Test func onlyOneOfTwoRacingClaimersWins() async throws {
    let (_, database) = try temporaryStore()
    let id = try #require(
      try database.upsertDigestShell(
        level: .hour, window: F.hour(2), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
        facts: F.facts(), now: 1
      ).id)
    let wins = try await withThrowingTaskGroup(of: Bool.self) { group in
      for token in ["app", "cli"] {
        group.addTask {
          try database.claimDigest(
            id: id, token: token, leaseUntil: 500, epoch: 0, reserve: (day: "1970-01-01", endpointID: "e1", purpose: .hour, tokens: 1000))
        }
      }
      var wins = 0
      for try await won in group where won { wins += 1 }
      return wins
    }
    #expect(wins == 1)
    // Only the winner reserved budget.
    let spend = try database.spend(day: "1970-01-01")
    #expect(spend.calls == 1 && spend.reserved == 1000 && spend.tokens == 1000)
  }

  @Test func theLeaseGuardsEveryWrite() throws {
    let (_, database) = try temporaryStore()
    let id = try #require(
      try database.upsertDigestShell(
        level: .hour, window: F.hour(3), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
        facts: F.facts(), now: 1
      ).id)
    #expect(try database.claimDigest(id: id, token: "t1", leaseUntil: 100, epoch: 0, reserve: nil))
    #expect(try database.renewDigestLease(id: id, token: "t1", until: 200))
    #expect(try !database.renewDigestLease(id: id, token: "other", until: 300))
    #expect(try database.digest(id: id)?.leaseUntil == 200)

    let write = DigestWrite(
      state: .done, tier: .standard, promptVersion: 1, inputDigest: "in", title: "Kyoto trip", summary: nil, body: nil,
      facts: F.facts())
    #expect(try !database.finishDigest(id: id, token: "other", write: write, spend: nil))
    #expect(try database.digest(id: id)?.state == .running)

    // A failed attempt goes back with one more attempt; a deferred one is claimable again.
    #expect(try database.releaseDigest(id: id, token: "t1", to: .deferred, attemptsDelta: 1, lastError: "budget"))
    let released = try #require(try database.digest(id: id))
    #expect(released.state == .deferred && released.attempts == 1 && released.claimToken == nil && released.lastError == "budget")
    #expect(try !database.releaseDigest(id: id, token: "t1", to: .pending, attemptsDelta: 0, lastError: nil))

    // A failed row is taken only when forced.
    #expect(try database.claimDigest(id: id, token: "t2", leaseUntil: 100, epoch: 0, reserve: nil))
    #expect(try database.releaseDigest(id: id, token: "t2", to: .failed, attemptsDelta: 1, lastError: nil))
    #expect(try !database.claimDigest(id: id, token: "t3", leaseUntil: 100, epoch: 0, reserve: nil))
    #expect(try database.claimDigest(id: id, token: "t3", leaseUntil: 100, epoch: 0, reserve: nil, force: true))
    #expect(try !database.claimDigest(id: id, token: "t4", leaseUntil: 100, epoch: 0, reserve: nil, force: true))
  }

  @Test func anExpiredLeaseIsReclaimedAndItsSpendCountedAsUnknown() throws {
    let (_, database) = try temporaryStore()
    let id = try #require(
      try database.upsertDigestShell(
        level: .hour, window: F.hour(4), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
        facts: F.facts(), now: 1
      ).id)
    #expect(
      try database.claimDigest(
        id: id, token: "t1", leaseUntil: 100, epoch: 0, reserve: (day: "1970-01-01", endpointID: "e1", purpose: .hour, tokens: 800)))
    #expect(try database.reclaimExpiredDigestLeases(now: 50) == 0)
    #expect(try database.reclaimExpiredDigestLeases(now: 150) == 1)
    let row = try #require(try database.digest(id: id))
    #expect(row.state == .pending && row.attempts == 1 && row.claimToken == nil && row.leaseUntil == nil)
    let spend = try database.spend(day: "1970-01-01")
    #expect(spend.unknownCalls == 1 && spend.reserved == 800 && spend.calls == 1)
    // The old holder's late result is dropped.
    #expect(
      try !database.finishDigest(
        id: id, token: "t1",
        write: DigestWrite(
          state: .done, tier: .standard, promptVersion: 1, inputDigest: "in", title: "x", summary: nil, body: nil, facts: F.facts()),
        spend: nil))
  }

  @Test func finishingADeletedRowReturnsFalseButSettlesTheSpend() throws {
    let (_, database) = try temporaryStore()
    let id = try #require(
      try database.upsertDigestShell(
        level: .hour, window: F.hour(5), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
        facts: F.facts(), now: 1
      ).id)
    let reserve = (day: "1970-01-01", endpointID: "e1", purpose: SpendPurpose.hour, tokens: 900)
    #expect(try database.claimDigest(id: id, token: "t1", leaseUntil: 100, epoch: 0, reserve: reserve))
    let epoch = try database.digestEpoch()
    #expect(try database.deleteDigests(from: 0, to: 86_400, levels: [.hour]) == 1)
    #expect(try database.digestEpoch() == epoch + 1)
    #expect(try database.tombstones().digests == [id])

    let usage = LLMUsage(uncached: 600, cacheRead: 100, output: 50, reasoning: 10)
    #expect(
      try !database.finishDigest(
        id: id, token: "t1",
        write: DigestWrite(
          state: .done, tier: .standard, promptVersion: 1, inputDigest: "in", title: "Kyoto trip", summary: nil, body: nil,
          facts: F.facts(), usage: usage),
        spend: (day: reserve.day, endpointID: "e1", purpose: .hour, reserved: 900, usage: usage, costUSD: 0.01, unknown: false)))
    #expect(try database.digest(id: id) == nil)
    let spend = try database.spend(day: "1970-01-01")
    #expect(spend.reserved == 0 && spend.input == 600 && spend.cacheRead == 100 && spend.output == 50 && spend.reasoning == 10)
    #expect(spend.tokens == 750 && spend.calls == 1 && spend.unknownCalls == 0)
    #expect(abs(spend.costUSD - 0.01) < 1e-9)
  }

  @Test func spendIsReservedSettledRefundedAndSummedOverDays() throws {
    let (_, database) = try temporaryStore()
    var ids: [Int64] = []
    for n in 0..<3 {
      ids.append(
        try #require(
          try database.upsertDigestShell(
            level: .hour, window: F.hour(n), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
            facts: F.facts(), now: 1
          ).id))
    }
    let write = DigestWrite(
      state: .done, tier: .standard, promptVersion: 1, inputDigest: "in", title: "t", summary: nil, body: nil, facts: F.facts())
    // Settled with usage.
    #expect(try database.claimDigest(id: ids[0], token: "a", leaseUntil: 9, epoch: 0, reserve: (day: "2026-01-01", endpointID: "e1", purpose: .hour, tokens: 500)))
    #expect(
      try database.finishDigest(
        id: ids[0], token: "a", write: write,
        spend: (day: "2026-01-01", endpointID: "e1", purpose: .hour, reserved: 500, usage: LLMUsage(uncached: 300, output: 40), costUSD: nil, unknown: false)))
    // Unknown: the reservation stays counted.
    #expect(try database.claimDigest(id: ids[1], token: "b", leaseUntil: 9, epoch: 0, reserve: (day: "2026-01-02", endpointID: "e1", purpose: .hour, tokens: 700)))
    #expect(
      try database.finishDigest(
        id: ids[1], token: "b", write: write,
        spend: (day: "2026-01-02", endpointID: "e1", purpose: .hour, reserved: 700, usage: nil, costUSD: nil, unknown: true)))
    // Refunded: no request went out.
    #expect(try database.claimDigest(id: ids[2], token: "c", leaseUntil: 9, epoch: 0, reserve: (day: "2026-01-02", endpointID: "e1", purpose: .hour, tokens: 400)))
    #expect(try database.releaseDigest(id: ids[2], token: "c", to: .pending, attemptsDelta: 0, lastError: nil, refund: true))

    let first = try database.spend(day: "2026-01-01")
    #expect(first.calls == 1 && first.reserved == 0 && first.tokens == 340)
    let second = try database.spend(day: "2026-01-02")
    #expect(second.calls == 1 && second.reserved == 700 && second.unknownCalls == 1 && second.tokens == 700)
    let both = try database.spend(fromDay: "2026-01-01", toDay: "2026-01-02")
    #expect(both.calls == 2 && both.tokens == 1040)
    #expect(try database.spend(day: "2026-01-03") == SpendTotals())
  }

  @Test func needingWorkStaleAndPrune() throws {
    let (_, database) = try temporaryStore()
    let done = try F.written(database, .hour, F.hour(1), title: "Kyoto trip")
    let pending = try database.upsertDigestShell(
      level: .hour, window: F.hour(2), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
      facts: F.facts(), now: 1)
    let day = try F.written(database, .day, F.day(0), title: "A day of planning")
    #expect(try database.digestsNeedingWork(now: 100_000, limit: 10).map(\.id) == [pending.id])
    try database.markDigestsStale(level: .hour, from: 0, to: 86_400)
    #expect(try database.digestsNeedingWork(now: 100_000, limit: 10).map(\.id) == [pending.id, done.id])
    #expect(try database.digest(id: done.id!)?.title == "Kyoto trip")
    #expect(try database.digests(level: nil, from: 3600, to: 7200).map(\.id) == [day.id, done.id])

    // Hours older than a cutoff go; the day is kept by its own cutoff.
    #expect(try database.pruneDigests(hourBefore: 11_000, dayBefore: 0) == 2)
    #expect(try database.digests(level: nil, from: 0, to: 86_400).map(\.id) == [day.id])
    #expect(try database.searchDigests("Kyoto", from: nil, to: nil, limit: 10, offset: 0).isEmpty)
    #expect(try database.pruneDigests(hourBefore: 0, dayBefore: 90_000) == 1)
    #expect(try database.deleteAllDigests() == 0)
  }

  @Test func searchFindsChineseAnywhereAndFiltersByTime() throws {
    let (_, database) = try temporaryStore()
    let kyoto = try F.written(
      database, .hour, F.hour(1), title: "整理京都旅行的行程", summary: "Booked a ryokan",
      body: #"{"hour":{"topics":["比较了三家旅馆的价格"]},"leaves":[{"text":"tokenizer notes"}]}"#)
    let other = try F.written(database, .hour, F.hour(30), title: "读了分词器的文档")
    #expect(try database.searchDigests("京都", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [kyoto.id])
    #expect(try database.searchDigests("旅馆", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [kyoto.id])
    #expect(try database.searchDigests("ryokan", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [kyoto.id])
    #expect(try database.searchDigests("tokeniz", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [kyoto.id])
    // JSON keys are not words.
    #expect(try database.searchDigests("leaves", from: nil, to: nil, limit: 10, offset: 0).isEmpty)
    #expect(Set(try database.searchDigests("的", from: nil, to: nil, limit: 10, offset: 0).map(\.id)) == [kyoto.id, other.id])
    #expect(try database.searchDigests("的", from: 86_400, to: nil, limit: 10, offset: 0).map(\.id) == [other.id])
    #expect(try database.searchDigests("的", from: nil, to: nil, limit: 1, offset: 1).count == 1)
    #expect(try database.searchDigests("  ", from: nil, to: nil, limit: 10, offset: 0).isEmpty)
  }

  /// An activity with a local caption, in a thread whose card holds it, with captures 3700…3820.
  func localActivity(_ database: AppDatabase) throws -> (Activity, Int64) {
    for (i, id) in ["c1", "c2", "c3"].enumerated() { try F.capture(database, id, at: 3700 + Double(i) * 60) }
    var thread = ActivityThread(
      name: "Trips", summary: "", createdAt: 10, lastSeenAt: 3820, activityCount: 2,
      captions: ["Used Notes", "Used Notes"], includes: ["Used Notes"])
    try database.writer.write { db in try thread.insert(db) }
    let activity = try database.insert(
      Activity(
        firstCaptureID: "c1", lastCaptureID: "c3", startAt: 3700, endAt: 3880, captureCount: 3, isOpen: false,
        threadID: thread.id, caption: "Used Notes", title: "Notes"))
    for (kind, answer) in [("caption", "Used Notes"), ("title", "Notes")] {
      try database.record(
        DecisionRecord(
          kind: kind, subject: "activity:\(activity.id!)", answer: answer, probability: nil, model: "local", inputTokens: 0,
          costUSD: 0, latencyMS: 0, createdAt: 3900))
    }
    return (activity, thread.id!)
  }

  @Test func aLocalCaptionIsRewrittenOnlyWhenUnchanged() throws {
    let (_, database) = try temporaryStore()
    let (activity, threadID) = try localActivity(database)
    let id = try #require(activity.id)
    #expect(try database.latestCaptionModel(activityID: id) == "local")

    // Stale reads lose: another last capture, another caption, another title.
    #expect(
      try !database.rewriteLocalCaption(
        activityID: id, lastCaptureID: "c2", oldCaption: "Used Notes", oldTitle: "Notes", caption: "Planned the Kyoto trip",
        title: "Kyoto trip", model: "model-a", at: 4000))
    #expect(
      try !database.rewriteLocalCaption(
        activityID: id, lastCaptureID: "c3", oldCaption: "Something else", oldTitle: "Notes", caption: "Planned the Kyoto trip",
        title: "Kyoto trip", model: "model-a", at: 4000))
    #expect(
      try !database.rewriteLocalCaption(
        activityID: id, lastCaptureID: "c3", oldCaption: "Used Notes", oldTitle: nil, caption: "Planned the Kyoto trip",
        title: "Kyoto trip", model: "model-a", at: 4000))
    #expect(try database.activity(id: id)?.caption == "Used Notes")
    #expect(try database.latestCaptionModel(activityID: id) == "local")

    #expect(
      try database.rewriteLocalCaption(
        activityID: id, lastCaptureID: "c3", oldCaption: "Used Notes", oldTitle: "Notes", caption: "Planned the Kyoto trip",
        title: "Kyoto trip", model: "model-a", at: 4000))
    let rewritten = try #require(try database.activity(id: id))
    #expect(rewritten.caption == "Planned the Kyoto trip" && rewritten.title == "Kyoto trip")
    #expect(try database.latestCaptionModel(activityID: id) == "model-a")
    #expect(try database.decision(kind: "title", subject: "activity:\(id)")?.answer == "Kyoto trip")
    // One copy replaced: the other "Used Notes" stands for another activity.
    let thread = try #require(try database.thread(id: threadID))
    #expect(thread.captions == ["Used Notes", "Planned the Kyoto trip"])
    #expect(thread.includes == ["Planned the Kyoto trip"])
    // A second rewrite from the same stale read fails: the caption is no longer the template's.
    #expect(
      try !database.rewriteLocalCaption(
        activityID: id, lastCaptureID: "c3", oldCaption: "Used Notes", oldTitle: "Notes", caption: "Other", title: "Other",
        model: "model-a", at: 4100))
  }

  @Test func aRewrittenCaptionQueuesItsDayFileForBackup() throws {
    let (_, database) = try temporaryStore()
    let (activity, _) = try localActivity(database)
    let id = try #require(activity.id)
    try database.writer.write { db in try db.execute(sql: "DELETE FROM backupOutbox") }
    #expect(
      try database.rewriteLocalCaption(
        activityID: id, lastCaptureID: "c3", oldCaption: "Used Notes", oldTitle: "Notes", caption: "Planned the Kyoto trip",
        title: "Kyoto trip", model: "model-a", at: 90_000))
    let keys = try database.reader.read { db in
      try String.fetchAll(db, sql: "SELECT objectKey FROM backupOutbox WHERE kind = 'rows' AND state = 'pending' ORDER BY objectKey")
    }
    // The activity's day (1970-01-01) and the decisions' day (1970-01-02).
    #expect(keys == [BackupKeys.rows(day: "1970-01-01"), BackupKeys.rows(day: "1970-01-02")])
    // A rewrite that does not happen queues nothing.
    try database.writer.write { db in try db.execute(sql: "DELETE FROM backupOutbox") }
    #expect(
      try !database.rewriteLocalCaption(
        activityID: id, lastCaptureID: "c3", oldCaption: "Used Notes", oldTitle: "Notes", caption: "Other", title: "Other",
        model: "model-a", at: 90_100))
    #expect(try F.count(database, "SELECT COUNT(*) FROM backupOutbox") == 0)
  }

  @Test func forgettingARewrittenActivityLeavesNeitherText() throws {
    let (_, database) = try temporaryStore()
    let (activity, threadID) = try localActivity(database)
    let id = try #require(activity.id)
    #expect(
      try database.rewriteLocalCaption(
        activityID: id, lastCaptureID: "c3", oldCaption: "Used Notes", oldTitle: "Notes", caption: "Planned the Kyoto trip",
        title: "Kyoto trip", model: "model-a", at: 4000))
    let report = try database.forget(ForgetRequest(start: 3600, end: 3900), now: 5000)
    #expect(report.deletedActivities == [id])
    let thread = try #require(try database.thread(id: threadID))
    #expect(!thread.captions.contains("Planned the Kyoto trip") && !thread.includes.contains("Planned the Kyoto trip"))
    #expect(thread.captions == ["Used Notes"] && thread.includes.isEmpty)
    let leftover = try F.count(
      database,
      """
      SELECT COUNT(*) FROM decision WHERE subject = 'activity:\(id)'
        OR answer IN ('Planned the Kyoto trip', 'Kyoto trip', 'Notes')
      """)
    #expect(leftover == 0)
  }
}
