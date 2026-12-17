import Foundation
import GRDB
import Testing

@testable import ScreencapCore

@Suite struct SearchTextTests {
  @Test func setsEveryCJKCharacterApartAndGivesTheTextBack() {
    let text = "张三周四开会 meeting at 3pm，Screencap截图ok　和 カタカナ 한국어"
    let indexed = SearchText.indexed(text)
    #expect(indexed.contains("张\u{200B}三\u{200B}周\u{200B}四"))
    #expect(indexed.contains("Screencap\u{200B}截\u{200B}图\u{200B}ok"))
    #expect(indexed.contains("meeting at 3pm"))
    #expect(SearchText.displayed(indexed) == text)
    // A zero-width space already in the text is dropped, so what comes back is exactly the text without it.
    #expect(SearchText.displayed(SearchText.indexed("周\u{200B}四")) == "周四")
    // A combining mark stays on its character.
    #expect(SearchText.indexed("か\u{3099}") == "か\u{3099}")
    #expect(SearchText.indexed("plain English") == "plain English")
  }

  @Test func buildsPatterns() {
    #expect(SearchText.pattern("kyoto ryok")?.rawPattern == FTS5Pattern(matchingAllPrefixesIn: "kyoto ryok")?.rawPattern)
    #expect(SearchText.pattern("周四")?.rawPattern == "\"周 四\"")
    #expect(SearchText.pattern("张三 meet")?.rawPattern == "\"张 三\" meet*")
    #expect(SearchText.pattern("周四meet")?.rawPattern == "\"周 四 meet\"*")
    #expect(SearchText.pattern("周四，开会")?.rawPattern == "\"周 四 开 会\"")
    #expect(SearchText.pattern("周四 ，。")?.rawPattern == "\"周 四\"")
    #expect(SearchText.pattern("") == nil)
  }
}

@Suite struct CJKSearchStoreTests {
  func capture(_ id: String, at: Double, title: String = "Notes", host: String? = nil) -> Capture {
    Capture(
      id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
      context: ForegroundContext(bundleID: "com.example.notes", appName: "Notes", windowTitle: title, urlHost: host),
      framePath: nil, thumbPath: nil, pixelWidth: 10, pixelHeight: 10, dHash: 0, duplicateOf: nil, ocrState: .pending)
  }

  func add(_ database: AppDatabase, _ id: String, at: Double, title: String = "Notes", host: String? = nil, _ lines: [String]) throws {
    try database.insert(capture(id, at: at, title: title, host: host))
    try database.saveOCR(
      captureID: id, lines: lines.map { OCRLine(text: $0, x: 0.1, y: 0.1, width: 0.5, height: 0.02) }, milliseconds: 1)
  }

  func ids(_ database: AppDatabase, _ query: String) throws -> Set<String> { Set(try database.search(query).map(\.captureID)) }

  func store() throws -> AppDatabase {
    let (_, database) = try temporaryStore()
    try add(database, "a", at: 1000, ["张三周四开会，讨论发布计划"])
    try add(database, "b", at: 1060, ["Release checklist for Screencap截图 v2.3"])
    try add(database, "c", at: 1120, ["周末去爬山", "weekly signups chart"])
    try add(database, "d", at: 1180, ["数据库迁移完成 migration done"])
    try add(database, "e", at: 1240, title: "カタカナのメモ", ["한국어 문서", "四周年"])
    return database
  }

  @Test func findsChineseFromAnySubstring() throws {
    let database = try store()
    // Two characters, in the middle of a run.
    #expect(try ids(database, "周四") == ["a"])
    #expect(try ids(database, "开会") == ["a"])
    #expect(try ids(database, "截图") == ["b"])
    // Three and more.
    #expect(try ids(database, "周四开") == ["a"])
    #expect(try ids(database, "讨论发布计划") == ["a"])
    #expect(try ids(database, "数据库迁移") == ["d"])
    // One character.
    #expect(try ids(database, "周") == ["a", "c", "e"])
    // The characters must be in that order, side by side.
    #expect(try ids(database, "四周") == ["e"])
    #expect(try ids(database, "周开").isEmpty)
    #expect(try ids(database, "开会讨论发布计划周四").isEmpty)
    // Kana and Hangul, in the title and the text.
    #expect(try ids(database, "カタ") == ["e"])
    #expect(try ids(database, "국어") == ["e"])
  }

  @Test func findsMixedChineseAndEnglish() throws {
    let database = try store()
    #expect(try ids(database, "截图 release") == ["b"])
    #expect(try ids(database, "Screencap截图") == ["b"])
    #expect(try ids(database, "截图 v2") == ["b"])
    #expect(try ids(database, "迁移 migr") == ["d"])
    #expect(try ids(database, "周四 migration").isEmpty)
    #expect(try ids(database, "周四，开会") == ["a"])
  }

