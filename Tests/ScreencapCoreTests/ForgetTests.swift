import Foundation
import GRDB
import Testing

@testable import ScreencapCore

@Suite struct ForgetTests {
  func count(_ h: Harness, _ sql: String) throws -> Int {
    try h.database.reader.read { db in try Int.fetchOne(db, sql: sql) ?? 0 }
  }

  /// Every activity's first and last capture still exist: the engine continues from the newest one's last capture.
  func activitiesPointAtCaptures(_ h: Harness) throws -> Bool {
    try count(
      h,
      """
      SELECT COUNT(*) FROM activity a WHERE NOT EXISTS (SELECT 1 FROM capture c WHERE c.id = a.firstCaptureID)
        OR NOT EXISTS (SELECT 1 FROM capture c WHERE c.id = a.lastCaptureID)
      """) == 0
  }

  /// Cursor at 1000 and 1120, Dia at 1240 and 1360: two activities on two threads, closed and captioned.
  func twoThreads() async throws -> (Harness, [Activity]) {
    let h = try Harness()
    try h.add("Cursor", at: 1000)
    try h.add("Cursor", at: 1120)
    try h.add("Dia", at: 1240)
    try h.add("Dia", at: 1360)
    try await h.engine.advance(now: 9000)
    return (h, try h.activities())
  }

  @Test func aWhollyForgottenActivityGoesWithItsTextSearchAndThread() async throws {
    let (h, activities) = try await twoThreads()
    #expect(activities.count == 2)
    let dia = try #require(activities.last)
    let diaThread = try #require(dia.threadID)
    #expect(try h.database.search("Dia").isEmpty == false)

    let report = try h.database.forget(ForgetRequest(start: 1240, end: 1360), now: 9000)
    #expect(report.captures == 2)
    #expect(report.deletedActivities == [dia.id!])
    #expect(report.trimmedActivities.isEmpty)
    // The thread was born from the forgotten activity and has nothing left.
    #expect(report.deletedThreads == [diaThread])
    #expect(report.reopenedActivity == nil)

    #expect(try count(h, "SELECT COUNT(*) FROM capture") == 2)
    #expect(try count(h, "SELECT COUNT(*) FROM captureText") == 2)
    #expect(try count(h, "SELECT COUNT(*) FROM captureSearch") == 2)
    #expect(try h.database.search("Dia").isEmpty)
    #expect(try h.database.search("Cursor").count == 2)
    #expect(try h.activities().map(\.id) == [activities[0].id])
    #expect(try h.database.thread(id: diaThread) == nil)
    #expect(try h.database.decision(kind: "caption", subject: "activity:\(dia.id!)") == nil)
    #expect(try count(h, "SELECT COUNT(*) FROM boundary WHERE rightCaptureID NOT IN (SELECT id FROM capture)") == 0)
    let tombstones = try h.database.tombstones()
    #expect(tombstones.activities == [dia.id!])
    #expect(tombstones.captures.count == 2)
    let jobs = try h.database.dueBackupJobs(now: .greatestFiniteMagnitude, limit: 20).map(\.kind)
    #expect(jobs.contains(.rows) && jobs.contains(.tombstones) && jobs.contains(.snapshot))
    #expect(try activitiesPointAtCaptures(h))
  }

  @Test func theNewestActivityIsReopenedWhenWhatFollowedItIsForgotten() async throws {
    let (h, activities) = try await twoThreads()
    let cursor = try #require(activities.first)
    #expect(!cursor.isOpen)
    // "The last few minutes", asked right after the Dia screens: Cursor's last screen is recent enough to continue.
    let report = try h.database.forget(ForgetRequest(start: 1200, end: 1400), now: 1400)
    #expect(report.reopenedActivity == cursor.id)
    let reopened = try #require(try h.database.activity(id: cursor.id!))
    #expect(reopened.isOpen)
    #expect(reopened.caption == nil && reopened.title == nil)
    #expect(try h.database.thread(id: cursor.threadID!)?.captions.contains("Used Cursor") == false)

    // The next Cursor screen continues it, and the engine finishes it as before.
    let next = try h.add("Cursor", at: 1480)
    try await h.engine.advance(now: 9000)
    let after = try h.activities()
    #expect(after.count == 1)
    #expect(after[0].id == cursor.id)
    #expect(after[0].lastCaptureID == next.id)
    #expect(after[0].captureCount == 3)
    #expect(!after[0].isOpen && after[0].caption == "Used Cursor")
  }

