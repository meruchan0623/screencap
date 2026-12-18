import Foundation
import GRDB
import Testing

@testable import ScreencapCore

private let wechat = ("com.tencent.xinWeChat", "微信")
private let dingtalk = ("5ZSL2CJU2T.com.dingtalk.mac", "钉钉")
private let qqApp = ("com.tencent.qq", "QQ")
private let edgeApp = ("com.microsoft.edgemac", "Microsoft Edge")
private let antigravityApp = ("com.google.antigravity", "Antigravity")

private func makeCapture(
  _ app: (String, String), _ title: String?, at: Double, host: String? = nil, path: String? = nil,
  trigger: CaptureTrigger = .timer
) -> Capture {
  Capture(
    at: at, trigger: trigger, displayID: 1, isFocusedDisplay: true,
    context: ForegroundContext(bundleID: app.0, appName: app.1, windowTitle: title, urlHost: host, urlPath: path),
    framePath: nil, thumbPath: nil, pixelWidth: 10, pixelHeight: 10, dHash: 0, duplicateOf: nil, ocrState: .done)
}

/// Stub LLM client whose responses are keyed by purpose or scriptable per request, and can fail on demand.
private final class ScriptedLLMClient: LLMClient, @unchecked Sendable {
  let endpoint = LLMEndpoint(kind: .responses, baseURL: "https://llm.example.test/v1", model: "semantic-test", apiKey: "test-key")!
  let readsImages = false
  let handler: @Sendable (LLMRequest) throws -> LLMResponse
  var requests: [LLMRequest] = []

  init(handler: @escaping @Sendable (LLMRequest) throws -> LLMResponse) {
    self.handler = handler
  }

  func complete(_ request: LLMRequest) async throws -> LLMResponse {
    requests.append(request)
    return try handler(request)
  }
}

@Suite struct ThreadGroupingPlanATests {
  let base = 4_000_000.0

  @Test func cjkShortNamesMatchLLMSemanticThreadNames() {
    let wechatCaptures = [makeCapture(wechat, "微信", at: base), makeCapture(wechat, "客户群", at: base + 60)]
    let dingCaptures = [makeCapture(dingtalk, "钉钉", at: base), makeCapture(dingtalk, "项目群", at: base + 60)]
    let qqCaptures = [makeCapture(qqApp, "QQ", at: base)]
    let singleCharApp = [makeCapture(("com.example.single", "新"), "新", at: base)]

    let threads = [
      ActivityThread(id: 1, name: "微信日常沟通与客户对接", summary: "", createdAt: base, lastSeenAt: base),
      ActivityThread(id: 2, name: "钉钉项目进度通知", summary: "", createdAt: base, lastSeenAt: base),
      ActivityThread(id: 3, name: "QQ日常沟通", summary: "", createdAt: base, lastSeenAt: base),
      ActivityThread(id: 4, name: "新建文档整理", summary: "", createdAt: base, lastSeenAt: base),
    ]

    #expect(LocalJudge.thread(for: wechatCaptures, among: threads) == 1)
    #expect(LocalJudge.thread(for: dingCaptures, among: threads) == 2)
    #expect(LocalJudge.thread(for: qqCaptures, among: threads) == 3)
    // Single-character CJK name must not falsely match arbitrary thread names containing that character.
    #expect(LocalJudge.thread(for: singleCharApp, among: threads) == nil)
    // Short Latin name must not match inside an unrelated ASCII word.
    #expect(!LocalJudge.nameMatches(display: "qq", threadName: "aqqa"))
    #expect(!LocalJudge.nameMatches(display: "arc", threadName: "architecture"))
    #expect(LocalJudge.nameMatches(display: "qq", threadName: "qq群聊"))
  }

