import Foundation
import GRDB
import Testing

@testable import ScreencapCore

/// A model service that answers from a closure and records what it was sent. Invented data only.
final class FakeLLM: LLMClient, @unchecked Sendable {
  let endpoint = LLMEndpoint(kind: .responses, baseURL: "https://llm.example.test/v1", model: "test-model", apiKey: "test-key")!
  let readsImages: Bool
  private let lock = NSLock()
  private var sent: [LLMRequest] = []
  let handler: @Sendable (LLMRequest, Int) async throws -> LLMResponse

  init(readsImages: Bool = false, handler: @escaping @Sendable (LLMRequest, Int) async throws -> LLMResponse = { request, _ in FakeLLM.answer(request) }) {
    self.readsImages = readsImages
    self.handler = handler
  }

  var requests: [LLMRequest] { lock.withLock { sent } }
  var hourRequests: [LLMRequest] { requests.filter { $0.schema.name == "hour_digest" } }

  func complete(_ request: LLMRequest) async throws -> LLMResponse {
    let count = lock.withLock {
      sent.append(request)
      return sent.count
    }
    return try await handler(request, count)
  }

  /// A valid answer for an hour or a day call.
  static func answer(_ request: LLMRequest, activities: [JSONValue] = [], usage: LLMUsage = LLMUsage(uncached: 900, output: 300)) -> LLMResponse {
    if request.schema.name == "day_digest" {
      return LLMResponse(
        json: .object([
          ("headline", .string("Tokenizer day")), ("summary", .string("Worked on the tokenizer and read about the Kyoto trip.")),
          ("threads", .array([])), ("open_loops", .array([])),
        ]), finish: .stop, usage: usage, model: "test-model", latencyMS: 5)
    }
    return LLMResponse(
      json: .object([
        (
          "hour",
          .object([
            ("title", .string("Tokenizer merge ranks")), ("summary", .string("Reworked the tokenizer merge ranks.")),
            ("threads", .array([])), ("outcomes", .array([])), ("open", .array([])),
          ])
        ),
        (
          "leaves",
          .array([
            .object([
              ("id", .string("l1")), ("title", .string("Tokenizer")), ("summary", .string("Merge ranks.")),
              ("activities", .array(activities)),
            ])
          ])
        ),
        ("confidence", .string("medium")),
      ]), finish: .stop, usage: usage, model: "test-model", latencyMS: 5)
  }

  func imageParts() -> Int {
    requests.reduce(0) { total, request in
      total + request.parts.filter { if case .image = $0 { return true } else { return false } }.count
    }
  }
}

final class TestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Double
  init(_ value: Double) { self.value = value }
  func now() -> Double { lock.withLock { value } }
  func set(_ new: Double) { lock.withLock { value = new } }
  func advance(_ seconds: Double) { lock.withLock { value += seconds } }
}

final class TestSettings: @unchecked Sendable {
  private let lock = NSLock()
  private var value: AnalysisSettings
  init(_ value: AnalysisSettings) { self.value = value }
  var current: AnalysisSettings { lock.withLock { value } }
  func update(_ change: (inout AnalysisSettings) -> Void) { lock.withLock { change(&value) } }
}

enum DigesterFixture {
  static let utc = TimeZone(identifier: "UTC")!
  /// 2026-01-01 00:00 UTC.
  static let t0: Double = 1_767_225_600
  static let h10 = t0 + 10 * 3_600
  static let h9 = t0 + 9 * 3_600
  /// Twenty minutes after 10:00–11:00 ended: that hour is ready.
  static let afterH10 = h10 + 3_600 + 1_200

  static func analysis(_ change: (inout AnalysisSettings) -> Void = { _ in }) -> AnalysisSettings {
    var settings = AnalysisSettings()
    settings.enabled = true
    settings.model = "test-model"
    settings.baseURL = "https://llm.example.test/v1"
    change(&settings)
    return settings
  }

  static func digester(
    _ database: AppDatabase, client: FakeLLM?, clock: TestClock, settings: TestSettings = TestSettings(analysis()),
    textOnly: Bool = false, location: StoreLocation? = nil
  ) -> PeriodDigester {
    PeriodDigester(
      database: database, client: { client },
      config: {
        DigesterConfig(
          tz: utc, language: .english, textOnly: textOnly, analysis: settings.current, location: location, now: { clock.now() })
      })
  }