  @Test func anActivityLongAgoIsNotReopened() async throws {
    let (h, activities) = try await twoThreads()
    let report = try h.database.forget(ForgetRequest(start: 1200, end: 1400), now: 9000)
    #expect(report.reopenedActivity == nil)
    #expect(try h.database.activity(id: activities[0].id!)?.isOpen == false)
    // Its caption did not describe anything forgotten, so it stays.
    #expect(try h.database.activity(id: activities[0].id!)?.caption == "Used Cursor")
  }

  @Test func forgettingTheTailOfTheOpenActivityLeavesTheEngineRunning() async throws {
    let h = try Harness()
    for i in 0..<4 { try h.add("Cursor", at: 1000 + Double(i) * 120) }
    try await h.engine.advance(now: 1400)
    _ = try h.database.forget(ForgetRequest(start: 1300, end: 1400), now: 1400)
    #expect(try activitiesPointAtCaptures(h))
    #expect(try h.activities().allSatisfy { $0.captureCount <= 3 })

    let next = try h.add("Cursor", at: 1480)
    try await h.engine.advance(now: 9000)
    let after = try h.activities()
    #expect(after.map(\.captureCount).reduce(0, +) == 4)
    #expect(after.last?.lastCaptureID == next.id)
    #expect(after.allSatisfy { !$0.isOpen && $0.caption != nil })
  }

  /// Captures and an activity written directly: Cursor, Dia, Cursor, Dia, one activity over all four.
  func mixedActivity() throws -> (Harness, Activity, [Capture], Int64) {
    let h = try Harness()
    let captures = try ["Cursor", "Dia", "Cursor", "Dia"].enumerated().map { i, app in try h.add(app, at: 1000 + Double(i) * 120) }
    var thread = ActivityThread(
      name: "Mixed", summary: "", createdAt: 500, lastSeenAt: 1480, activityCount: 1, captions: ["Wrote code and read Dia."])
    try h.database.writer.write { db in try thread.insert(db) }
    let activity = try h.database.insert(
      Activity(
        firstCaptureID: captures[0].id, lastCaptureID: captures[3].id, startAt: 1000, endAt: 1480, captureCount: 4, isOpen: false,
        threadID: thread.id, caption: "Wrote code and read Dia.", title: "Code and Dia"))
    try h.database.record(
      DecisionRecord(
        kind: "caption", subject: "activity:\(activity.id!)", answer: "Wrote code and read Dia.", probability: nil, model: "x",
        inputTokens: 0, costUSD: 0, latencyMS: 0, createdAt: 1500))
    return (h, activity, captures, thread.id!)
  }

  @Test func oneAppsScreensAreForgottenAndTheActivityIsTrimmed() throws {
    let (h, activity, captures, threadID) = try mixedActivity()
    #expect(try h.database.forgettableCount(ForgetRequest(start: 0, end: 9000, bundleID: "app.Dia")) == 2)

    let report = try h.database.forget(ForgetRequest(start: 0, end: 9000, bundleID: "app.Dia"), now: 99_000)
    #expect(report.captures == 2)
    #expect(report.trimmedActivities == [activity.id!])
    #expect(report.deletedThreads.isEmpty)
    let trimmed = try #require(try h.database.activity(id: activity.id!))
    #expect(trimmed.firstCaptureID == captures[0].id)
    #expect(trimmed.lastCaptureID == captures[2].id)
    // The same 120 s past its last screen as before.
    #expect(trimmed.endAt == captures[2].at + 120)
    #expect(trimmed.captureCount == 2)
    #expect(trimmed.caption == nil && trimmed.title == nil)
    #expect(try h.database.decision(kind: "caption", subject: "activity:\(activity.id!)") == nil)
    let thread = try #require(try h.database.thread(id: threadID))
    #expect(thread.captions.isEmpty)
    #expect(thread.activityCount == 1)
    #expect(try h.database.search("Dia").isEmpty)
    #expect(try h.database.search("Cursor").count == 2)
    // Waiting for a new caption, as a closed activity without one does.
    #expect(try h.database.closedActivitiesWithoutCaption().map(\.id) == [activity.id])
  }