  @Test func normalizedNameIgnoresSpacesCaseAndPunctuation() {
    #expect(LocalJudge.sameThreadName("TSim 客服培训群沟通", "TSim客服培训群沟通"))
    #expect(LocalJudge.sameThreadName("AI-Native 研发工作流", "ai native 研发工作流"))
    #expect(LocalJudge.sameThreadName("TSIM 运营与客服：", "tsim运营与客服"))

    let a = ActivityThread(id: 1, name: "TSim 客服培训群沟通", summary: "", createdAt: base, lastSeenAt: base)
    let b = ActivityThread(id: 2, name: "TSim客服培训群沟通", summary: "", createdAt: base, lastSeenAt: base + 60)
    #expect(LocalJudge.shouldMerge(a, b))
  }

  @Test func structuredPlaceKeyMatchesEvenWhenLLMRenamesThreadCompletely() {
    // Thread name was rewritten by an LLM to pure Chinese without mentioning the app or repo name.
    let projectThread = ActivityThread(
      id: 10, name: "时间线泳道重构与排查", summary: "排查时间线碎片化",
      createdAt: base, lastSeenAt: base, placeKeys: ["project:screencap"])
    let chatThread = ActivityThread(
      id: 11, name: "客户售后对接与日常联系", summary: "回复客户消息",
      createdAt: base, lastSeenAt: base, placeKeys: ["app:com.tencent.xinwechat"])

    let editorCaptures = [
      makeCapture(antigravityApp, "ParallelTimeline.swift - screencap", at: base + 300),
      makeCapture(antigravityApp, "LocalModels.swift - screencap", at: base + 360),
    ]
    let wechatCaptures = [makeCapture(wechat, "微信", at: base + 420)]

    #expect(LocalJudge.thread(for: editorCaptures, among: [projectThread, chatThread]) == 10)
    #expect(LocalJudge.thread(for: wechatCaptures, among: [projectThread, chatThread]) == 11)
  }

  @Test func appAndSiteKeysNeverForceMergeUnrelatedThreads() {
    let bank = ActivityThread(
      id: 1, name: "中银香港网银", summary: "", createdAt: base, lastSeenAt: base,
      placeKeys: ["app:com.microsoft.edgemac", "app:com.tencent.xinwechat", "site:bochk.com"])
    let kkday = ActivityThread(
      id: 2, name: "KKday下单", summary: "", createdAt: base, lastSeenAt: base + 60,
      placeKeys: ["app:com.microsoft.edgemac", "app:com.tencent.xinwechat", "app:com.google.antigravity", "app:com.anthropic.aibo.macos", "site:bochk.com"])
    #expect(!LocalJudge.shouldMerge(bank, kkday))

    // Generic IM / AI / IDE app keys must never force-merge unrelated threads.
    let chatA = ActivityThread(
      id: 3, name: "中银香港网银", summary: "", createdAt: base, lastSeenAt: base,
      placeKeys: ["app:com.tencent.xinwechat", "app:com.google.antigravity", "app:com.anthropic.aibo.macos"])
    let chatB = ActivityThread(
      id: 4, name: "KKday下单", summary: "", createdAt: base, lastSeenAt: base + 60,
      placeKeys: ["app:com.tencent.xinwechat", "app:com.google.antigravity", "app:com.anthropic.aibo.macos"])
    #expect(!LocalJudge.shouldMerge(chatA, chatB))

    // High-confidence task keys (`project:` and `doc:`) still trigger deterministic merges.
    let projA = ActivityThread(
      id: 5, name: "时间线泳道重构", summary: "", createdAt: base, lastSeenAt: base,
      placeKeys: ["project:screencap"])
    let projB = ActivityThread(
      id: 6, name: "排查分组逻辑", summary: "", createdAt: base, lastSeenAt: base + 60,
      placeKeys: ["project:screencap"])
    #expect(LocalJudge.shouldMerge(projA, projB))

    let docA = ActivityThread(
      id: 7, name: "季度复盘草稿", summary: "", createdAt: base, lastSeenAt: base,
      placeKeys: ["doc:com.apple.pages:q4-review"])
    let docB = ActivityThread(
      id: 8, name: "复盘文档润色", summary: "", createdAt: base, lastSeenAt: base + 60,
      placeKeys: ["doc:com.apple.pages:q4-review"])
    #expect(LocalJudge.shouldMerge(docA, docB))
  }