  /// An hour of work: an editor on the tokenizer and a page about a Kyoto trip, ten minutes each in turn, a capture
  /// every 30 s. `sketch` replaces the browser with a design tool showing little text, framed on disk.
  @discardableResult
  static func hour(
    _ database: AppDatabase, start: Double, prefix: String = "c", sketchFrames location: StoreLocation? = nil, secret: Bool = false,
    pendingOCR: Bool = false
  ) throws -> [String] {
    var ids: [String] = []
    for i in 0..<120 {
      let id = "\(prefix)\(Int(start))-\(i)"
      let editor = (i / 20) % 2 == 0
      let context =
        editor
        ? ForegroundContext(bundleID: "com.example.editor", appName: "Editor", windowTitle: "tokenizer.swift")
        : (location != nil
          ? ForegroundContext(bundleID: "com.example.sketch", appName: "Sketch", windowTitle: "Poster")
          : ForegroundContext(bundleID: "com.example.browser", appName: "Browser", windowTitle: "Kyoto trip", urlHost: "example.com"))
      var framePath: String?
      if let location, !editor {
        framePath = "Frames/\(id).heic"
        let url = location.url(framePath!)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FrameEncoder.writeHEIC(screen(width: 320, height: 200, boxes: [(CGRect(x: 20, y: 20, width: 100, height: 60), 0.3)]), to: url)
      }
      let pending = pendingOCR && i == 119
      try database.insert(
        Capture(
          id: id, at: start + Double(i) * 30, trigger: .timer, displayID: 1, isFocusedDisplay: true, context: context, framePath: framePath,
          thumbPath: nil, pixelWidth: 320, pixelHeight: 200, dHash: Int64(i), duplicateOf: nil, ocrState: pending ? .pending : .done))
      if !pending {
        let text: String
        if editor {
          text = "func mergeRanks\(i)() tokenizer vocabulary pair \(i * 7) rank table entry \(i * 13)"
        } else if location != nil {
          text = secret ? "key sk-proj-ABCDEFGHIJKLMNOPQRSTUVWXYZ012345" : "Canvas \(i % 3)"
        } else {
          text = "Kyoto trip day \(i) temple garden visit \(i * 3) ryokan booking note \(i * 11)"
        }
        try database.saveOCR(captureID: id, lines: [OCRLine(text: text, x: 0.1, y: 0.3, width: 0.6, height: 0.03)], milliseconds: 1)
      }
      ids.append(id)
    }
    return ids
  }

  static func spendRow(_ database: AppDatabase, day: String, tokens: Int) throws {
    try database.writer.write { db in
      try db.execute(
        sql: "INSERT INTO modelSpend (day, endpointID, purpose, calls, reservedTokens, inputTokens) VALUES (?, 'seed', 'hour', 1, 0, ?)",
        arguments: [day, tokens])
    }
  }

  static func today(_ at: Double) -> String { HourClock.day(containing: at, tz: utc).day }
}

@Suite struct PeriodDigesterTests {
  typealias F = DigesterFixture

