import CoreGraphics
import Foundation
import GRDB
import Testing

@testable import ScreencapCore

@Suite struct AXTextTests {
  func text(_ value: String, frame: CGRect? = nil) -> AXNode { AXNode(role: "AXStaticText", value: value, frame: frame) }

  @Test func readsContentAndSkipsChrome() {
    let window = AXNode(
      role: "AXWindow", title: "Inbox",
      children: [
        AXNode(role: "AXToolbar", children: [text("Back"), AXNode(role: "AXTextField", value: "https://mail.example.com")]),
        AXNode(role: "AXMenuBar", children: [AXNode(role: "AXMenuBarItem", title: "File")]),
        AXNode(role: "AXButton", title: "Close", children: [text("Close")]),
        AXNode(
          role: "AXScrollArea",
          children: [
            AXNode(role: "AXHeading", title: "Quarterly plan", children: [text("Quarterly plan")]),
            AXNode(role: "AXGroup", children: [text("Read the "), AXNode(role: "AXLink", children: [text("design doc")]), text(" before Friday.")]),
            AXNode(role: "AXScrollBar", children: [AXNode(role: "AXValueIndicator", value: "0.5")]),
          ]),
      ])
    #expect(AXText.lines(from: window) == ["Quarterly plan", "Read the design doc before Friday."])
  }

  @Test func joinsChineseRunsWithoutSpacesAndDropsRepeats() {
    let window = AXNode(
      role: "AXWindow",
      children: [
        AXNode(role: "AXGroup", children: [text("今天下午"), AXNode(role: "AXLink", title: "三点"), text("开会，请准时参加。")]),
        AXNode(role: "AXGroup", children: [text("Order"), text("ORD-2291"), text("shipped")]),
        AXNode(role: "AXGroup", children: [text("今天下午三点开会，请准时参加。")]),
        AXNode(role: "AXGroup", children: [text("  multiple\n  spaces  ")]),
      ])
    #expect(AXText.lines(from: window) == ["今天下午三点开会，请准时参加。", "Order ORD-2291 shipped", "multiple spaces"])
  }