  @Test func transitiveChainSharingContainerAppsDoesNotCollapseIntoBlackHole() async throws {
    let (location, database) = try temporaryStore()
    var config = UnderstandingConfig()
    config.clock = TimeFormatter(timeZone: TimeZone(identifier: "UTC")!)
    let models = UnderstandingModels.standard(client: { nil }, language: { .chineseSimplified })
    let engine = UnderstandingEngine(database: database, location: location, decider: models.decider, writer: models.writer, config: config)

    let claudeApp = ("com.anthropic.aibo.macos", "Claude")
    let cA = makeCapture(wechat, "微信", at: base + 100)
    let cB1 = makeCapture(wechat, "微信", at: base + 200)
    let cB2 = makeCapture(claudeApp, "Claude", at: base + 260)
    let cC1 = makeCapture(claudeApp, "Claude", at: base + 400)
    let cC2 = makeCapture(antigravityApp, "Antigravity", at: base + 460)
    for c in [cA, cB1, cB2, cC1, cC2] { try database.insert(c) }

    // Chain A-B-C sharing WeChat / Claude / Antigravity app keys (both pre-existing and via legacy backfill).
    let (tA, tB, tC) = try await database.writer.write { db in
      var tA = ActivityThread(
        name: "中银香港网银", summary: "FPS 转账与安全设置",
        createdAt: base + 100, lastSeenAt: base + 160, activityCount: 1, captions: ["操作中银香港网银"],
        placeKeys: ["app:com.tencent.xinwechat"])
      var tB = ActivityThread(
        name: "微信日常沟通", summary: "回复好友消息",
        createdAt: base + 200, lastSeenAt: base + 300, activityCount: 1, captions: ["微信聊天与询问 AI"],
        placeKeys: ["app:com.tencent.xinwechat", "app:com.anthropic.aibo.macos"])
      var tC = ActivityThread(
        name: "KKday下单", summary: "购买 eSIM 与付款",
        createdAt: base + 400, lastSeenAt: base + 500, activityCount: 1, captions: ["KKday 下单购买 eSIM"])
      try tA.insert(db)
      try tB.insert(db)
      try tC.insert(db)
      return (tA, tB, tC)
    }
    _ = try database.insert(Activity(firstCaptureID: cA.id, lastCaptureID: cA.id, startAt: base + 100, endAt: base + 160, captureCount: 1, isOpen: false, threadID: tA.id, caption: "操作中银香港网银"))
    _ = try database.insert(Activity(firstCaptureID: cB1.id, lastCaptureID: cB2.id, startAt: base + 200, endAt: base + 300, captureCount: 2, isOpen: false, threadID: tB.id, caption: "微信聊天与询问 AI"))
    _ = try database.insert(Activity(firstCaptureID: cC1.id, lastCaptureID: cC2.id, startAt: base + 400, endAt: base + 500, captureCount: 2, isOpen: false, threadID: tC.id, caption: "KKday 下单购买 eSIM"))

    let absorbed = try await engine.mergeThreads(now: base + 1200, forceAll: true)
    #expect(absorbed == 0)

    let remaining = try database.allThreads()
    #expect(remaining.count == 3)
    // Legacy thread tC (only generic Claude + bare Antigravity captures) must NOT have app: keys backfilled.
    let reloadedC = try #require(remaining.first { $0.id == tC.id })
    #expect(reloadedC.placeKeys.isEmpty)
  }