  @Test func anHourIsWrittenOnlyOnceItIsReady() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10, pendingOCR: true)
    let client = FakeLLM()
    let clock = TestClock(F.h10 + 3_600 + 200)
    let digester = F.digester(database, client: client, clock: clock)

    _ = try await digester.advance()
    #expect(try database.digest(level: .hour, startAt: F.h10) == nil)  // less than five minutes after the hour
    clock.set(F.h10 + 3_600 + 400)
    _ = try await digester.advance()
    #expect(try database.digest(level: .hour, startAt: F.h10) == nil)  // OCR still pending
    clock.set(F.h10 + 3_600 + 1_000)
    let report = try await digester.advance()
    let row = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(row.state == .done)
    #expect(row.title == "Tokenizer merge ranks")
    #expect(row.model == "test-model")
    #expect(report.wroteHours == 1)
    #expect(client.hourRequests.count == 1)
  }

  @Test func withoutAModelHoursGetTheLocalTemplate() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let digester = F.digester(database, client: nil, clock: TestClock(F.afterH10))
    let report = try await digester.advance()
    let row = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(row.state == .local)
    #expect(row.reason == "unconfigured")
    #expect(row.title?.isEmpty == false)
    #expect(report.local >= 1)
  }

  @Test func analysisOffWritesNothing() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let digester = F.digester(database, client: nil, clock: TestClock(F.afterH10), settings: TestSettings(AnalysisSettings()))
    _ = try await digester.advance()
    #expect(try database.digests(level: nil, from: 0, to: .greatestFiniteMagnitude).isEmpty)
  }

  @Test func theBudgetStepsTheTierDownAndDefersAtTheCap() async throws {
    // 85% used: standard becomes lean.
    do {
      let (_, database) = try temporaryStore()
      try F.hour(database, start: F.h10)
      try F.spendRow(database, day: F.today(F.afterH10), tokens: 850_000)
      let settings = TestSettings(F.analysis { $0.dailyTokenCap = 1_000_000 })
      _ = try await F.digester(database, client: FakeLLM(), clock: TestClock(F.afterH10), settings: settings).advance()
      let row = try #require(try database.digest(level: .hour, startAt: F.h10))
      #expect(row.state == .done)
      #expect(row.tier == .lean)
      #expect(row.reason == "stepdown")
    }
    // 92% used with the detailed tier: two steps down, to lean.
    do {
      let (_, database) = try temporaryStore()
      try F.hour(database, start: F.h10)
      try F.spendRow(database, day: F.today(F.afterH10), tokens: 920_000)
      let settings = TestSettings(F.analysis { $0.dailyTokenCap = 1_000_000; $0.tier = .detailed })
      _ = try await F.digester(database, client: FakeLLM(), clock: TestClock(F.afterH10), settings: settings).advance()
      #expect(try database.digest(level: .hour, startAt: F.h10)?.tier == .lean)
    }
    // A cap the call would pass: the local template, deferred, and nothing sent or left reserved.
    do {
      let (_, database) = try temporaryStore()
      try F.hour(database, start: F.h10)
      let client = FakeLLM()
      let settings = TestSettings(F.analysis { $0.dailyTokenCap = 100 })
      let report = try await F.digester(database, client: client, clock: TestClock(F.afterH10), settings: settings).advance()
      let row = try #require(try database.digest(level: .hour, startAt: F.h10))
      #expect(row.state == .deferred)
      #expect(row.title?.isEmpty == false)
      #expect(report.deferred == 1)
      #expect(client.requests.isEmpty)
      let spend = try database.spend(day: F.today(F.afterH10))
      #expect(spend.reserved == 0)
      #expect(spend.calls == 0)
    }
  }

  @Test func anOpenBreakerLeavesTheHourPending() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let client = FakeLLM { _, _ in throw LLMError.circuitOpen(until: nil) }
    let report = try await F.digester(database, client: client, clock: TestClock(F.afterH10)).advance()
    let row = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(row.state == .pending)
    #expect(row.title == nil)
    #expect(row.attempts == 0)
    #expect(report.serviceError != nil)
    #expect(try database.spend(day: F.today(F.afterH10)).calls == 0)
  }

  @Test func threeFailedAnswersMakeTheHourFailedWithTheLocalTemplate() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let client = FakeLLM { _, _ in throw LLMError.malformed("no object") }
    let digester = F.digester(database, client: client, clock: TestClock(F.afterH10))
    _ = try await digester.advance()
    #expect(try database.digest(level: .hour, startAt: F.h10)?.state == .pending)
    _ = try await digester.advance()
    let report = try await digester.advance()
    let row = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(row.state == .failed)
    #expect(row.attempts == 3)
    #expect(row.title?.isEmpty == false)
    #expect(row.lastError != nil)
    #expect(report.failed == 1)
    #expect(client.hourRequests.count == 3)
  }

  @Test func theDayDigestIsWrittenWithDeferredHoursAsPartial() async throws {
    let (_, database) = try temporaryStore()
    typealias D = DigestFixture
    try D.written(database, .hour, D.hour(10), title: "Tokenizer merge ranks", summary: "Reworked the merge ranks.")
    let shell = try database.upsertDigestShell(
      level: .hour, window: D.hour(11), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
      facts: D.facts(), now: 1)
    let id = try #require(shell.id)
    #expect(try database.claimDigest(id: id, token: "t", leaseUntil: 1_000_000, epoch: 0, reserve: nil, force: true))
    #expect(
      try database.finishDigest(
        id: id, token: "t",
        write: DigestWrite(
          state: .deferred, reason: "budget", tier: .local, promptVersion: 1, inputDigest: "in", title: "Editor", summary: "Active 50 min.",
          body: nil, facts: D.facts(), model: "local"), spend: nil))
    let client = FakeLLM()
    let clock = TestClock(86_400 + 5 * 3_600)  // 05:00 the next day: the final digest is due
    let report = try await F.digester(database, client: client, clock: clock).advance()
    let day = try #require(try database.digest(level: .day, startAt: 0))
    #expect(day.state == .done)
    #expect(day.partial)
    #expect(day.title == "Tokenizer day")
    #expect(report.wroteDays == 1)
    #expect(try database.digest(level: .hour, startAt: D.hour(11).start)?.state == .deferred)
  }

  @Test func aForgetOfTheHourDuringTheCallIsNeverWrittenBack() async throws {
    for hit in [true, false] {
      let (_, database) = try temporaryStore()
      try F.hour(database, start: F.h10)
      let request =
        hit
        ? ForgetRequest(start: F.h10, end: F.h10 + 3_599)  // captures there
        : ForgetRequest(start: F.h10 + 3_580, end: F.h10 + 3_590)  // none, but the hour's summary overlaps
      let client = FakeLLM { llmRequest, _ in
        _ = try database.forget(request, now: F.afterH10)
        return FakeLLM.answer(llmRequest)
      }
      let report = try await F.digester(database, client: client, clock: TestClock(F.afterH10)).advance()
      #expect(try database.digest(level: .hour, startAt: F.h10) == nil, "hit: \(hit)")
      #expect(report.wroteHours == 0)
      #expect(try DigestFixture.count(database, "SELECT COUNT(*) FROM digestSearch") == 0)
      // The call was made and is accounted for, with nothing left reserved.
      let spend = try database.spend(day: F.today(F.afterH10))
      #expect(spend.reserved == 0)
      #expect(spend.input > 0)
    }
  }

  @Test func anUnrelatedForgetDoesNotVoidTheCall() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let client = FakeLLM { request, _ in
      _ = try database.forget(ForgetRequest(start: F.t0 - 5 * 86_400, end: F.t0 - 5 * 86_400 + 10), now: F.afterH10)
      return FakeLLM.answer(request)
    }
    let before = try database.digestEpoch()
    _ = try await F.digester(database, client: client, clock: TestClock(F.afterH10)).advance()
    #expect(try database.digestEpoch() > before)
    #expect(try database.digest(level: .hour, startAt: F.h10)?.state == .done)
  }

  @Test func twoDigestersOnOneStoreAskOnce() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let client = FakeLLM { request, _ in
      try await Task.sleep(for: .milliseconds(150))
      return FakeLLM.answer(request)
    }
    let clock = TestClock(F.afterH10)
    let app = F.digester(database, client: client, clock: clock)
    let cli = F.digester(database, client: client, clock: clock)
    async let a = app.advance()
    async let b = cli.advance()
    _ = try await (a, b)
    #expect(client.hourRequests.count == 1)
    #expect(try database.digest(level: .hour, startAt: F.h10)?.state == .done)
  }

  @Test func twoDigestersStayWithinTheBudget() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h9, prefix: "a")
    try F.hour(database, start: F.h10, prefix: "b")
    let clock = TestClock(F.afterH10)
    let probe = F.digester(database, client: FakeLLM(), clock: clock)
    let input = try await probe.preview(hourStart: F.h10)
    let reserve = input.estimatedTokens + input.limits.visibleTokens
    let cap = reserve + reserve / 2
    let client = FakeLLM { request, _ in
      try await Task.sleep(for: .milliseconds(150))
      return FakeLLM.answer(request, usage: LLMUsage(uncached: reserve))
    }
    let settings = TestSettings(F.analysis { $0.dailyTokenCap = cap })
    let app = F.digester(database, client: client, clock: clock, settings: settings)
    let cli = F.digester(database, client: client, clock: clock, settings: settings)
    async let a = app.advance()
    async let b = cli.advance()
    _ = try await (a, b)
    #expect(client.hourRequests.count == 1)
    #expect(try database.spend(day: F.today(F.afterH10)).tokens <= cap)
  }

  @Test func theLeaseIsRenewedBeforeARetryAndACutOffAnswerIsAskedAgainWithHalfTheItems() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let clock = TestClock(F.afterH10)
    let seenLease = TestClock(0)
    let client = FakeLLM { request, count in
      if count == 1 {
        clock.advance(500)
        throw LLMError.truncated
      }
      let lease = try await database.reader.read { db in
        try Double.fetchOne(db, sql: "SELECT leaseUntil FROM periodDigest WHERE level = 'hour'")
      }
      seenLease.set(lease ?? 0)
      return FakeLLM.answer(request)
    }
    _ = try await F.digester(database, client: client, clock: clock).advance()
    #expect(seenLease.now() > F.afterH10 + 500)
    let requests = client.hourRequests
    #expect(requests.count == 2)
    let retryText = requests[1].parts.compactMap { if case .text(let text) = $0 { return text } else { return nil } }.joined()
    #expect(retryText.contains("previous answer was cut off"))
    #expect(try database.digest(level: .hour, startAt: F.h10)?.state == .done)
  }

  @Test func anExpiredLeaseIsReclaimedAndCountedAsAnUnknownSpend() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let clock = TestClock(F.afterH10)
    // Seal the hour; the breaker keeps it pending.
    _ = try await F.digester(database, client: FakeLLM { _, _ in throw LLMError.circuitOpen(until: nil) }, clock: clock).advance()
    let row = try #require(try database.digest(level: .hour, startAt: F.h10))
    // Another process claimed it and died mid-call.
    #expect(
      try database.claimDigest(
        id: row.id!, token: "gone", leaseUntil: F.afterH10 + 10, epoch: 0, reserve: (F.today(F.afterH10), "e1", .hour, 5_000)))
    clock.advance(60)
    let client = FakeLLM()
    _ = try await F.digester(database, client: client, clock: clock).advance()
    let after = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(after.state == .done)
    #expect(after.attempts == 1)
    #expect(try database.spend(day: F.today(F.afterH10)).unknownCalls == 1)
  }

  @Test func anInterruptedCallCountsAsAnAttempt() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let client = FakeLLM { _, _ in throw CancellationError() }
    await #expect(throws: CancellationError.self) {
      _ = try await F.digester(database, client: client, clock: TestClock(F.afterH10)).advance()
    }
    let row = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(row.state == .pending)
    #expect(row.attempts == 1)
    let spend = try database.spend(day: F.today(F.afterH10))
    #expect(spend.unknownCalls == 1)
    #expect(spend.reserved > 0)
  }

  @Test func screenshotsOnlyWhenAllowedAndNeverOfASecret() async throws {
    func run(textOnly: Bool, secret: Bool) async throws -> FakeLLM {
      let (location, database) = try temporaryStore()
      try F.hour(database, start: F.h10, sketchFrames: location, secret: secret)
      let client = FakeLLM(readsImages: true)
      let settings = TestSettings(F.analysis { $0.tier = .detailed; $0.sendsImages = true })
      _ = try await F.digester(database, client: client, clock: TestClock(F.afterH10), settings: settings, textOnly: textOnly, location: location)
        .advance()
      #expect(client.hourRequests.count == 1)
      return client
    }
    #expect(try await run(textOnly: false, secret: false).imageParts() >= 1)
    #expect(try await run(textOnly: true, secret: false).imageParts() == 0)
    #expect(try await run(textOnly: false, secret: true).imageParts() == 0)
  }

  @Test func localCaptionsAreRewrittenUnlessChangedMeanwhile() async throws {
    enum Case { case local, changed, model }
    for kind in [Case.local, .changed, .model] {
      let (_, database) = try temporaryStore()
      let ids = try F.hour(database, start: F.h10)
      let activity = try database.insert(
        Activity(
          firstCaptureID: ids[20], lastCaptureID: ids[39], startAt: F.h10 + 600, endAt: F.h10 + 1_170, captureCount: 20, isOpen: false,
          caption: "Browser: Kyoto trip", title: "Kyoto trip"))
      let id = try #require(activity.id)
      try database.record(
        DecisionRecord(
          kind: "caption", subject: "activity:\(id)", answer: "Browser: Kyoto trip", probability: nil,
          model: kind == .model ? "another-model" : "local", inputTokens: 0, costUSD: 0, latencyMS: 0, createdAt: F.h10 + 1_200))
      let rewrite: JSONValue = .object([
        ("ref", .string("a1")), ("title", .string("Kyoto temple plans")), ("caption", .string("Planned temple and garden visits for the Kyoto trip.")),
      ])
      let client = FakeLLM { request, _ in
        if kind == .changed {
          if var edited = try database.activity(id: id) {
            edited.caption = "Edited by hand"
            try database.update(edited)
          }
        }
        return FakeLLM.answer(request, activities: request.schema.name == "hour_digest" ? [rewrite] : [])
      }
      _ = try await F.digester(database, client: client, clock: TestClock(F.afterH10)).advance()
      #expect(try database.digest(level: .hour, startAt: F.h10)?.state == .done)
      let after = try #require(try database.activity(id: id))
      switch kind {
      case .local:
        #expect(client.hourRequests.first.map { request in
          request.parts.contains { if case .text(let text) = $0 { return text.contains("Activities to rewrite: a1") } else { return false } }
        } == true)
        #expect(after.caption == "Planned temple and garden visits for the Kyoto trip")
        #expect(after.title == "Kyoto temple plans")
        #expect(try database.latestCaptionModel(activityID: id) == "test-model")
      case .changed:
        #expect(after.caption == "Edited by hand")
        #expect(try database.latestCaptionModel(activityID: id) == "local")
      case .model:
        #expect(after.caption == "Browser: Kyoto trip")
      }
    }
  }

  @Test func estimateAndPreviewSendNothingAndWriteNothing() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let client = FakeLLM()
    let digester = F.digester(database, client: client, clock: TestClock(F.afterH10))
    let lean = try await digester.estimate(from: F.t0, to: F.t0 + 86_400, tier: .lean)
    let standard = try await digester.estimate(from: F.t0, to: F.t0 + 86_400, tier: .standard)
    #expect(lean.calls == 2)  // the hour and its day
    #expect(standard.inputTokens >= lean.inputTokens)
    #expect(standard.outputTokens > lean.outputTokens)
    let preview = try await digester.preview(hourStart: F.h10)
    #expect(preview.text.contains("tokenizer"))
    #expect(client.requests.isEmpty)
    #expect(try database.digests(level: nil, from: 0, to: .greatestFiniteMagnitude).isEmpty)
  }

  @Test func aForgottenHourIsRebuiltLocallyAndDeletedSummariesStayDeleted() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let clock = TestClock(F.afterH10)
    let client = FakeLLM()
    let digester = F.digester(database, client: client, clock: clock)
    _ = try await digester.advance()
    #expect(try database.digest(level: .hour, startAt: F.h10)?.state == .done)
    // Forget part of the hour: the rest is rebuilt from the local template, no new call.
    _ = try database.forget(ForgetRequest(start: F.h10, end: F.h10 + 300), now: clock.now())
    _ = try await digester.advance()
    let rebuilt = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(rebuilt.state == .local)
    #expect(rebuilt.reason == "forget_rebuild")
    #expect(client.hourRequests.count == 1)
    // Deleting the summary on purpose: it is not sealed again.
    _ = try await digester.forget(from: F.h10, to: F.h10 + 3_600)
    _ = try await digester.advance()
    #expect(try database.digest(level: .hour, startAt: F.h10) == nil)
  }

  /// The day view deletes a day's summaries with the day's end (midnight) as `to`: hours of today that end later are
  /// still written.
  @Test func deletingTodaysSummariesLetsLaterHoursSeal() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h9, prefix: "a")
    try F.hour(database, start: F.h10, prefix: "b")
    let clock = TestClock(F.afterH10)
    let digester = F.digester(database, client: FakeLLM(), clock: clock)
    _ = try await digester.advance()
    #expect(try database.digest(level: .hour, startAt: F.h10)?.state == .done)
    _ = try await digester.forget(from: F.t0, to: F.t0 + 86_400)
    #expect(try database.digest(level: .hour, startAt: F.h9) == nil)

    try F.hour(database, start: F.h10 + 3_600, prefix: "c")
    try F.hour(database, start: F.h10 + 7_200, prefix: "d")
    clock.set(F.h10 + 3 * 3_600 + 1_200)
    _ = try await digester.advance()
    #expect(try database.digest(level: .hour, startAt: F.h10 + 3_600)?.state == .done)
    #expect(try database.digest(level: .hour, startAt: F.h10 + 7_200)?.state == .done)
    // The deleted ones stay deleted.
    #expect(try database.digest(level: .hour, startAt: F.h9) == nil)
    #expect(try database.digest(level: .hour, startAt: F.h10) == nil)
  }

  /// "Delete all" two minutes after an hour ended: that hour had no summary yet (still settling) and is written later.
  @Test func deleteAllKeepsTheHourStillSettling() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h9, prefix: "a")
    try F.hour(database, start: F.h10, prefix: "b")
    let clock = TestClock(F.h10 + 3_600 + 120)
    let digester = F.digester(database, client: FakeLLM(), clock: clock)
    _ = try await digester.advance()
    #expect(try database.digest(level: .hour, startAt: F.h9)?.state == .done)
    #expect(try database.digest(level: .hour, startAt: F.h10) == nil)
    _ = try await digester.forget(from: 0, to: clock.now())
    clock.set(F.afterH10)
    _ = try await digester.advance()
    #expect(try database.digest(level: .hour, startAt: F.h10)?.state == .done)
    #expect(try database.digest(level: .hour, startAt: F.h9) == nil)
  }

  @Test func backfillAndThePrePruneLineSkipDeletedSummaries() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let clock = TestClock(F.afterH10)
    let client = FakeLLM()
    let digester = F.digester(database, client: client, clock: clock)
    _ = try await digester.advance()
    #expect(client.hourRequests.count == 1)
    _ = try await digester.forget(from: F.h10, to: F.h10 + 3_600)
    clock.set(F.t0 + 2 * 86_400)

    let report = try await digester.backfill(from: F.t0, to: F.t0 + 86_400, tier: .standard)
    #expect(report.wroteHours == 0)
    #expect(client.hourRequests.count == 1)
    #expect(try await digester.estimate(from: F.t0, to: F.t0 + 86_400, tier: .standard).calls == 0)
    #expect(try database.digest(level: .hour, startAt: F.h10) == nil)
    #expect(try await digester.fillLocalBeforePrune(before: F.t0 + 86_400) == 0)
    #expect(try database.digest(level: .hour, startAt: F.h10) == nil)
  }

  @Test func theOldHighWaterMarkIsDroppedAndRangesMerge() async throws {
    let (_, database) = try temporaryStore()
    try database.setMeta(PeriodDigester.legacySealAfterKey, String(F.t0 + 86_400))
    let digester = F.digester(database, client: nil, clock: TestClock(F.t0 + 86_400))
    _ = try await digester.forget(from: F.h9, to: F.h10)
    _ = try await digester.forget(from: F.h10, to: F.h10 + 3_600)
    _ = try await digester.forget(from: F.t0 + 3_600, to: F.t0 + 7_200)
    #expect(try database.meta(PeriodDigester.legacySealAfterKey) == nil)
    #expect(try await digester.deletedRanges() == [[F.t0 + 3_600, F.t0 + 7_200], [F.h9, F.h10 + 3_600]])
  }

  /// One call that outlasts the lease (retries, `Retry-After` waits) keeps it through the heartbeat: a reclaim by
  /// another process finds nothing to take, and the hour is asked for once.
  @Test func theHeartbeatKeepsTheLeaseThroughASlowCall() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let clock = TestClock(F.afterH10)
    let other = FakeLLM()
    let competitor = F.digester(database, client: other, clock: clock)
    let reclaimed = TestClock(-1)
    let client = FakeLLM { request, _ in
      guard request.schema.name == "hour_digest" else { return FakeLLM.answer(request) }
      // Far past the first lease (timeout · 2 + 30 s), then long enough for a beat.
      clock.advance(2_000)
      try await Task.sleep(for: .milliseconds(300))
      reclaimed.set(Double(try database.reclaimExpiredDigestLeases(now: clock.now())))
      _ = try await competitor.advance()
      return FakeLLM.answer(request)
    }
    let digester = F.digester(database, client: client, clock: clock)
    await digester.setHeartbeatInterval(0.02)
    _ = try await digester.advance()
    #expect(reclaimed.now() == 0)
    #expect(other.hourRequests.isEmpty)
    #expect(client.hourRequests.count == 1)
    let row = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(row.state == .done && row.attempts == 0)
  }

  /// A beat that finds the row gone stops the call at once and drops its answer.
  @Test func aLostLeaseCancelsTheCallInFlight() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let cancelled = TestClock(0)
    let client = FakeLLM { request, _ in
      guard request.schema.name == "hour_digest" else { return FakeLLM.answer(request) }
      _ = try database.deleteDigests(from: F.h10, to: F.h10 + 3_600, levels: [.hour])
      do {
        try await Task.sleep(for: .seconds(20))
      } catch {
        cancelled.set(1)
        throw error
      }
      return FakeLLM.answer(request)
    }
    let digester = F.digester(database, client: client, clock: TestClock(F.afterH10))
    await digester.setHeartbeatInterval(0.02)
    let started = Date()
    let report = try await digester.advance()
    #expect(Date().timeIntervalSince(started) < 10)
    #expect(cancelled.now() == 1)
    #expect(report.wroteHours == 0)
    #expect(try database.digest(level: .hour, startAt: F.h10) == nil)
    let spend = try database.spend(day: F.today(F.afterH10))
    #expect(spend.unknownCalls == 1)
  }

  @Test func theUSDCapShowsAsBudget() throws {
    let (_, database) = try temporaryStore()
    try database.writer.write { db in
      try db.execute(
        sql: "INSERT INTO modelSpend (day, endpointID, purpose, calls, reservedTokens, inputTokens, costUSD) VALUES (?, 'e1', 'hour', 1, 0, 10, 1.5)",
        arguments: [F.today(F.afterH10)])
    }
    let usd = F.analysis { $0.dailyUSDCap = 1; $0.dailyTokenCap = 1_000_000 }
    #expect(try DigestStatusReader.status(database: database, analysis: usd, configured: true, now: F.afterH10, tz: F.utc).state == "budget")
    let roomy = F.analysis { $0.dailyUSDCap = 2; $0.dailyTokenCap = 1_000_000 }
    #expect(try DigestStatusReader.status(database: database, analysis: roomy, configured: true, now: F.afterH10, tz: F.utc).state == "running")
  }

  @Test func deepenIsChargedToItsOwnBudget() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let clock = TestClock(F.afterH10)
    _ = try await F.digester(database, client: FakeLLM(), clock: clock).advance()
    #expect(try database.digest(level: .hour, startAt: F.h10)?.tier == .standard)

    try await F.digester(database, client: FakeLLM(), clock: clock).deepen(hourStart: F.h10)
    let deepened = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(deepened.tier == .detailed && deepened.reason == "deepen")
    func deepenSpend() throws -> [Int] {
      try database.reader.read { db in
        let row = try Row.fetchOne(db, sql: "SELECT calls, reservedTokens, inputTokens FROM modelSpend WHERE purpose = 'deepen'")
        return [row?["calls"] ?? -1, row?["reservedTokens"] ?? -1, row?["inputTokens"] ?? -1]
      }
    }
    #expect(try deepenSpend() == [1, 0, 900])

    // A cut-off answer whose retry would pass half again the estimate: refused, the hour keeps what it had.
    let truncating = FakeLLM { _, _ in throw LLMError.truncated }
    await #expect(throws: DigestError.self) {
      try await F.digester(database, client: truncating, clock: clock).deepen(hourStart: F.h10)
    }
    #expect(truncating.hourRequests.count == 1)
    let kept = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(kept.state == .done && kept.title == deepened.title)
    let after = try deepenSpend()
    #expect(after[0] == 2 && after[1] == 0)
  }

  @Test func fillingBeforePruneWritesLocalTemplates() async throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let digester = F.digester(database, client: FakeLLM(), clock: TestClock(F.t0 + 20 * 86_400))
    let written = try await digester.fillLocalBeforePrune(before: F.t0 + 86_400)
    #expect(written == 1)
    let row = try #require(try database.digest(level: .hour, startAt: F.h10))
    #expect(row.state == .local)
    #expect(row.reason == "pre_prune")
  }

  @Test func statusReadsAStoreWithoutTheTables() throws {
    let (_, database) = try temporaryStore()
    try F.hour(database, start: F.h10)
    let off = try DigestStatusReader.status(database: database, analysis: AnalysisSettings(), configured: false, now: F.afterH10, tz: F.utc)
    #expect(off.state == "off")
    try database.writer.write { db in
      try db.execute(sql: "DROP TABLE periodDigest")
    }
    let status = try DigestStatusReader.status(database: database, analysis: F.analysis(), configured: true, now: F.afterH10, tz: F.utc)
    #expect(status.state == "running")
    #expect(status.summarizedThrough == nil)
  }
}