  @Test func aSitesScreensAreForgottenOnTheirOwn() throws {
    let h = try Harness()
    func add(_ id: String, at: Double, host: String?) throws {
      try h.database.insert(
        Capture(
          id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
          context: ForegroundContext(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: id, urlHost: host),
          framePath: nil, thumbPath: nil, pixelWidth: 1, pixelHeight: 1, dHash: 0, duplicateOf: nil, ocrState: .done))
    }
    try add("bank", at: 1000, host: "bank.example")
    try add("news", at: 1060, host: "news.example")
    let report = try h.database.forget(ForgetRequest(start: 0, end: 2000, bundleID: "com.apple.Safari", host: "bank.example"))
    #expect(report.captures == 1)
    #expect(try h.database.capture(id: "bank") == nil)
    #expect(try h.database.capture(id: "news") != nil)
  }

  @Test func framesAndTheirBackupGoToo() throws {
    let h = try Harness()
    let frame = "Frames/2026/01/01/a.heic"
    let thumb = "Thumbs/2026/01/01/a.jpg"
    for path in [frame, thumb, "Frames/2026/01/01/b.heic"] {
      try FileManager.default.createDirectory(at: h.location.url(path).deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("x".utf8).write(to: h.location.url(path))
    }
    let a = Capture(
      id: "a", at: 1000, trigger: .timer, displayID: 1, isFocusedDisplay: true, context: ForegroundContext(bundleID: "app.X"),
      framePath: frame, thumbPath: thumb, pixelWidth: 1, pixelHeight: 1, dHash: 0, duplicateOf: nil, ocrState: .done)
    let b = Capture(
      id: "b", at: 1060, trigger: .timer, displayID: 1, isFocusedDisplay: true, context: ForegroundContext(bundleID: "app.X"),
      framePath: "Frames/2026/01/01/b.heic", thumbPath: nil, pixelWidth: 1, pixelHeight: 1, dHash: 0, duplicateOf: nil, ocrState: .done)
    // A later duplicate of the first frame shows the same pixels, outside the span.
    let duplicate = Capture(
      id: "d", at: 5000, trigger: .timer, displayID: 1, isFocusedDisplay: true, context: ForegroundContext(bundleID: "app.X"),
      framePath: nil, thumbPath: nil, pixelWidth: 1, pixelHeight: 1, dHash: 0, duplicateOf: "a", ocrState: .notNeeded)
    for capture in [a, b, duplicate] { try h.database.insert(capture) }
    // a's upload is still queued; b's was made.
    try h.database.enqueueBackup(.frame, objectKey: BackupKeys.frame(capture: a), localPath: frame, at: 0)
    try h.database.enqueueBackup(.frame, objectKey: BackupKeys.frame(capture: b), localPath: b.framePath, at: 0)
    let uploaded = try #require(try h.database.dueBackupJobs(now: 1, limit: 10).first { $0.objectKey == BackupKeys.frame(capture: b) })
    try h.database.finishBackupJob(uploaded)

    let report = try h.database.forget(ForgetRequest(start: 900, end: 1100), now: 2000)
    #expect(report.captures == 3)
    #expect(Set(report.files) == [frame, thumb, "Frames/2026/01/01/b.heic"])
    #expect(report.removeFiles(in: h.location) == 3)
    #expect(!FileManager.default.fileExists(atPath: h.location.url(frame).path))
    #expect(try h.database.capture(id: "d") == nil)

    let jobs = try h.database.reader.read { db in try BackupJob.fetchAll(db) }
    #expect(!jobs.contains { $0.objectKey == BackupKeys.frame(capture: a) })
    #expect(jobs.contains { $0.objectKey == BackupKeys.frame(capture: b) && $0.kind == .delete && $0.state == .pending })
  }

  @Test func theMenuListsTodaysAppsWithTheirSites() throws {
    let h = try Harness()
    func add(_ id: String, _ bundle: String, _ name: String, at: Double, host: String? = nil, focused: Bool = true) throws {
      try h.database.insert(
        Capture(
          id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: focused,
          context: ForegroundContext(bundleID: bundle, appName: name, urlHost: host),
          framePath: nil, thumbPath: nil, pixelWidth: 1, pixelHeight: 1, dHash: 0, duplicateOf: nil, ocrState: .done))
    }
    try add("s1", "com.apple.Safari", "Safari", at: 1000, host: "a.example")
    try add("s2", "com.apple.Safari", "Safari", at: 1060, host: "b.example")
    try add("s3", "com.apple.Safari", "Safari", at: 1120, host: "b.example")
    try add("x1", "com.apple.dt.Xcode", "Xcode", at: 1180)
    try add("o1", "com.other", "Other", at: 1190, focused: false)
    try add("y1", "com.old", "Old", at: 10)
    let apps = try h.database.recentApps(from: 900, to: 2000)
    #expect(apps.map(\.bundleID) == ["com.apple.Safari", "com.apple.dt.Xcode"])
    #expect(apps[0].screens == 3 && apps[0].hosts == ["b.example", "a.example"] && apps[0].lastSeenAt == 1120)
    #expect(apps[1].name == "Xcode" && apps[1].hosts.isEmpty)
    #expect(try h.database.forgettableCount(.last(100, now: 1200)) == 3)
  }

  @Test func aDanglingActivityIsPutRight() throws {
    let (h, activity, captures, _) = try mixedActivity()
    // As if a sorting pass wrote the activity back after its last two screens were forgotten.
    try h.database.writer.write { db in
      for capture in captures.suffix(2) { try db.execute(sql: "DELETE FROM capture WHERE id = ?", arguments: [capture.id]) }
    }
    #expect(try !activitiesPointAtCaptures(h))
    #expect(try h.database.repairDanglingActivities() == 1)
    #expect(try activitiesPointAtCaptures(h))
    let repaired = try #require(try h.database.activity(id: activity.id!))
    #expect(repaired.lastCaptureID == captures[1].id && repaired.captureCount == 2 && repaired.caption == nil)
  }

  /// Forgets the last hour of a copy of a real store (never the live one) and checks what the engine relies on.
  /// Runs only with SCREENCAP_FORGET_STORE set to the copy's directory.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["SCREENCAP_FORGET_STORE"] != nil))
  func forgetsTheLastHourOfAStoreCopy() throws {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SCREENCAP_FORGET_STORE"]!)
    let database = try AppDatabase(path: root.appendingPathComponent("screencap.sqlite").path)
    let latest = try #require(try database.focusedCaptures(before: .greatestFiniteMagnitude, count: 1).last)
    let request = ForgetRequest(start: latest.at - 3600, end: latest.at)
    let expected = try database.forgettableCount(request)
    let started = Date()
    let report = try database.forget(request, now: latest.at + 60)
    let seconds = Date().timeIntervalSince(started)
    print("forgot \(report.captures) captures (\(expected) in span), deleted \(report.deletedActivities.count) activities, trimmed \(report.trimmedActivities.count), reopened \(report.reopenedActivity.map(String.init) ?? "none"), threads \(report.deletedThreads.count), \(report.files.count) files, in \(String(format: "%.2f", seconds)) s")
    #expect(report.captures >= expected)
    let dangling = try database.reader.read { db in
      try Int.fetchOne(
        db,
        sql: """
          SELECT COUNT(*) FROM activity a WHERE NOT EXISTS (SELECT 1 FROM capture c WHERE c.id = a.firstCaptureID)
            OR NOT EXISTS (SELECT 1 FROM capture c WHERE c.id = a.lastCaptureID)
          """) ?? 0
    }
    #expect(dangling == 0)
    #expect(try database.forgettableCount(request) == 0)
    let orphanSearch = try database.reader.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM captureSearch WHERE rowid NOT IN (SELECT rowid FROM capture)") ?? 0
    }
    #expect(orphanSearch == 0)
    report.removeFiles(in: StoreLocation(root: root))
  }
}