  @Test func legacyThreadPlaceKeysBackfillAndDateScopedMergeWork() async throws {
    let (location, database) = try temporaryStore()
    var config = UnderstandingConfig()
    config.clock = TimeFormatter(timeZone: TimeZone(identifier: "UTC")!)
    let models = UnderstandingModels.standard(client: { nil }, language: { .chineseSimplified })
    let engine = UnderstandingEngine(database: database, location: location, decider: models.decider, writer: models.writer, config: config)

    let day1 = 1_700_000_000.0
    let day2 = day1 + 86_400

    // Two fragmented legacy threads on day2 (empty placeKeys, totally different LLM-style names) both on project:screencap.
    let c1 = makeCapture(antigravityApp, "LocalModels.swift - screencap", at: day2 + 100)
    let c2 = makeCapture(antigravityApp, "UnderstandingEngine.swift - screencap", at: day2 + 500)
    // An unrelated day1 pair with the same name that must stay untouched when merging only day2.
    let cOld1 = makeCapture(dingtalk, "钉钉", at: day1 + 100)
    let cOld2 = makeCapture(dingtalk, "钉钉", at: day1 + 500)
    for c in [c1, c2, cOld1, cOld2] { try database.insert(c) }

    let (t1, t2, tOld1, tOld2) = try await database.writer.write { db in
      var t1 = ActivityThread(name: "时间线泳道重构", summary: "", createdAt: day2 + 100, lastSeenAt: day2 + 160, activityCount: 1, captions: ["修改时间线布局"])
      var t2 = ActivityThread(name: "排查分组逻辑", summary: "", createdAt: day2 + 500, lastSeenAt: day2 + 560, activityCount: 1, captions: ["修复线索合并"])
      var tOld1 = ActivityThread(name: "TSim 客服培训群沟通", summary: "", createdAt: day1 + 100, lastSeenAt: day1 + 160, activityCount: 1)
      var tOld2 = ActivityThread(name: "TSim客服培训群沟通", summary: "", createdAt: day1 + 500, lastSeenAt: day1 + 560, activityCount: 1)
      try t1.insert(db)
      try t2.insert(db)
      try tOld1.insert(db)
      try tOld2.insert(db)
      return (t1, t2, tOld1, tOld2)
    }
    _ = try database.insert(Activity(firstCaptureID: c1.id, lastCaptureID: c1.id, startAt: day2 + 100, endAt: day2 + 160, captureCount: 1, isOpen: false, threadID: t1.id, caption: "修改时间线布局"))
    _ = try database.insert(Activity(firstCaptureID: c2.id, lastCaptureID: c2.id, startAt: day2 + 500, endAt: day2 + 560, captureCount: 1, isOpen: false, threadID: t2.id, caption: "修复线索合并"))
    _ = try database.insert(Activity(firstCaptureID: cOld1.id, lastCaptureID: cOld1.id, startAt: day1 + 100, endAt: day1 + 160, captureCount: 1, isOpen: false, threadID: tOld1.id, caption: "钉钉沟通"))
    _ = try database.insert(Activity(firstCaptureID: cOld2.id, lastCaptureID: cOld2.id, startAt: day1 + 500, endAt: day1 + 560, captureCount: 1, isOpen: false, threadID: tOld2.id, caption: "钉钉沟通"))

    let absorbed = try await engine.mergeThreads(now: day2 + 3600, from: day2, to: day2 + 86_400, forceAll: true)
    #expect(absorbed == 1)

    let remaining = try database.allThreads()
    // Day2's two screencap project threads merged into one with backfilled project:screencap; day1's two threads untouched.
    #expect(remaining.count == 3)
    let survivor = try #require(remaining.first { $0.id == t1.id })
    #expect(survivor.placeKeys == ["project:screencap"])
  }
}

@Suite struct ThreadGroupingPlanBTests {
  let base = 5_000_000.0