  @Test func stackedLabelsAreLinesAndWrappedRunsAreOne() {
    func label(_ value: String, y: CGFloat, height: CGFloat = 16) -> AXNode {
      text(value, frame: CGRect(x: 20, y: y, width: 300, height: height))
    }
    let window = AXNode(
      role: "AXWindow", title: "Probe window",
      children: [
        label("Probe window", y: 2),
        label("项目周报：本周完成登录模块", y: 40), label("Deploy v2.3 to staging", y: 60), label("Second label", y: 80),
        AXNode(
          role: "AXGroup",
          children: [
            // A run over two lines, then a link that starts on its last line.
            label("A sentence that wraps onto", y: 120, height: 36),
            AXNode(role: "AXLink", frame: CGRect(x: 200, y: 140, width: 80, height: 16), children: [label("the next line.", y: 140)]),
          ]),
      ])
    #expect(
      AXText.lines(from: window) == [
        "项目周报：本周完成登录模块", "Deploy v2.3 to staging", "Second label", "A sentence that wraps onto the next line.",
      ])
  }

  @Test func neverReadsPasswordFields() {
    let window = AXNode(
      role: "AXWindow",
      children: [
        AXNode(role: "AXStaticText", value: "Sign in"),
        AXNode(role: "AXTextField", subrole: "AXSecureTextField", value: "hunter2"),
        AXNode(role: "AXSecureTextField", value: "hunter3"),
        AXNode(role: "AXTextField", title: "Password", value: "hunter4"),
        AXNode(role: "AXTextField", value: "hunter5", description: "登录密码"),
        AXNode(role: "AXTextField", title: "Email", value: "me@example.com"),
      ])
    let lines = AXText.lines(from: window)
    #expect(lines == ["Sign in", "me@example.com"])
    #expect(AXText.isSkipped(role: "AXTextField", subrole: "AXSecureTextField"))
    #expect(!AXText.isSkipped(role: "AXTextField", subrole: nil))
  }

  @Test func leavesOutWhatIsNotInView() {
    let visible = CGRect(x: 0, y: 0, width: 800, height: 600)
    let window = AXNode(
      role: "AXWindow", frame: visible,
      children: [
        AXNode(
          role: "AXWebArea", frame: CGRect(x: 0, y: 0, width: 800, height: 5000),
          children: [
            text("Above the fold", frame: CGRect(x: 10, y: 100, width: 300, height: 20)),
            AXNode(
              role: "AXGroup", frame: CGRect(x: 0, y: 2000, width: 800, height: 400),
              children: [text("Far below", frame: CGRect(x: 10, y: 2100, width: 300, height: 20))]),
            // Web groups often have no size while their children do.
            AXNode(role: "AXGroup", frame: CGRect(x: 0, y: 0, width: 0, height: 0), children: [text("Sizeless group", frame: nil)]),
          ]),
      ])
    #expect(AXText.lines(from: window, visible: visible) == ["Above the fold", "Sizeless group"])
    #expect(AXText.isOffscreen(CGRect(x: 0, y: 900, width: 10, height: 10), visible: visible))
    #expect(!AXText.isOffscreen(CGRect(x: 0, y: 900, width: 0, height: 0), visible: visible))
  }

  @Test func capsTheText() {
    let long = String(repeating: "长", count: 3000)
    let window = AXNode(role: "AXWindow", children: (0..<10).map { text("\($0) \(long)") })
    let lines = AXText.lines(from: window)
    #expect(lines.allSatisfy { $0.count <= AXText.maxLineCharacters })
    #expect(lines.reduce(0) { $0 + $1.count } <= AXText.maxCharacters + AXText.maxLineCharacters)
    #expect(!AXCapture(lines: ["OK"]).isUseful)
    #expect(AXCapture(lines: ["A sentence long enough to keep"]).isUseful)
  }

  @Test func mergesWithOCRWithoutRepeats() {
    let ax = ["项目周报：本周完成登录模块", "Deploy v2.3 to staging"]
    let ocr = [
      OCRLine(text: "File Edit View", x: 0.01, y: 0.005, width: 0.2, height: 0.02),
      // OCR misreads one character of a line the app already gave exactly.
      OCRLine(text: "项目周报：本周完戍登录模块", x: 0.1, y: 0.2, width: 0.4, height: 0.03),
      OCRLine(text: "Deploy v2.3 to staging", x: 0.1, y: 0.3, width: 0.4, height: 0.03),
      OCRLine(text: "图表：用户增长 35%", x: 0.1, y: 0.6, width: 0.4, height: 0.03),
    ]
    #expect(CaptureText.merged(ocr: ocr, ax: ax) == ax + ["File Edit View", "图表：用户增长 35%"])
    #expect(CaptureText.mergedReadingOrder(ocr: ocr, ax: ax) == ax + ["图表：用户增长 35%"])
    #expect(CaptureText.merged(ocr: ocr, ax: []) == CaptureText.screenLines(ocr))
    #expect(CaptureText.searchBody(ocr: ocr, ax: ax).contains("用户增长"))
  }
}

@Suite struct AXTextStoreTests {
  func capture(_ id: String, at: Double, duplicateOf: String? = nil, ocr: OCRState = .pending) -> Capture {
    Capture(
      id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
      context: ForegroundContext(bundleID: "com.tencent.xinWeChat", appName: "微信", windowTitle: "微信"), framePath: nil,
      thumbPath: nil, pixelWidth: 10, pixelHeight: 10, dHash: 0, duplicateOf: duplicateOf, ocrState: ocr)
  }

  @Test func storesSearchesAndKeepsAccessibilityTextBesideOCR() throws {
    let (_, database) = try temporaryStore()
    let ax = AXCapture(lines: ["张三：明天的发布改到周四", "密码：Abc12345 别外传"], nodes: 40, milliseconds: 12)
    try database.insert(capture("a", at: 1000, ocr: .skipped), ax: ax)
    #expect(try database.axLines(captureID: "a") == ["张三：明天的发布改到周四", "密码：\(SecretScrubber.mask) 别外传"])
    #expect(try database.ocrLines(captureID: "a").isEmpty)
    #expect(try database.search("张三").map(\.captureID) == ["a"])
    #expect(try database.search("Abc12345").isEmpty)

    // OCR arrives later and fills in `lines`; the accessibility text and its search words stay.
    try database.insert(capture("b", at: 1060), ax: AXCapture(lines: ["Release checklist for v2.3"]))
    try database.saveOCR(
      captureID: "b", lines: [OCRLine(text: "Chart: weekly signups", x: 0.1, y: 0.5, width: 0.3, height: 0.02)], milliseconds: 5)
    let text = try database.screenText(captureID: "b")
    #expect(text.ax == ["Release checklist for v2.3"])
    #expect(text.ocr.map(\.text) == ["Chart: weekly signups"])
    #expect(try database.search("checklist signups").map(\.captureID) == ["b"])
    #expect(try database.capture(id: "b")?.ocrState == .done)

    // A duplicate reads its original's text; the index rebuilt from stored rows still finds both sources.
    try database.insert(capture("c", at: 1120, duplicateOf: "b", ocr: .notNeeded))
    #expect(try database.axLines(captureID: "c") == ["Release checklist for v2.3"])
    try database.rebuildSearchIndex()
    #expect(try database.search("checklist signups").map(\.captureID) == ["b"])
    #expect(try database.search("张三").map(\.captureID) == ["a"])
  }