/// Forget and the hour and day summaries (plan §12.3). Hours 1 and 2 of day 0, hour 25 of day 1, and both days.
@Suite struct ForgetDigestTests {
  typealias F = DigestFixture

  struct Store {
    let location: StoreLocation
    let database: AppDatabase
    let hour1: Int64, hour2: Int64, hour25: Int64, day0: Int64, day1: Int64
  }

  func store(hour1Facts: String = F.facts(), hour2Facts: String = F.facts()) throws -> Store {
    let (location, database) = try temporaryStore()
    let hour1 = try F.written(database, .hour, F.hour(1), title: "Planned the Kyoto trip", facts: hour1Facts)
    let hour2 = try F.written(database, .hour, F.hour(2), title: "Tuned the tokenizer", facts: hour2Facts)
    let hour25 = try F.written(database, .hour, F.hour(25), title: "Read about ryokans")
    let day0 = try F.written(database, .day, F.day(0), title: "Kyoto and tokenizer")
    let day1 = try F.written(database, .day, F.day(1), title: "Ryokans")
    return Store(location: location, database: database, hour1: hour1.id!, hour2: hour2.id!, hour25: hour25.id!, day0: day0.id!, day1: day1.id!)
  }

  func remaining(_ s: Store) throws -> Set<Int64> {
    Set(try s.database.digests(level: nil, from: 0, to: .greatestFiniteMagnitude).compactMap(\.id))
  }

