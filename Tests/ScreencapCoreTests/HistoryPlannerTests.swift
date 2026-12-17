import Foundation
import Testing

@testable import ScreencapCore

/// Invented captures for the History tests: apps, titles and hosts are made up.
enum HistoryFixtures {
  static let tokyo = TimeZone(identifier: "Asia/Tokyo")!
  static let cursor = "com.todesktop.230313mzl4w4u92"
  static let safari = "com.apple.Safari"

  /// 2026-12-14 14:00–15:00 in Tokyo.
  static var window: HourWindow { HourClock.hours(of: "2026-12-14", in: tokyo)[14] }
  static var start: Double { window.start }

  static func lines(_ texts: [String], x: Double = 0.1) -> [OCRLine] {
    texts.enumerated().map { OCRLine(text: $0.element, x: x, y: 0.1 + Double($0.offset) * 0.03, width: 0.5, height: 0.02) }
  }

  static func capture(
    _ id: String, at: Double, app: String = "Cursor", bundle: String? = cursor, title: String = "tokenizer.rs — kyoto-trip",
    host: String? = nil, trigger: CaptureTrigger = .timer, ocr: OCRState = .done, text: [String] = [], extra: [OCRLine] = []
  ) -> CaptureEvidence {
    CaptureEvidence(
      capture: Capture(
        id: id, at: at, trigger: trigger, displayID: 1, isFocusedDisplay: true,
        context: ForegroundContext(bundleID: bundle, appName: app, windowTitle: title, urlHost: host),
        framePath: "frames/\(id).heic", thumbPath: nil, pixelWidth: 100, pixelHeight: 100, dHash: 0, duplicateOf: nil, ocrState: ocr),
      lines: lines(text) + extra)
  }

  /// A capture every `step` seconds from `from` (offset in the hour) up to `to`, ids `prefix0`, `prefix1`, …
  static func run(
    _ prefix: String, from: Double, to: Double, step: Double = 60, app: String = "Cursor", bundle: String? = cursor,
    title: String = "tokenizer.rs — kyoto-trip", host: String? = nil, text: (Int) -> [String] = { _ in [] }
  ) -> [CaptureEvidence] {
    var result: [CaptureEvidence] = []
    var t = from
    var i = 0
    while t < to {
      result.append(capture("\(prefix)\(i)", at: start + t, app: app, bundle: bundle, title: title, host: host, text: text(i)))
      t += step
      i += 1
    }
    return result
  }
}

@Suite struct HistoryPlannerTests {
  typealias F = HistoryFixtures

  // MARK: Clock