  @Test func keepsEnglishWordsAndPrefixes() throws {
    let database = try store()
    #expect(try ids(database, "release") == ["b"])
    #expect(try ids(database, "check") == ["b"])
    #expect(try ids(database, "weekly sign") == ["c"])
    #expect(try ids(database, "screencap") == ["b"])
    // A word matches from its start, not inside: "hecklist" is not "checklist".
    #expect(try ids(database, "hecklist").isEmpty)
    #expect(try ids(database, "nothing here").isEmpty)
  }

  @Test func ranksTitleAndRepeatsFirst() throws {
    let (_, database) = try temporaryStore()
    try add(database, "body", at: 1000, ["随便说说 预算 的事"])
    try add(database, "title", at: 1060, title: "预算表 2026", ["别的内容"])
    try add(database, "twice", at: 1120, ["预算 预算 预算 再说预算"])
    try add(database, "none", at: 1180, ["无关"])
    let hits = try database.search("预算").map(\.captureID)
    #expect(Set(hits) == ["body", "title", "twice"])
    #expect(hits.first == "title")
    #expect(hits.firstIndex(of: "twice")! < hits.firstIndex(of: "body")!)

    try add(database, "eng-title", at: 1240, title: "Budget review", ["notes"])
    try add(database, "eng-body", at: 1300, ["a budget line in a long page of other words about other things"])
    #expect(try database.search("budget").map(\.captureID) == ["eng-title", "eng-body"])
  }

  @Test func snippetsShowTheTextAsOnScreen() throws {
    let database = try store()
    let pattern = try #require(SearchText.pattern("周四"))
    let snippet = try database.reader.read { db in
      try String.fetchOne(
        db, sql: "SELECT snippet(captureSearch, 3, '«', '»', '…', 32) FROM captureSearch WHERE captureSearch MATCH ?",
        arguments: [pattern])
    }
    #expect(SearchText.displayed(try #require(snippet)) == "张三«周四»开会，讨论发布计划")
  }

  @Test func deletingCapturesKeepsTheIndexInStep() throws {
    let database = try store()
    func orphans() throws -> Int {
      try database.reader.read { db in
        try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM captureSearch WHERE rowid NOT IN (SELECT rowid FROM capture)") ?? -1
      }
    }
    _ = try database.forget(ForgetRequest(start: 990, end: 1010), now: 9000)
    #expect(try ids(database, "周四").isEmpty)
    #expect(try ids(database, "周") == ["c", "e"])
    _ = try database.pruneCaptures(before: 1100)
    #expect(try ids(database, "截图").isEmpty)
    #expect(try ids(database, "周末") == ["c"])
    #expect(try orphans() == 0)
    try database.rebuildSearchIndex()
    #expect(try ids(database, "周末") == ["c"])
    #expect(try ids(database, "年") == ["e"])
    #expect(try orphans() == 0)
  }

  @Test func rebuiltIndexFindsSubstrings() throws {
    let database = try store()
    try database.rebuildSearchIndex()
    #expect(try ids(database, "周四") == ["a"])
    #expect(try ids(database, "截图 release") == ["b"])
    #expect(try ids(database, "weekly") == ["c"])
  }

  /// A store indexed before `v11-cjk-search` (CJK runs as whole words) is indexed again when it opens.
  @Test func migrationIndexesAnOlderStoreAgain() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("screencap-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let path = dir.appendingPathComponent("t.sqlite").path
    do {
      let queue = try DatabaseQueue(path: path)
      try AppDatabase.migrator.migrate(queue, upTo: "v10-blocked-counts")
      try queue.write { db in
        try capture("a", at: 1000, title: "微信").insert(db)
        try capture("b", at: 1060, title: "Release notes").insert(db)
        try db.execute(
          sql: "INSERT INTO captureSearch (rowid, captureID, title, host, body) VALUES ((SELECT rowid FROM capture WHERE id = 'a'), 'a', '微信', '', '张三周四开会')")
        try db.execute(
          sql: "INSERT INTO captureSearch (rowid, captureID, title, host, body) VALUES ((SELECT rowid FROM capture WHERE id = 'b'), 'b', 'Release notes', '', 'weekly signups')")
        // A row whose capture is gone.
        try db.execute(sql: "INSERT INTO captureSearch (rowid, captureID, title, host, body) VALUES (999, 'gone', '', '', '周四')")
      }
      // Before: 周四 inside a run of characters is not found, only the row whose whole run it is.
      #expect(try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM captureSearch WHERE captureSearch MATCH '\"周四\"'") } == 1)
    }
    let database = try AppDatabase(path: path)
    #expect(try ids(database, "周四") == ["a"])
    #expect(try ids(database, "信") == ["a"])
    #expect(try ids(database, "weekly sign") == ["b"])
    #expect(try ids(database, "release") == ["b"])
    let rows = try database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM captureSearch") }
    #expect(rows == 2)
    // New writes and deletes keep working on the rebuilt table.
    try add(database, "c", at: 1120, ["新的周四"])
    #expect(try ids(database, "周四") == ["a", "c"])
    _ = try database.pruneCaptures(before: 1100)
    #expect(try ids(database, "周四") == ["c"])
  }
}