  @Test func forgettingCapturesDeletesOnlyTheirHoursAndDays() throws {
    let s = try store()
    try F.capture(s.database, "a", at: 3700)
    try F.capture(s.database, "b", at: 7300)
    let epoch = try s.database.digestEpoch()
    let report = try s.database.forget(ForgetRequest(start: 3650, end: 3750), now: 9000)
    #expect(report.captures == 1)
    #expect(try remaining(s) == [s.hour2, s.hour25, s.day1])
    #expect(Set(try s.database.tombstones().digests) == [s.hour1, s.day0])
    #expect(try s.database.digestEpoch() == epoch + 1)
    #expect(try s.database.searchDigests("Kyoto", from: nil, to: nil, limit: 10, offset: 0).isEmpty)
    #expect(try s.database.searchDigests("tokenizer", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [s.hour2])
    #expect(try F.count(s.database, "SELECT COUNT(*) FROM digestSearch WHERE rowid NOT IN (SELECT id FROM periodDigest)") == 0)
    let jobs = try s.database.dueBackupJobs(now: .greatestFiniteMagnitude, limit: 50).map(\.objectKey)
    #expect(jobs.contains(BackupKeys.rows(day: "1970-01-01")) && jobs.contains(BackupKeys.tombstones))
  }

  @Test func aDuplicateInAnotherHourTakesThatHourToo() throws {
    let s = try store()
    try F.capture(s.database, "a", at: 3700)
    try F.capture(s.database, "d", at: 7300, duplicateOf: "a")
    let report = try s.database.forget(ForgetRequest(start: 3650, end: 3750), now: 9000)
    #expect(report.captures == 2)
    #expect(try remaining(s) == [s.hour25, s.day1])
  }