  @Test func newYorkSpringForwardDayHas23HoursAndFallBackHas25() {
    let ny = TimeZone(identifier: "America/New_York")!
    let march = HourClock.hours(of: "2026-03-08", in: ny)
    let november = HourClock.hours(of: "2026-11-01", in: ny)
    let ordinary = HourClock.hours(of: "2026-03-09", in: ny)
    #expect(march.count == 23)
    #expect(november.count == 25)
    #expect(ordinary.count == 24)
    for day in [march, november, ordinary] {
      for (a, b) in zip(day, day.dropFirst()) { #expect(a.end == b.start) }
      #expect(day.allSatisfy { $0.end - $0.start == 3600 })
    }
    // The repeated hour: 01:00 EDT then 01:00 EST, with different offsets.
    #expect(november[1].tzOffset == -4 * 3600)
    #expect(november[2].tzOffset == -5 * 3600)
    let clock = TimeFormatter(timeZone: ny)
    #expect(clock.hourMinute(november[1].start) == "01:00")
    #expect(clock.hourMinute(november[2].start) == "01:00")
    #expect(clock.hourMinute(march[2].start) == "03:00")
    #expect(march.allSatisfy { $0.day == "2026-03-08" })
    // hour(containing:) agrees with the day's list.
    #expect(HourClock.hour(containing: november[2].start + 1800, tz: ny) == november[2])
    #expect(HourClock.day(containing: march[5].start, tz: ny).day == "2026-03-08")
  }

  @Test func halfHourZoneSlotsAlignWithLocalTime() {
    let kolkata = TimeZone(identifier: "Asia/Kolkata")!
    let hours = HourClock.hours(of: "2026-12-14", in: kolkata)
    #expect(hours.count == 24)
    let hour = hours[14]
    #expect(TimeFormatter(timeZone: kolkata).hourMinute(hour.start) == "14:00")
    #expect(hour.tzOffset == 19_800)
    let slots = HourClock.slots(of: hour)
    #expect(slots.count == 6)
    #expect(slots.allSatisfy { $0.end - $0.start == 600 })
  }

  @Test func aChangeOfZoneMidDayStartsWhereTheLastHourEnded() {
    let kolkata = TimeZone(identifier: "Asia/Kolkata")!
    let lastTokyoHour = F.window
    // 15:20 Tokyo is 11:50 in Kolkata, whose hour began at 11:00 (14:30 Tokyo), before the Tokyo hour ended.
    let next = HourClock.hour(containing: lastTokyoHour.end + 1200, tz: kolkata, notBefore: lastTokyoHour.end)
    #expect(next.start == lastTokyoHour.end)
    #expect(next.tzID == "Asia/Kolkata")
    #expect(next.end > next.start)
  }

  // MARK: Title stems and tokens

  @Test func titleStemDropsEditMarksAndTheAppName() {
    #expect(TitleStem.stem("● tokenizer.rs — kyoto-trip — Cursor", appName: "Cursor") == "tokenizer.rs — kyoto-trip")
    #expect(TitleStem.stem("Itinerary.docx — Edited", appName: "Pages") == "Itinerary.docx")
    #expect(TitleStem.stem("*notes.txt - TextEdit", appName: "TextEdit") == "notes.txt")
    #expect(TitleStem.stem("notes.txt* — TextEdit", appName: "TextEdit") == "notes.txt")
    #expect(TitleStem.stem("(3) Trip ideas", appName: "Safari") == "Trip ideas")
    #expect(TitleStem.stem("budget.numbers •", appName: "Numbers") == "budget.numbers")
    #expect(TitleStem.stem(nil, appName: "Finder") == "")
  }

  @Test func noveltyTokensUseLatinWordsAndCJKBigrams() {
    #expect(NoveltyTokens.tokens("Fix tokenizer in main.rs") == ["fix", "tokenizer", "main"])
    #expect(NoveltyTokens.tokens("修复登录错误") == ["修复", "复登", "登录", "录错", "错误"])
    #expect(NoveltyTokens.tokens("京都 trip") == ["京都", "trip"])
    #expect(NoveltyTokens.tokens("東京タワー").contains("タワ"))
    #expect(NoveltyTokens.tokens("12 ab").isEmpty)
  }

  // MARK: Slots and leaves

  @Test func oneContextAllHourMakesTwoLeavesOfThreeSlots() {
    let source = HourSource(window: F.window, captures: F.run("c", from: 0, to: 3600))
    let plan = PeriodPlanner.plan(source)
    #expect(plan.leaves.map(\.id) == ["l1", "l2"])
    #expect(plan.leaves[0].start == F.start && plan.leaves[0].end == F.start + 1800)
    #expect(plan.leaves[1].end == F.window.end)
    #expect(plan.segments.count == 2)
    #expect(plan.segments.allSatisfy { $0.appName == "Cursor" })
  }

  @Test func idleSlotsMakeNoLeafAndSplitTheHour() {
    let captures = F.run("a", from: 0, to: 900) + F.run("b", from: 2400, to: 3000)
    let plan = PeriodPlanner.plan(HourSource(window: F.window, captures: captures))
    #expect(plan.leaves.count == 2)
    #expect(plan.leaves[0].start == F.start && plan.leaves[0].end == F.start + 1200)
    #expect(plan.leaves[1].start == F.start + 2400 && plan.leaves[1].end == F.start + 3000)
    let facts = PeriodPlanner.facts(HourSource(window: F.window, captures: captures), plan: plan)
    #expect(facts.awayMinutes > 20)
  }

  @Test func aNewDominantPlaceStartsALeaf() {
    let captures = F.run("a", from: 0, to: 600) + F.run("b", from: 600, to: 1200, app: "Safari", bundle: F.safari, title: "Kyoto temples", host: "travel.example.com")
    let plan = PeriodPlanner.plan(HourSource(window: F.window, captures: captures))
    #expect(plan.leaves.count == 2)
    #expect(plan.segments.map(\.leafID) == ["l1", "l2"])
    #expect(plan.segments[1].host == "travel.example.com")
  }

  @Test func aSlotWithFourPlacesHeldAMinuteStartsALeaf() {
    var captures = F.run("a", from: 0, to: 1200)
    captures += F.run("b", from: 1200, to: 1440)
    captures += F.run("c", from: 1440, to: 1560, app: "Notes", bundle: "com.apple.Notes", title: "Packing list")
    captures += F.run("d", from: 1560, to: 1680, app: "Mail", bundle: "com.apple.mail", title: "Hotel booking")
    captures += F.run("e", from: 1680, to: 1800, app: "Calendar", bundle: "com.apple.iCal", title: "December")
    let plan = PeriodPlanner.plan(HourSource(window: F.window, captures: captures))
    #expect(plan.leaves.count == 2)
    #expect(plan.leaves[0].end == F.start + 1200)
  }

  @Test func aLockMarkerOrALongGapEndsALeaf() {
    let captures = F.run("a", from: 0, to: 1200)
    let locked = HourSource(window: F.window, captures: captures, markers: [(at: F.start + 570, kind: .screenLocked)])
    #expect(PeriodPlanner.plan(locked).leaves.count == 2)
    let unlocked = HourSource(window: F.window, captures: captures, markers: [(at: F.start + 570, kind: .quit)])
    #expect(PeriodPlanner.plan(unlocked).leaves.count == 1)

    let gap = F.run("a", from: 0, to: 360) + F.run("b", from: 960, to: 1200)
    let plan = PeriodPlanner.plan(HourSource(window: F.window, captures: gap))
    #expect(plan.leaves.count == 2)
  }

  @Test func leavesStayInsideTheHour() {
    let captures = F.run("a", from: 3000, to: 3600) + [F.capture("late", at: F.window.end + 30)]
    let plan = PeriodPlanner.plan(HourSource(window: F.window, captures: captures))
    #expect(plan.leaves.count == 1)
    #expect(plan.leaves[0].end == F.window.end)
    #expect(!plan.segments.flatMap(\.captureIDs).contains("late"))
  }

  @Test func aSealedPlanIsReusedUntilTheCaptureSetChanges() {
    let captures = F.run("a", from: 0, to: 1800)
    let fresh = PeriodPlanner.plan(HourSource(window: F.window, captures: captures))
    var sealed = fresh
    sealed.leaves = [Leaf(id: "l1", start: F.start, end: F.start + 1800, segmentIDs: ["s1"])]
    sealed.segments = [Segment(id: "s1", leafID: "l1", from: F.start, to: F.start + 1800, bundleID: F.cursor, appName: "Cursor",
                               title: "tokenizer.rs — kyoto-trip", host: nil, activityID: nil, threadID: nil, typed: false,
                               seconds: 1800, captureIDs: captures.map(\.capture.id))]
    let activity = Activity(id: 7, firstCaptureID: "a0", lastCaptureID: "a29", startAt: F.start, endAt: F.start + 1800, captureCount: 30, isOpen: false, threadID: 3)
    let reused = PeriodPlanner.plan(HourSource(window: F.window, captures: captures, activities: [activity], sealedPlan: sealed))
    #expect(reused.leaves == sealed.leaves)
    #expect(reused.segments[0].activityID == 7 && reused.segments[0].threadID == 3)

    let forgotten = Array(captures.dropLast(5))
    let replanned = PeriodPlanner.plan(HourSource(window: F.window, captures: forgotten, sealedPlan: sealed))
    #expect(replanned.captureIDsHash != sealed.captureIDsHash)
    #expect(!replanned.segments.flatMap(\.captureIDs).contains("a29"))
  }

  // MARK: Facts

  @Test func factsCarryTheForgetKeysAndRefs() throws {
    let captures = F.run("a", from: 0, to: 600) + F.run("b", from: 600, to: 1200, app: "Safari", bundle: F.safari, title: "Kyoto temples", host: "travel.example.com")
    let activities = [
      Activity(id: 11, firstCaptureID: "a0", lastCaptureID: "a9", startAt: F.start, endAt: F.start + 600, captureCount: 10, isOpen: false, threadID: 2),
      Activity(id: 12, firstCaptureID: "b0", lastCaptureID: "b9", startAt: F.start + 600, endAt: F.start + 1200, captureCount: 10, isOpen: false, threadID: 1),
    ]
    let threads = [
      ActivityThread(id: 1, name: "Kyoto trip", summary: "", createdAt: 0, lastSeenAt: 0),
      ActivityThread(id: 2, name: "tokenizer", summary: "", createdAt: 0, lastSeenAt: 0),
    ]
    let source = HourSource(window: F.window, captures: captures, activities: activities, threads: threads, rewritableActivityIDs: [12])
    let facts = PeriodPlanner.facts(source, plan: PeriodPlanner.plan(source))
    #expect(facts.bundleIDs == [F.safari, F.cursor].sorted())
    #expect(facts.hosts == ["travel.example.com"])
    #expect(facts.captureIDs.count == 20)
    #expect(facts.activityRefs == ["a1": 11, "a2": 12])
    #expect(facts.rewriteRefs == ["a2"])
    #expect(Set(facts.roster.values) == [1, 2])
    #expect(facts.activeMinutes == 19.5)  // the last capture stands for 30 s
    let json = try JSONSerialization.jsonObject(with: Data(facts.json().utf8)) as? [String: Any]
    #expect(json?["bundleIDs"] is [String] && json?["hosts"] is [String] && json?["captureIDs"] is [String])
    #expect(HourFacts.decode(facts.json()) == facts)
  }

  @Test func lowInformationIsNotLowCoverage() {
    let quiet = HourSource(window: F.window, captures: F.run("a", from: 0, to: 3600, text: { _ in ["Chapter 4 — rivers of Kyoto"] }))
    #expect(PeriodPlanner.facts(quiet, plan: PeriodPlanner.plan(quiet)).lowInfo)

    // Reading one PDF with most frames skipped: little text because little was read, not because little happened.
    var skipped = F.run("a", from: 0, to: 3600, app: "Preview", bundle: "com.apple.Preview", title: "kyoto-guide.pdf")
    for i in skipped.indices where i % 5 != 0 { skipped[i].capture.ocrState = .skipped }
    let source = HourSource(window: F.window, captures: skipped)
    let facts = PeriodPlanner.facts(source, plan: PeriodPlanner.plan(source))
    #expect(facts.textCoverage < 0.5)
    #expect(!facts.lowInfo)

    let typed = HourSource(window: F.window, captures: F.run("a", from: 0, to: 3600), typingCaptureIDs: ["a3"])
    #expect(!PeriodPlanner.facts(typed, plan: PeriodPlanner.plan(typed)).lowInfo)
  }

  @Test func readinessWaitsForTheHourToSettle() {
    let w = F.window
    #expect(!PeriodPlanner.isReady(window: w, now: w.end + 60, ocrResolved: true))
    #expect(PeriodPlanner.isReady(window: w, now: w.end + 300, ocrResolved: true))
    #expect(!PeriodPlanner.isReady(window: w, now: w.end + 600, ocrResolved: false))
    #expect(PeriodPlanner.isReady(window: w, now: w.end + 900, ocrResolved: false))
  }

  // MARK: Quotas

  @Test func tierQuotasFollowThePlan() {
    #expect(TierQuota.newTextTokens(.lean) == 1_500 && TierQuota.newTextTokens(.standard) == 8_000 && TierQuota.newTextTokens(.detailed) == 16_000)
    #expect(TierQuota.noveltyThreshold(.standard) == 0.5 && TierQuota.noveltyThreshold(.detailed) == 0.7)
    #expect(TierQuota.endStateReserve(.lean) == 0.6 && TierQuota.endStateReserve(.standard) == 0.2)
    #expect(TierQuota.visibleOutputCap(.lean) == 1_200 && TierQuota.visibleOutputCap(.detailed) == 7_000)
    #expect(TierQuota.arrayCaps(.detailed).artifacts == 8 && TierQuota.arrayCaps(.lean).leafThreads == 0)

    for leaves in [1, 2, 4, 6] {
      let l = TierQuota.limits(.standard, leafCount: leaves, rewriteCount: 0)
      let hourWidth = l.hourTitle + l.hourSummary + l.hourThreads * (l.threadLabel + l.threadDid + l.threadLeftOff)
        + l.outcomes * l.outcomeText + l.open * l.openText
      #expect(Double(hourWidth) * 1.2 / 2.4 <= 4000 * 0.35 + 1)
      let leafWidth = l.leafTitle + l.leafSummary + l.leafThreads * (l.leafDid + l.leafLeftOff) + l.artifacts * l.artifactName + l.people * l.personName
      #expect(Double(leafWidth) * 1.2 / 2.4 <= 4000 * 0.65 / Double(leaves) + 30)
      #expect(l.maxOutputTokens > l.visibleTokens)
    }
    let roomy = TierQuota.limits(.standard, leafCount: 6, rewriteCount: 0)
    let tight = TierQuota.limits(.standard, leafCount: 6, rewriteCount: 20)
    #expect(tight.leafSummary < roomy.leafSummary)
    #expect(TierQuota.limits(.lean, leafCount: 1, rewriteCount: 0).leafSummary <= 120)
    #expect(TokenEstimate.estimate("abcdefg") == 2)
    #expect(TokenEstimate.estimate("京都旅行") == 4)
  }
}