  @Test func scrubsLabelledSecretsStoredBeforeOnce() throws {
    let (_, database) = try temporaryStore()
    try database.insert(capture("a", at: 1000))
    try database.writer.write { db in
      try db.execute(
        sql: "INSERT INTO captureText (captureID, lines, ocrMS, axText) VALUES ('a', ?, 1, ?)",
        arguments: [#"[{"text":"password: hunter22","x":0,"y":0.5,"width":1,"height":0.1}]"#, "token=abc123def"])
      try db.execute(sql: "INSERT OR REPLACE INTO meta (key, value) VALUES ('secrets.scrubbed', '1')")
    }
    #expect(try database.scrubStoredSecrets() == 1)
    #expect(try database.ocrLines(captureID: "a").map(\.text) == ["password: \(SecretScrubber.mask)"])
    #expect(try database.axLines(captureID: "a") == ["token=\(SecretScrubber.mask)"])
    #expect(try database.scrubStoredSecrets() == 0)
  }

  @Test func countsBlockedCapturesPerDayAndReason() throws {
    let (_, database) = try temporaryStore()
    let utc = TimeZone(identifier: "UTC")!
    let day = 1_760_000_000.0
    for reason in [CaptureGate.BlockReason.privateWindow, .privateWindow, .excludedSite, .idle, .screenUnavailable] {
      try database.countBlockedCapture(reason, at: day, timeZone: utc)
    }
    try database.countBlockedCapture(.paused, at: day + 86_400, timeZone: utc)
    let today = try database.blockedCaptures(day: TimeFormatter(timeZone: utc).day(day))
    #expect(today.map(\.reason) == [.privateWindow, .excludedSite])
    #expect(today.map(\.count) == [2, 1])
    try database.pruneBlockedCaptures(before: TimeFormatter(timeZone: utc).day(day + 86_400))
    #expect(try database.blockedCaptures(day: TimeFormatter(timeZone: utc).day(day)).isEmpty)
    #expect(try database.blockedCaptures(day: TimeFormatter(timeZone: utc).day(day + 86_400)).map(\.count) == [1])
  }

  /// The migration on a copy of a real store: `SCREENCAP_STORE_COPY=<folder with screencap.sqlite> swift test`.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["SCREENCAP_STORE_COPY"] != nil))
  func migratesACopyOfARealStore() throws {
    let source = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SCREENCAP_STORE_COPY"]!)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("screencap-migration-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for name in ["screencap.sqlite", "screencap.sqlite-wal", "screencap.sqlite-shm"]
    where FileManager.default.fileExists(atPath: source.appendingPathComponent(name).path) {
      try FileManager.default.copyItem(at: source.appendingPathComponent(name), to: root.appendingPathComponent(name))
    }
    let database = try StoreLocation(root: root).openDatabase()
    let before = try database.reader.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM captureText") ?? 0 }
    let columns = try database.reader.read { db in try db.columns(in: "captureText").map(\.name) }
    #expect(columns.contains("axText"))
    #expect(try database.reader.read { db in try db.tableExists("blockedCapture") })
    let texts = "SELECT captureID, lines, COALESCE(axText, '') AS ax FROM captureText ORDER BY captureID"
    let old = try database.reader.read { db in try Row.fetchAll(db, sql: texts).map { "\($0["lines"] as String)\($0["ax"] as String)" } }
    let scrubbed = try database.scrubStoredSecrets()
    let new = try database.reader.read { db in try Row.fetchAll(db, sql: texts).map { "\($0["lines"] as String)\($0["ax"] as String)" } }
    for (a, b) in zip(old, new) where a != b {
      let before = Set(a.split(separator: "\""))
      print("re-scrubbed:", b.split(separator: "\"").filter { !before.contains($0) }.joined(separator: " | "))
    }
    try database.rebuildSearchIndex()
    let after = try database.reader.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM captureText") ?? 0 }
    #expect(before == after)
    let reader = try AppDatabase(readingAt: StoreLocation(root: root).databaseURL.path)
    #expect(try reader.blockedCaptures(day: "2026-12-16").isEmpty)
    print("migrated store copy: \(after) text rows, \(scrubbed) captures re-scrubbed")
  }
}