  @Test func oneAppOrSiteTakesOnlyTheHoursThatHadIt() throws {
    let s = try store()
    try F.capture(s.database, "a", at: 3700, bundleID: "app.Notes")
    try F.capture(s.database, "b", at: 7300, bundleID: "com.apple.Safari", host: "bank.example")
    try F.capture(s.database, "c", at: 7400, bundleID: "com.apple.Safari", host: "news.example")
    try F.capture(s.database, "e", at: 90_100, bundleID: "app.Notes")
    let report = try s.database.forget(ForgetRequest(start: 0, end: 100_000, bundleID: "com.apple.Safari", host: "bank.example"), now: 200_000)
    #expect(report.captures == 1)
    #expect(try remaining(s) == [s.hour1, s.hour25, s.day1])

    let epoch = try s.database.digestEpoch()
    _ = try s.database.forget(ForgetRequest(start: 0, end: 100_000, bundleID: "app.Notes"), now: 200_000)
    #expect(try remaining(s).isEmpty)
    #expect(try s.database.digestEpoch() == epoch + 1)
  }

  @Test func withoutCapturesTheRangeIsForgottenBeforeReturning() throws {
    let s = try store()
    let epoch = try s.database.digestEpoch()
    let report = try s.database.forget(ForgetRequest(start: 3000, end: 4000), now: 9000)
    #expect(report.captures == 0)
    // Hour 1 and day 0 overlap the request; nothing else does.
    #expect(try remaining(s) == [s.hour2, s.hour25, s.day1])
    #expect(try s.database.digestEpoch() == epoch + 1)

    // Even with nothing to delete, the epoch moves on.
    _ = try s.database.forget(ForgetRequest(start: 500_000, end: 600_000), now: 9000)
    #expect(try s.database.digestEpoch() == epoch + 2)
  }

  @Test func withoutCapturesAFilteredForgetReadsTheFacts() throws {
    let s = try store(
      hour1Facts: F.facts(bundleIDs: ["app.Notes"], hosts: []),
      hour2Facts: F.facts(bundleIDs: ["com.apple.Safari"], hosts: ["bank.example", "news.example"]))
    let epoch = try s.database.digestEpoch()
    _ = try s.database.forget(ForgetRequest(start: 0, end: 86_399, bundleID: "app.Mail"), now: 9000)
    #expect(try remaining(s).count == 5)
    #expect(try s.database.digestEpoch() == epoch + 1)

    _ = try s.database.forget(ForgetRequest(start: 0, end: 86_399, bundleID: "com.apple.Safari", host: "bank.example"), now: 9000)
    #expect(try remaining(s) == [s.hour1, s.hour25, s.day1])
    #expect(try s.database.digestEpoch() == epoch + 2)

    _ = try s.database.forget(ForgetRequest(start: 0, end: 86_399, bundleID: "app.Notes"), now: 9000)
    #expect(try remaining(s) == [s.hour25, s.day1])
  }

  @Test func deletingAnActivityTakesItsHoursAndDay() throws {
    let h = try Harness()
    let database = h.database
    let hour1 = try F.written(database, .hour, F.hour(1), title: "Planned the Kyoto trip")
    let hour2 = try F.written(database, .hour, F.hour(2), title: "Tuned the tokenizer")
    let day0 = try F.written(database, .day, F.day(0), title: "Kyoto")
    let day1 = try F.written(database, .day, F.day(1), title: "Ryokans")
    try F.capture(database, "a", at: 3700)
    try F.capture(database, "b", at: 3800)
    let activity = try database.insert(
      Activity(firstCaptureID: "a", lastCaptureID: "b", startAt: 3700, endAt: 3860, captureCount: 2, isOpen: false, caption: "Used Notes"))
    let epoch = try database.digestEpoch()
    try Corrections(database: database, location: h.location, engine: h.engine).delete(activityID: activity.id!)
    let left = Set(try database.digests(level: nil, from: 0, to: .greatestFiniteMagnitude).compactMap(\.id))
    #expect(left == [hour2.id!, day1.id!])
    #expect(!left.contains(hour1.id!) && !left.contains(day0.id!))
    #expect(try database.digestEpoch() == epoch + 1)
  }

  @Test func clearingUnderstandingKeepsSummariesWhoseCapturesAreGone() throws {
    let s = try store()
    try F.capture(s.database, "a", at: 3700)
    try s.database.clearUnderstanding()
    // Hour 1 and day 0 can be written again from the capture; the rest are all that is left of their time.
    #expect(try remaining(s) == [s.hour2, s.hour25, s.day1])
  }
}
