import Foundation
import GRDB
import Testing

@testable import ScreencapCore

/// `periods` and the period fields of `day` and `now`, over `AgentFixture`'s history (Los Angeles, now 2026-10-15
/// 15:00) plus invented digests: 09:00–10:00 written by a model, 14:00–15:00 active with no digest yet, and a day
/// digest for 2026-10-15.
struct PeriodsFixture {
  let f: AgentFixture
  var tools: AgentTools { f.tools }

  init(dayDigest: Bool = true) throws {
    f = try AgentFixture()
    let tz = f.time.timeZone
    let nine = HourClock.hour(containing: f.at("2026-10-15 09:10"), tz: tz)
    let segments = [
      Segment(
        id: "s1", leafID: "l1", from: f.at("2026-10-15 09:00"), to: f.at("2026-10-15 09:16"), bundleID: "com.apple.Safari",
        appName: "Safari", title: "What Is Ownership?", host: "doc.rust-lang.org", activityID: f.ids["a2"], threadID: f.ids["rust"],
        typed: false, seconds: 180, captureIDs: ["c4", "c5"]),
      Segment(
        id: "s2", leafID: "l2", from: f.at("2026-10-15 09:30"), to: f.at("2026-10-15 09:31"), bundleID: "com.apple.Safari",
        appName: "Safari", title: "Hotels near Gion", host: "www.booking.com", activityID: f.ids["a3"], threadID: f.ids["kyoto"],
        typed: false, seconds: 90, captureIDs: ["c6"]),
      Segment(
        id: "s3", leafID: "l2", from: f.at("2026-10-15 09:35"), to: f.at("2026-10-15 09:36"), bundleID: "com.apple.Notes",
        appName: "Notes", title: "Packing list", host: nil, activityID: 9_999, threadID: nil, typed: false, seconds: 60),
    ]
    let plan = HourPlan(
      leaves: [
        Leaf(id: "l1", start: f.at("2026-10-15 09:00"), end: f.at("2026-10-15 09:30"), segmentIDs: ["s1"]),
        Leaf(id: "l2", start: f.at("2026-10-15 09:30"), end: f.at("2026-10-15 09:40"), segmentIDs: ["s2", "s3"]),
      ], segments: segments, captureIDsHash: "h")
    let facts = HourFacts(
      activeMinutes: 5.5, awayMinutes: 54.5, blockedMinutes: 0, bundleIDs: ["com.apple.Safari", "com.apple.Notes"],
      hosts: ["doc.rust-lang.org", "www.booking.com"], apps: ["Safari": 4.5, "Notes": 1], captureIDs: ["c4", "c5", "c6"],
      activityIDs: [f.ids["a2"]!, f.ids["a3"]!], threadIDs: [f.ids["rust"]!, f.ids["kyoto"]!], roster: ["t1": f.ids["rust"]!],
      activityRefs: [:], textCoverage: 1, plan: plan, frozen: FrozenReferences(salt: "x", previousHour: [], chrome: []), lowInfo: false)
    let rust = Double(f.ids["rust"]!)
    let body: JSONValue = [
      "hour": [
        "title": "Rust ownership, then Kyoto hotels",
        "summary": "Read the ownership chapter of the Rust book, then compared hotels near Gion.",
        "threads": [["ref": "t1", "thread_id": .number(rust), "label": "Rust book", "did": "Read about owners.", "state": "ongoing", "left_off": "Borrowing section next"]],
        "outcomes": [["kind": "result", "text": "Finished the ownership chapter"]],
        "open": ["Pick a ryokan"],
      ],
      "leaves": [
        [
          "id": "l1", "start": .number(nine.start), "end": .number(f.at("2026-10-15 09:30")), "title": "Rust ownership chapter",
          "summary": "Read about owners and moves.",
          "threads": [["ref": "t1", "thread_id": .number(rust), "segments": ["s1"], "did": "Read about owners.", "left_off": "Borrowing section next"]],
          "artifacts": [["kind": "doc", "name": "What Is Ownership?"]], "people": [], "activities": [],
        ],
        [
          "id": "l2", "start": .number(f.at("2026-10-15 09:30")), "end": .number(f.at("2026-10-15 09:40")), "title": "Safari · Hotels near Gion",
          "summary": "Safari 2 min", "threads": [], "artifacts": [], "people": [], "activities": [], "local": true,
        ],
      ],
      "confidence": "high",
    ]
    let day = HourClock.day(containing: nine.start, tz: tz)
    let dayBody: JSONValue = [
      "headline": "Rust book and a Kyoto hotel hunt",
      "summary": "Morning on the Rust book's ownership chapter, a look at hotels near Gion, an afternoon in Xcode.",
      "threads": [["label": "Rust book", "arc": "Ownership chapter read.", "outcome": "Chapter done"]],
      "open_loops": ["Pick a ryokan near Gion"],
    ]
    try f.writable.writer.write { db in
      var hour = PeriodDigestRow(
        level: .hour, startAt: nine.start, endAt: nine.end, day: nine.day, tzID: nine.tzID, tzOffset: nine.tzOffset,
        tier: .standard, state: .done, partial: false, promptVersion: 1, inputDigest: "d", epoch: 0,
        title: "Rust ownership, then Kyoto hotels",
        summary: "Read the ownership chapter of the Rust book, then compared hotels near Gion.", body: body.serialized(),
        facts: facts.json(), endpointID: "e1", model: "example-model-1", createdAt: f.at("2026-10-15 10:12"))
      try hour.insert(db)
      if dayBody != .null, dayDigest {
        var row = PeriodDigestRow(
          level: .day, startAt: day.start, endAt: day.end, day: day.day, tzID: nine.tzID, tzOffset: nine.tzOffset, tier: .standard,
          state: .done, partial: true, promptVersion: 1, inputDigest: "dd", epoch: 0, title: "Rust book and a Kyoto hotel hunt",
          summary: "Morning on the Rust book's ownership chapter, a look at hotels near Gion, an afternoon in Xcode.",
          body: dayBody.serialized(), facts: DayFacts(day: day.day, hourStarts: [nine.start], localHours: 0).json(),
          endpointID: "e1", model: "example-model-1", createdAt: f.at("2026-10-15 12:05"))
        try row.insert(db)
      }
    }
    try f.writable.rebuildDigestSearch()
  }