  @Test func configuredLLMAssignsAndMergesSemantically() async throws {
    let (location, database) = try temporaryStore()
    let client = ScriptedLLMClient { request in
      let name = request.schema.name
      if name == "thread_assign" {
        // Assign the second Edge activity to the existing AI Native thread (t1).
        return LLMResponse(
          json: .object([("thread", .string("t1"))]), finish: .stop,
          usage: LLMUsage(uncached: 80, output: 4), model: "semantic-test", latencyMS: 10)
      }
      if name == "thread_merge" {
        return LLMResponse(
          json: .object([("merges", .string("t1=t2"))]), finish: .stop,
          usage: LLMUsage(uncached: 100, output: 8), model: "semantic-test", latencyMS: 12)
      }
      if name == "thread_name" {
        return LLMResponse(
          json: .object([("name", .string("AI Native 研发工作流")), ("description", .string("学习并梳理 AI Native 研发工作流"))]),
          finish: .stop, usage: LLMUsage(uncached: 60, output: 12), model: "semantic-test", latencyMS: 8)
      }
      return LLMResponse(
        json: .object([("caption", .string("阅读 AI Native 培训手册")), ("title", .string("阅读 AI Native 手册"))]),
        finish: .stop, usage: LLMUsage(uncached: 60, output: 12), model: "semantic-test", latencyMS: 8)
    }

    var config = UnderstandingConfig()
    config.clock = TimeFormatter(timeZone: TimeZone(identifier: "UTC")!)
    let models = UnderstandingModels.standard(client: { client }, language: { .chineseSimplified })
    let engine = UnderstandingEngine(database: database, location: location, decider: models.decider, writer: models.writer, config: config)

    // Pre-existing thread #1 (AI Native workflow in Edge, no host).
    let t1 = try await database.writer.write { db in
      var t = ActivityThread(
        name: "AI Native 研发工作流学习", summary: "阅读 AI Native 研发工作流页面",
        createdAt: base, lastSeenAt: base + 120, activityCount: 1, captions: ["阅读 AI Native 研发工作流"])
      try t.insert(db)
      return t
    }

    // A new closed activity in Edge without urlHost: local decider would not match t1, but semantic LLM assigns t1.
    let c = makeCapture(edgeApp, "研发实践手册 - Microsoft Edge", at: base + 600)
    try database.insert(c)
    try database.saveOCR(captureID: c.id, lines: [OCRLine(text: "AI Native 研发实践", x: 0, y: 0, width: 1, height: 0.1)], milliseconds: 1)
    let act = try database.insert(
      Activity(firstCaptureID: c.id, lastCaptureID: c.id, startAt: base + 600, endAt: base + 660, captureCount: 1, isOpen: false, caption: "阅读 AI Native 研发实践手册"))

    _ = try await engine.threadClosedActivities()
    let updated = try #require(try database.activity(id: act.id!))
    #expect(updated.threadID == t1.id)
    #expect(client.requests.contains { $0.schema.name == "thread_assign" })

    // Add a near-duplicate thread #2 with different wording; semantic merge should fold t2 into t1.
    _ = try await database.writer.write { db in
      var t = ActivityThread(
        name: "AI 原生训练内容梳理", summary: "整理 AI Native 训练手册",
        createdAt: base + 900, lastSeenAt: base + 960, activityCount: 1, captions: ["梳理 AI 原生训练文档"])
      try t.insert(db)
      return t
    }

    let absorbed = try await engine.mergeThreads(now: base + 1200, forceAll: true)
    #expect(absorbed == 1)
    #expect(try database.allThreads().count == 1)
    #expect(client.requests.contains { $0.schema.name == "thread_merge" })
  }