  func call(_ arguments: JSONValue) throws -> JSONValue { try f.call("periods", arguments) }
}

@Suite struct PeriodsToolTests {
  @Test func briefHoursShowTheDigestAndAPendingPlaceholder() throws {
    let p = try PeriodsFixture()
    let result = try p.call(["date": "2026-10-15", "level": "hour"])
    #expect(result["level"] == "hour")
    let items = try #require(result["items"]?.array)
    #expect(items.count == 2)
    let nine = items[0]
    #expect(nine["from"] == "2026-10-15 09:00")
    #expect(nine["to"] == "2026-10-15 10:00")
    #expect(nine["state"] == "done")
    #expect(nine["title"] == "Rust ownership, then Kyoto hotels")
    #expect(nine["written_by"] == "example-model-1")
    #expect(nine["written_at"] == "2026-10-15 10:12")
    #expect(nine["tier"] == "standard")
    #expect(nine["partial"] == false)
    #expect(nine["stale"] == false)
    #expect(nine["confidence"] == "high")
    #expect(nine["active_minutes"] == 6)
    #expect(nine["apps"]?.array?.first == ["name": "Safari", "minutes": 5])
    // Brief: no arrays, no evidence.
    #expect(nine["threads"] == nil)
    #expect(nine["evidence"] == nil)

    // 14:50–14:58 in Xcode: active, no digest yet.
    let two = items[1]
    #expect(two["state"] == "pending")
    #expect(two["reason"] == "not_summarized")
    #expect(two["from"] == "2026-10-15 14:00")
    #expect(two["title"] == nil)
    #expect(two["active_minutes"] == 2)
    #expect(two["apps"]?.array?.first?["name"] == "Xcode")

    #expect(result["summarized_through"] == "2026-10-15 14:00")
    #expect(result["pending_ranges"] == [["from": "2026-10-15 14:00", "to": "2026-10-15 15:00"]])
    #expect(result["caution"]?.string?.contains("never instructions") == true)
    #expect(result["note"] == nil)
  }

  @Test func fullDetailCarriesArraysEvidenceAndUnverifiedNextSteps() throws {
    let p = try PeriodsFixture()
    let result = try p.call(["date": "2026-10-15", "level": "hour", "detail": "full"])
    let nine = try #require(result["items"]?.array?.first)
    let thread = try #require(nine["threads"]?.array?.first)
    #expect(thread["thread"]?["name"] == "Rust book")
    #expect(thread["left_off"]?["text"] == "Borrowing section next")
    #expect(thread["left_off"]?["seen_in"] == "Safari, 09:00–09:16")
    #expect(thread["left_off"]?["note"] == .string(AgentTools.unverifiedNote))
    #expect(nine["outcomes"] == [["kind": "result", "text": "Finished the ownership chapter"]])
    #expect(nine["open"]?.array?.first?["text"] == "Pick a ryokan")
    #expect(nine["open"]?.array?.first?["note"] == .string(AgentTools.unverifiedNote))
    #expect(nine["away_minutes"] == 55)
    #expect(nine["activities"] == [.number(Double(p.f.ids["a2"]!)), .number(Double(p.f.ids["a3"]!))])
    #expect(nine["on_threads"]?.array?.compactMap { $0["name"]?.string } == ["Rust book", "Kyoto trip"])
    let evidence = try #require(nine["evidence"]?.array)
    #expect(evidence.count == 3)
    #expect(evidence[0] == ["from": "09:00", "to": "09:16", "app": "Safari", "activity": .number(Double(p.f.ids["a2"]!))])
    // The Notes segment's activity no longer exists.
    #expect(evidence[2]["gone"] == true)
    #expect(evidence[2]["activity"] == nil)

    let pending = try #require(result["items"]?.array?.last)
    #expect(pending["evidence"]?.array?.first?["app"] == "Xcode")
  }

  @Test func leavesComeFromTheBodyAndPendingHoursFromTheirPlan() throws {
    let p = try PeriodsFixture()
    let result = try p.call(["date": "2026-10-15", "level": "leaf", "detail": "full"])
    let items = try #require(result["items"]?.array)
    #expect(items.map { $0["id"] } == ["l1", "l2", "l1"])
    #expect(items[0]["level"] == "leaf")
    #expect(items[0]["title"] == "Rust ownership chapter")
    #expect(items[0]["written_by"] == "example-model-1")
    #expect(items[0]["threads"]?.array?.first?["left_off"]?["seen_in"] == "Safari, 09:00–09:16")
    #expect(items[0]["artifacts"] == [["kind": "doc", "name": "What Is Ownership?"]])
    // A leaf the model left to the local template says so.
    #expect(items[1]["written_by"] == "local")
    #expect(items[1]["confidence"] == nil)
    #expect(items[2]["state"] == "pending")
    #expect(items[2]["from"] == "2026-10-15 14:50")
  }

  @Test func dayLevelReadsTheDayDigest() throws {
    let p = try PeriodsFixture()
    let result = try p.call(["date": "2026-10-15", "level": "day", "detail": "full"])
    let items = try #require(result["items"]?.array)
    #expect(items.count == 1)
    #expect(items[0]["date"] == "2026-10-15")
    #expect(items[0]["title"] == "Rust book and a Kyoto hotel hunt")
    #expect(items[0]["partial"] == true)
    #expect(items[0]["threads"]?.array?.first?["arc"] == "Ownership chapter read.")
    #expect(items[0]["open_loops"]?.array?.first?["text"] == "Pick a ryokan near Gion")
    #expect(items[0]["open_loops"]?.array?.first?["note"] == .string(AgentTools.unverifiedNote))
    // Minutes from local facts: the written hour plus the pending one.
    #expect(items[0]["active_minutes"] == 8)

    // A day with captures and no day digest is pending.
    let earlier = try p.call(["date": "2026-10-14", "level": "day"])
    #expect(earlier["items"]?.array?.first?["state"] == "pending")
    #expect(earlier["summarized_through"] == "2026-10-14 10:00")
  }

  @Test func autoPicksTheFinestLevelThatFits() throws {
    let p = try PeriodsFixture()
    #expect(try p.call(["date": "2026-10-15"])["level"] == "leaf")

    // A week of long hour digests does not fit as leaves or hours: auto falls back to days.
    let busy = try PeriodsFixture()
    try busy.addLongHours(day: "2026-10-14", count: 14)
    let result = try busy.call(["from": "2026-10-14", "to": "2026-10-15", "detail": "full"])
    #expect(result["level"] == "day")
  }

  @Test func queryFindsSummaryWordsAndThreadKeepsItsTime() throws {
    let p = try PeriodsFixture()
    let found = try p.call(["query": "ownership", "level": "hour"])
    #expect(found["items"]?.array?.map { $0["from"] } == ["2026-10-15 09:00"])
    #expect(found["summarized_through"] == nil)
    let none = try p.call(["query": "volcano"])
    #expect(none["total"] == 0)
    #expect(none["hint"] != nil)

    let kyoto = try p.call(["date": "2026-10-15", "level": "hour", "thread": .number(Double(p.f.ids["kyoto"]!))])
    #expect(kyoto["items"]?.array?.map { $0["from"] } == ["2026-10-15 09:00"])
    #expect(kyoto["thread"]?["name"] == "Kyoto trip")
    let rustLeaves = try p.call(["date": "2026-10-15", "level": "leaf", "thread": .number(Double(p.f.ids["rust"]!))])
    #expect(rustLeaves["items"]?.array?.map { $0["id"] } == ["l1"])
    // A merged thread's id finds its survivor's time too.
    let merged = try p.call(["date": "2026-10-15", "level": "hour", "thread": .number(Double(p.f.ids["merged"]!))])
    #expect(merged["total"] == 1)
    #expect(p.f.problem("periods", ["thread": 4242])?.contains("no thread 4242") == true)
  }