  @Test func llmFailureAndInvalidReplySafelyFallBackToPlanA() async throws {
    let (location, database) = try temporaryStore()
    let failingClient = ScriptedLLMClient { request in
      if request.schema.name == "thread_assign" {
        throw LLMError.transport("simulated timeout")
      }
      if request.schema.name == "thread_merge" {
        throw LLMError.http(503, "service unavailable")
      }
      return LLMResponse(
        json: .object([("name", .string("微信沟通")), ("description", .string("微信聊天"))]),
        finish: .stop, usage: LLMUsage(uncached: 40, output: 8), model: "semantic-test", latencyMS: 5)
    }

    var config = UnderstandingConfig()
    config.clock = TimeFormatter(timeZone: TimeZone(identifier: "UTC")!)
    let models = UnderstandingModels.standard(client: { failingClient }, language: { .chineseSimplified })
    let engine = UnderstandingEngine(database: database, location: location, decider: models.decider, writer: models.writer, config: config)

    // Existing thread with structured placeKey (and LLM-style name without "微信").
    let t1 = try await database.writer.write { db in
      var t = ActivityThread(
        name: "日常客户对接", summary: "处理客户咨询",
        createdAt: base, lastSeenAt: base + 100, activityCount: 1, captions: ["回复客户"],
        placeKeys: ["app:com.tencent.xinwechat"])
      try t.insert(db)
      return t
    }

    let c = makeCapture(wechat, "微信", at: base + 300)
    try database.insert(c)
    let act = try database.insert(
      Activity(firstCaptureID: c.id, lastCaptureID: c.id, startAt: base + 300, endAt: base + 360, captureCount: 1, isOpen: false, caption: "在微信回复客户"))

    // LLM fails with transport error -> must NOT throw or drop threadID; falls back to Plan A and matches t1 via placeKeys!
    _ = try await engine.threadClosedActivities()
    let assigned = try #require(try database.activity(id: act.id!))
    #expect(assigned.threadID == t1.id)

    // Add a spacing-variant duplicate thread and run merge while LLM throws 503 -> Plan A still merges them cleanly.
    try await database.writer.write { db in
      var t2 = ActivityThread(name: "TSim 客服培训群沟通", summary: "", createdAt: base + 400, lastSeenAt: base + 460, activityCount: 1)
      var t3 = ActivityThread(name: "TSim客服培训群沟通", summary: "", createdAt: base + 500, lastSeenAt: base + 560, activityCount: 1)
      try t2.insert(db)
      try t3.insert(db)
    }

    let absorbed = try await engine.mergeThreads(now: base + 800, forceAll: true)
    #expect(absorbed == 1)
    #expect(try database.allThreads().count == 2)
  }

  @Test func unrecognizedLLMThreadIDFallsBackToPlanA() async throws {
    let (location, database) = try temporaryStore()
    let hallucinatingClient = ScriptedLLMClient { request in
      if request.schema.name == "thread_assign" {
        return LLMResponse(
          json: .object([("thread", .string("t99999"))]), finish: .stop,
          usage: LLMUsage(uncached: 40, output: 4), model: "semantic-test", latencyMS: 5)
      }
      return LLMResponse(
        json: .object([("name", .string("钉钉通知")), ("description", .string("钉钉群"))]),
        finish: .stop, usage: LLMUsage(uncached: 40, output: 8), model: "semantic-test", latencyMS: 5)
    }

    var config = UnderstandingConfig()
    config.clock = TimeFormatter(timeZone: TimeZone(identifier: "UTC")!)
    let models = UnderstandingModels.standard(client: { hallucinatingClient }, language: { .chineseSimplified })
    let engine = UnderstandingEngine(database: database, location: location, decider: models.decider, writer: models.writer, config: config)

    let t1 = try await database.writer.write { db in
      var t = ActivityThread(name: "钉钉项目沟通", summary: "", createdAt: base, lastSeenAt: base + 100, activityCount: 1)
      try t.insert(db)
      return t
    }

    let c = makeCapture(dingtalk, "钉钉", at: base + 300)
    try database.insert(c)
    let act = try database.insert(
      Activity(firstCaptureID: c.id, lastCaptureID: c.id, startAt: base + 300, endAt: base + 360, captureCount: 1, isOpen: false, caption: "查看钉钉群消息"))

    _ = try await engine.threadClosedActivities()
    let assigned = try #require(try database.activity(id: act.id!))
    // Hallucinated t99999 rejected -> fell back to Plan A CJK short-name matching -> matched t1!
    #expect(assigned.threadID == t1.id)
  }
}