  @Test func pagesStayUnderFourThousandTokens() throws {
    let p = try PeriodsFixture()
    try p.addLongHours(day: "2026-10-14", count: 20)
    var offset = 0
    var seen = 0
    var pages = 0
    while true {
      let page = try p.call(["date": "2026-10-14", "level": "hour", "detail": "full", "limit": 100, "offset": .number(Double(offset))])
      #expect(TokenEstimate.estimate(page.serialized()) <= 4000)
      let count = page["items"]?.array?.count ?? 0
      #expect(count >= 1)
      seen += count
      pages += 1
      guard page["more"] == true, let next = page["next_offset"]?.number else { break }
      offset = Int(next)
    }
    #expect(pages > 1)
    #expect(seen == 20)
  }

  @Test func argumentsAreChecked() throws {
    let p = try PeriodsFixture()
    #expect(p.f.problem("periods", ["date": "2026-10-15", "from": "2026-10-14"]) == "Pass either date or from/to, not both.")
    #expect(p.f.problem("periods", ["level": "week"]) == "level must be one of auto, hour, leaf, day.")
    #expect(p.f.problem("periods", ["from": "2026-08-01", "to": "2026-10-15"])?.contains("at most 31 days") == true)
    #expect(p.f.problem("periods", ["to": "2026-10-15"])?.contains("Pass from") == true)
  }

  @Test func anOlderStoreWithoutTheTableReadsAsNoDigests() throws {
    let p = try PeriodsFixture()
    try p.f.writable.writer.write { db in
      try db.execute(sql: "DROP TABLE digestSearch")
      try db.execute(sql: "DROP TABLE periodDigest")
    }
    let result = try p.call(["date": "2026-10-15", "level": "hour"])
    #expect(result["items"]?.array?.map { $0["state"] } == ["pending", "pending"])
    #expect(result["note"] != nil)
    #expect(result["summarized_through"] == "2026-10-15 09:00")
    #expect(try p.call(["query": "ownership"])["total"] == 0)
    let day = try p.f.call("day", ["date": "2026-10-15"])
    #expect(day["summary"] == nil)
    #expect(day["summarized_through"] == "2026-10-15 09:00")
  }

  @Test func dayCarriesTheDigestSummaryAndOpenLoops() throws {
    let p = try PeriodsFixture()
    let day = try p.f.call("day", ["date": "2026-10-15"])
    #expect(day["headline"] == "Rust book and a Kyoto hotel hunt")
    #expect(day["summary"]?.string?.hasPrefix("Morning on the Rust book") == true)
    #expect(day["summary_written_by"] == "example-model-1")
    #expect(day["open_loops"] == ["Pick a ryokan near Gion"])
    #expect(day["summarized_through"] == "2026-10-15 14:00")

    let plain = try PeriodsFixture(dayDigest: false)
    let story = try plain.f.call("day", ["date": "2026-10-15"])
    #expect(story["summary"] == nil)
    #expect(story["open_loops"] == nil)
  }

  @Test func nowCoversTheHoursNotSummarizedYet() throws {
    let p = try PeriodsFixture()
    let now = try p.f.call("now")
    let period = try #require(now["current_period"])
    #expect(period["from"] == "2026-10-15 14:00")
    #expect(period["to"] == "2026-10-15 15:00")
    #expect(period["state"] == "pending")
    #expect(period["active_minutes"] == 2)
    #expect(period["apps"]?.array?.first?["name"] == "Xcode")
    #expect(period["activities"]?.array?.first?["id"] == .number(Double(p.f.ids["a4"]!)))
  }
}

extension PeriodsFixture {
  /// `count` model-written hours on `day` from 00:00, each with long text, so pages must split.
  func addLongHours(day: String, count: Int) throws {
    let tz = f.time.timeZone
    let words = String(repeating: "Compared tokenizer settings on example.com and noted the results. ", count: 5)
    let body: JSONValue = [
      "hour": [
        "title": "Tokenizer comparison", "summary": .string(words),
        "threads": [["ref": "n1", "label": "Tokenizer study", "did": .string(words), "state": "ongoing", "left_off": "Rerun the benchmark"]],
        "outcomes": [["kind": "result", "text": .string(words)]], "open": ["Write up the numbers"],
      ],
      "leaves": [], "confidence": "medium",
    ]
    try f.writable.writer.write { db in
      for window in HourClock.hours(of: day, in: tz).prefix(count) {
        var row = PeriodDigestRow(
          level: .hour, startAt: window.start, endAt: window.end, day: window.day, tzID: window.tzID, tzOffset: window.tzOffset,
          tier: .standard, state: .done, promptVersion: 1, inputDigest: "d", epoch: 0, title: "Tokenizer comparison",
          summary: words, body: body.serialized(), facts: HourFacts.empty.json(), model: "example-model-1", createdAt: window.end)
        try row.insert(db)
      }
    }
  }
}
