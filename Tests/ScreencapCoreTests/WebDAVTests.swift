import CryptoKit
import Foundation
import Synchronization
import Testing

@testable import ScreencapCore

/// A WebDAV server in memory, reached through `FakeDAVProtocol`. Each server has its own host under
/// `dav.example.com`, so suites running in parallel never see each other's files or the client's shared folder cache.
final class FakeDAV: Sendable {
  enum Hrefs: Sendable, CaseIterable {
    /// `/remote.php/dav/…`, as Nextcloud and Apache write them.
    case paths
    /// `https://host/…`, as some servers write them.
    case urls
  }

  struct Request: Sendable {
    let method: String
    /// Decoded.
    let path: String
    let depth: String?
    let authorization: String?
    var status = 0
  }

  struct Reply: Sendable {
    var status: Int
    var headers: [String: String] = [:]
    var body = ""
  }

  struct State {
    var files: [String: Data] = [:]
    /// Decoded paths, each ending in `/`.
    var folders: Set<String> = ["/"]
    var log: [Request] = []
    /// Replies sent instead of the real ones, first to last, by method.
    var scripted: [String: [Reply]] = [:]
  }

  static let servers = Mutex<[String: FakeDAV]>([:])

  let host = "t\(UUID().uuidString.prefix(8).lowercased()).dav.example.com"
  let hrefs: Hrefs
  /// What MKCOL answers for a folder that is already there: 405, or 301 on some servers.
  let existingFolderStatus: Int
  let authorization: String
  let state = Mutex(State())
  let session: URLSession

  init(folders: [String] = [], hrefs: Hrefs = .paths, existingFolderStatus: Int = 405, user: String = "alice", password: String = "correct horse") {
    self.hrefs = hrefs
    self.existingFolderStatus = existingFolderStatus
    authorization = "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FakeDAVProtocol.self]
    session = URLSession(configuration: configuration)
    for folder in folders { addFolder(folder) }
    let host = host
    Self.servers.withLock { $0[host] = self }
  }

  func url(_ path: String) -> URL { URL(string: "https://\(host)\(path)")! }

  func client(_ path: String, password: String = "correct horse") -> WebDAVClient {
    WebDAVClient(baseURL: url(path), username: "alice", password: password, session: session)
  }

  var log: [Request] { state.withLock { $0.log } }
  var files: [String: Data] { state.withLock { $0.files } }
  var folders: Set<String> { state.withLock { $0.folders } }

  /// A folder and every folder above it.
  func addFolder(_ path: String) {
    state.withLock { state in
      var current = "/"
      for part in path.split(separator: "/") {
        current += part + "/"
        state.folders.insert(current)
      }
    }
  }

  func addFile(_ path: String, _ data: Data = Data("sealed".utf8)) {
    addFolder(Self.parent(path))
    state.withLock { $0.files[path] = data }
  }

  /// Removes a folder and everything in it, as someone deleting it on the server would.
  func removeFolder(_ path: String) {
    state.withLock { state in
      state.folders = state.folders.filter { !$0.hasPrefix(path) }
      state.files = state.files.filter { !$0.key.hasPrefix(path) }
    }
  }

  func script(_ method: String, _ replies: Reply...) {
    state.withLock { $0.scripted[method, default: []] += replies }
  }

  static func parent(_ path: String) -> String {
    let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
    guard let slash = trimmed.lastIndex(of: "/") else { return "/" }
    return String(trimmed[...slash])
  }

  func handle(_ request: URLRequest, body: Data) -> (Int, [String: String], Data) {
    let path = request.url!.path(percentEncoded: true).removingPercentEncoding!
    let method = request.httpMethod ?? "GET"
    return state.withLock { state in
      var entry = Request(
        method: method, path: path, depth: request.value(forHTTPHeaderField: "Depth"),
        authorization: request.value(forHTTPHeaderField: "Authorization"))
      let reply = answer(method, path, body, entry, &state)
      entry.status = reply.0
      state.log.append(entry)
      return reply
    }
  }

  private func answer(_ method: String, _ path: String, _ body: Data, _ request: Request, _ state: inout State) -> (Int, [String: String], Data) {
    if var queue = state.scripted[method], !queue.isEmpty {
      let reply = queue.removeFirst()
      state.scripted[method] = queue
      return (reply.status, reply.headers, Data(reply.body.utf8))
    }
    guard request.authorization == authorization else { return (401, ["WWW-Authenticate": #"Basic realm="dav""#], Data()) }
    let folder = path.hasSuffix("/") ? path : path + "/"
    switch method {
    case "MKCOL":
      if state.folders.contains(folder) || state.files[path] != nil { return (existingFolderStatus, [:], Data()) }
      guard state.folders.contains(Self.parent(folder)) else { return (409, [:], Data()) }
      state.folders.insert(folder)
      return (201, [:], Data())
    case "PUT":
      guard state.folders.contains(Self.parent(path)) else { return (409, [:], Data()) }
      state.files[path] = body
      return (201, [:], Data())
    case "GET":
      guard let data = state.files[path] else { return (404, [:], Data()) }
      return (200, [:], data)
    case "DELETE":
      if state.files.removeValue(forKey: path) != nil { return (204, [:], Data()) }
      guard state.folders.contains(folder) else { return (404, [:], Data()) }
      state.folders = state.folders.filter { !$0.hasPrefix(folder) }
      state.files = state.files.filter { !$0.key.hasPrefix(folder) }
      return (204, [:], Data())
    case "PROPFIND":
      guard request.depth == "0" || request.depth == "1" else { return (403, [:], Data("propfind-finite-depth".utf8)) }
      var entries: [(String, Bool)]
      if state.folders.contains(folder) {
        entries = [(folder, true)]
        if request.depth == "1" {
          entries += state.folders.filter { $0 != folder && Self.parent($0) == folder }.map { ($0, true) }
          entries += state.files.keys.filter { Self.parent($0) == folder }.map { ($0, false) }
        }
      } else if state.files[path] != nil {
        entries = [(path, false)]
      } else {
        return (404, [:], Data())
      }
      return (207, ["Content-Type": "application/xml; charset=utf-8"], multistatus(entries))
    default:
      return (405, [:], Data())
    }
  }

  static let hrefCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")

  func multistatus(_ entries: [(String, Bool)]) -> Data {
    var xml = #"<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">"#
    for (path, isFolder) in entries {
      let encoded = path.addingPercentEncoding(withAllowedCharacters: Self.hrefCharacters)!
      let href = hrefs == .urls ? "https://\(host)\(encoded)" : encoded
      xml += "<D:response><D:href>\(href)</D:href><D:propstat><D:prop><D:resourcetype>"
      xml += isFolder ? "<D:collection/>" : ""
      xml += "</D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>"
    }
    return Data((xml + "</D:multistatus>").utf8)
  }
}

final class FakeDAVProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { request.url?.host()?.hasSuffix(".dav.example.com") == true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let host = request.url?.host(), let server = FakeDAV.servers.withLock({ $0[host] }) else {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
      return
    }
    let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
    let (status, headers, data) = server.handle(request, body: body)
    let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  static func read(_ stream: InputStream) -> Data {
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count <= 0 { break }
      data.append(buffer, count: count)
    }
    return data
  }
}

@Suite struct WebDAVClientTests {
  static let home = "/remote.php/dav/files/alice/"
  static let base = home + "Screencap/"

  @Test func putMakesMissingFoldersDeepestFirstOnceThenOnlyPuts() async throws {
    let server = FakeDAV(folders: [Self.home])
    // Without its trailing slash, as people paste it.
    let client = server.client(String(Self.base.dropLast()))
    try await client.put("f1/frames/2026/10/15/A.heic.enc", Data("frame A".utf8))
    #expect(server.files[Self.base + "f1/frames/2026/10/15/A.heic.enc"] == Data("frame A".utf8))
    let made = server.log.filter { $0.method == "MKCOL" && $0.status == 201 }.map(\.path)
    #expect(made == ["", "f1/", "f1/frames/", "f1/frames/2026/", "f1/frames/2026/10/", "f1/frames/2026/10/15/"].map { Self.base + $0 })
    #expect(server.log.last?.method == "PUT")

    // The same folder again costs one request; a new day's folder one more.
    var before = server.log.count
    try await client.put("f1/frames/2026/10/15/B.heic.enc", Data("frame B".utf8))
    #expect(server.log.dropFirst(before).map(\.method) == ["PUT"])
    before = server.log.count
    try await client.put("f1/frames/2026/10/16/C.heic.enc", Data("frame C".utf8))
    #expect(server.log.dropFirst(before).map { "\($0.method) \($0.status)" } == ["MKCOL 201", "PUT 201"])

    // Every request carries the user name and password.
    let basic = "Basic " + Data("alice:correct horse".utf8).base64EncodedString()
    #expect(server.log.allSatisfy { $0.authorization == basic })
  }

  @Test(arguments: [405, 301]) func aFolderThatIsAlreadyThereCostsOneRequest(status: Int) async throws {
    let server = FakeDAV(folders: [Self.base + "f1/db/"], existingFolderStatus: status)
    try await server.client(Self.base).put("f1/db/2026-W51.sqlite.enc", Data("snapshot".utf8))
    #expect(server.log.map { "\($0.method) \($0.status)" } == ["MKCOL \(status)", "PUT 201"])
    #expect(server.files[Self.base + "f1/db/2026-W51.sqlite.enc"] == Data("snapshot".utf8))
  }

  @Test func missingFoldersAboveTheBaseAreMadeButNoHigherThanNeeded() async throws {
    let server = FakeDAV(folders: ["/dav/"])
    try await server.client("/dav/Backups/Screencap/").put("f1/x.enc", Data("x".utf8))
    #expect(server.files["/dav/Backups/Screencap/f1/x.enc"] == Data("x".utf8))
    #expect(!server.log.contains { $0.method == "MKCOL" && $0.path == "/dav/" })
  }

  @Test func aFolderRemovedOnTheServerIsMadeAgain() async throws {
    let server = FakeDAV(folders: [Self.home])
    let client = server.client(Self.base)
    try await client.put("f1/rows/2026-10-14.sqlite.enc", Data("day".utf8))
    server.removeFolder(Self.base)
    try await client.put("f1/rows/2026-10-15.sqlite.enc", Data("next day".utf8))
    #expect(server.files[Self.base + "f1/rows/2026-10-15.sqlite.enc"] == Data("next day".utf8))
  }

  @Test func aMissingKeyIsNotFoundAndDeletingItSucceeds() async throws {
    let server = FakeDAV(folders: [Self.base])
    let client = server.client(Self.base)
    do {
      _ = try await client.get("f1/tombstones.json.enc")
      Issue.record("a missing key must throw S3Error.notFound")
    } catch S3Error.notFound {}
    try await client.delete("f1/frames/2026/10/15/gone.heic.enc")
    server.addFile(Self.base + "f1/tombstones.json.enc")
    #expect(try await client.get("f1/tombstones.json.enc") == Data("sealed".utf8))
    try await client.delete("f1/tombstones.json.enc")
    #expect(server.files.isEmpty)
  }

  @Test(arguments: FakeDAV.Hrefs.allCases) func listingWalksOneFolderAtATimeAndStripsTheBase(hrefs: FakeDAV.Hrefs) async throws {
    // A base with characters servers encode differently: "@" and a space.
    let base = "/remote.php/dav/files/alice@example.com/Screen cap/"
    let server = FakeDAV(hrefs: hrefs)
    let keys = [
      "f1/db/2026-W50.sqlite.enc", "f1/db/2026-W51.sqlite.enc", "f1/rows/2026-10-14.sqlite.enc",
      "f1/frames/2026/10/15/A b.heic.enc", "f1/tombstones.json.enc",
    ]
    for key in keys { server.addFile(base + key) }
    server.addFolder(base + "f1/empty/")
    let client = server.client("/remote.php/dav/files/alice@example.com/Screen%20cap/")

    var before = server.log.count
    #expect(try await client.list(prefix: "f1/db/") == ["f1/db/2026-W50.sqlite.enc", "f1/db/2026-W51.sqlite.enc"])
    #expect(server.log.dropFirst(before).count == 1)
    #expect(try await client.list(prefix: "f1/") == keys.sorted())
    #expect(try await client.list(prefix: "f1/rows/2026-10") == ["f1/rows/2026-10-14.sqlite.enc"])
    before = server.log.count
    #expect(try await client.list(prefix: "f2/").isEmpty)
    #expect(server.log.dropFirst(before).map(\.status) == [404])
    #expect(server.log.allSatisfy { $0.depth == "1" })
  }

  @Test func containsStopsAtTheFirstFile() async throws {
    let server = FakeDAV()
    server.addFile(Self.base + "f1/db/2026-W51.sqlite.enc")
    server.addFolder(Self.base + "f1/rows/")
    let client = server.client(Self.base)
    #expect(try await client.contains(prefix: "f1/"))
    #expect(server.log.count <= 3)
    #expect(try await !client.contains(prefix: "f1/rows/"))
    #expect(try await !server.client(Self.home + "Elsewhere/").contains(prefix: "f1/"))
    #expect(try await server.client(Self.base).folderExists())
    #expect(try await !server.client(Self.home + "Elsewhere/").folderExists())
  }

  @Test func errorsNameTheStatusAndTheServersMessageButNeverThePassword() async throws {
    let server = FakeDAV(folders: [Self.base])
    server.script(
      "PUT",
      .init(
        status: 507,
        body: #"<?xml version="1.0"?><d:error xmlns:d="DAV:" xmlns:s="http://sabredav.org/ns"><s:exception>Sabre\DAV\Exception\InsufficientStorage</s:exception><s:message>Quota exceeded</s:message></d:error>"#
      ))
    let error = await #expect(throws: WebDAVError.self) { try await server.client(Self.base).put("f1/x.enc", Data()) }
    let text = String(describing: try #require(error))
    #expect(text.contains("HTTP 507") && text.contains("full") && text.contains("Quota exceeded"))
    #expect(!text.contains("correct horse") && !text.contains(Data("alice:correct horse".utf8).base64EncodedString()))
  }

  @Test func aRefusedPasswordIsNotSentAgainButANewOneIs() async throws {
    let server = FakeDAV(folders: [Self.base])
    let wrong = server.client(Self.base, password: "wrong")
    let refused = await #expect(throws: WebDAVError.self) { try await wrong.list(prefix: "f1/db/") }
    #expect(String(describing: try #require(refused)).contains("refused"))
    let sent = server.log.count
    let paused = await #expect(throws: WebDAVError.self) { try await wrong.get("f1/tombstones.json.enc") }
    guard case .paused(_, 401) = try #require(paused) else { Issue.record("expected a pause, got \(String(describing: paused))"); return }
    #expect(server.log.count == sent)
    // A corrected password goes through at once.
    #expect(try await server.client(Self.base).list(prefix: "f1/db/").isEmpty)
  }

  @Test func slowDownPausesTheServerForWhatItAsks() async throws {
    let server = FakeDAV(folders: [Self.base])
    server.script("PROPFIND", .init(status: 429, headers: ["Retry-After": "120"]))
    let client = server.client(Self.base)
    await #expect(throws: WebDAVError.self) { try await client.contains(prefix: "f1/") }
    let paused = await #expect(throws: WebDAVError.self) { try await client.put("f1/x.enc", Data()) }
    guard case .paused(let until, 429) = try #require(paused) else { Issue.record("expected a pause"); return }
    #expect(until.timeIntervalSinceNow > 100 && until.timeIntervalSinceNow <= 120)
    #expect(server.log.count == 1)
    #expect(WebDAVClient.pause(after: 503, retryAfter: nil) == 60)
    #expect(WebDAVClient.pause(after: 429, retryAfter: "86400") == 900)
    #expect(WebDAVClient.pause(after: 500, retryAfter: "5") == nil)
  }

  @Test func theBaseDropsCredentialsQueriesAndFragments() {
    let client = WebDAVClient(baseURL: URL(string: "https://alice:pw@dav.example.com/dav?x=1#top")!, username: "alice", password: "pw")
    #expect(client.base.absoluteString == "https://dav.example.com/dav/")
    #expect(client.url("f1/frames/2026/10/15/a b.heic.enc").absoluteString == "https://dav.example.com/dav/f1/frames/2026/10/15/a%20b.heic.enc")
  }

  @Test func multistatusParsingTakesAnyPrefixAndHrefForm() throws {
    let asked = URL(string: "https://dav.example.com/dav/My%20Backups/f1/")!
    let base = URL(string: "https://dav.example.com/dav/My%20Backups/")!
    let xml = """
      <?xml version="1.0" encoding="utf-8"?>
      <multistatus xmlns="DAV:" xmlns:lp1="DAV:">
        <response><href>/dav/My%20Backups/f1</href>
          <propstat><prop><lp1:resourcetype><lp1:collection/></lp1:resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
        <response><href>http://internal.example.com:8080/dav/My%20Backups/f1/db/</href>
          <propstat><prop><resourcetype><collection/></resourcetype></prop><status>HTTP/1.1 200 OK</status></propstat></response>
        <response><href>/dav/My Backups/f1/tombstones.json.enc</href>
          <propstat><prop><resourcetype/></prop><status>HTTP/1.1 200 OK</status></propstat></response>
        <response><href>/dav/My%20Backups/f1/r%C3%A9sum%C3%A9.enc</href>
          <propstat><prop><resourcetype/></prop><status>HTTP/1.1 200 OK</status></propstat></response>
        <response><href>/dav/My%20Backups/f1/hidden.enc</href><status>HTTP/1.1 404 Not Found</status></response>
      </multistatus>
      """
    let entries = try #require(WebDAVClient.entries(in: Data(xml.utf8), asked: asked, base: base))
    #expect(
      entries == [
        .init(key: "f1/db/", isFolder: true), .init(key: "f1/tombstones.json.enc", isFolder: false),
        .init(key: "f1/résumé.enc", isFolder: false),
      ])
    #expect(WebDAVClient.entries(in: Data("<html><body>Files</body></html>".utf8), asked: asked, base: base) == nil)
  }

  /// The whole backup and restore, with a frame, a day file, a snapshot and no tombstones, over WebDAV.
  @Test func backupAndRestoreRoundTrip() async throws {
    let h = try Harness()
    try FileManager.default.createDirectory(at: h.location.url("Frames"), withIntermediateDirectories: true)
    try Data("frame bytes".utf8).write(to: h.location.url("Frames/a.heic"))
    let day = BackupServiceTests.day
    let kept = try h.add("Cursor", at: day, frame: "Frames/a.heic")
    try h.add("Dia", at: day + 120)
    try h.database.enqueueBackup(.frame, objectKey: BackupKeys.frame(capture: kept), localPath: "Frames/a.heic")
    try h.database.enqueueBackup(.rows, objectKey: BackupKeys.rows(day: BackupKeys.day(day)))
    try h.database.enqueueBackup(.snapshot, objectKey: BackupKeys.snapshot(week: BackupKeys.week(day)))

    let server = FakeDAV(folders: [Self.home])
    let store = server.client(Self.base)
    let key = BackupKey(key: SymmetricKey(size: .bits256))
    let report = try await BackupService(database: h.database, location: h.location, store: store, key: key, concurrency: 2).drain()
    #expect(report.uploaded == 3 && report.failed == 0)
    #expect(try await store.contains(prefix: "f1/"))
    // Nothing readable reaches the server.
    #expect(!server.files.values.contains { String(decoding: $0, as: UTF8.self).contains("frame bytes") })

    let target = StoreLocation(root: FileManager.default.temporaryDirectory.appendingPathComponent("screencap-restore-\(UUID().uuidString)"))
    let restored = try await BackupRestore(store: store, key: key).restore(into: target)
    #expect(restored.snapshot == BackupKeys.snapshot(week: BackupKeys.week(day)))
    #expect(restored.frames == 1 && restored.missingFrames == 0)
    #expect(try Data(contentsOf: target.url("Frames/a.heic")) == Data("frame bytes".utf8))
    let copy = try target.openDatabase()
    for table in ["capture", "captureText"] {
      #expect(try h.database.digest(of: table) == copy.digest(of: table), "\(table)")
    }
    #expect(server.log.filter { $0.method == "PROPFIND" }.allSatisfy { $0.depth == "0" || $0.depth == "1" })
  }

  /// The same over real HTTP, against `scripts/fake-webdav.py PORT DIR alice:correct-horse` started by hand:
  /// `SCREENCAP_FAKE_WEBDAV=http://127.0.0.1:PORT swift test --filter overRealHTTP`.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["SCREENCAP_FAKE_WEBDAV"] != nil))
  func overRealHTTP() async throws {
    let server = try #require(ProcessInfo.processInfo.environment["SCREENCAP_FAKE_WEBDAV"])
    var settings = BackupSettings()
    settings.provider = .webDAV
    settings.webDAVURL = "\(server)/run-\(UUID().uuidString.prefix(8))/Screen cap"
    settings.webDAVUsername = "alice"
    let store = try #require(BackupStores.make(settings: settings, secret: "correct-horse"))
    let h = try Harness()
    try FileManager.default.createDirectory(at: h.location.url("Frames"), withIntermediateDirectories: true)
    try Data("frame bytes".utf8).write(to: h.location.url("Frames/a.heic"))
    let kept = try h.add("Cursor", at: BackupServiceTests.day, frame: "Frames/a.heic")
    try h.database.enqueueBackup(.frame, objectKey: BackupKeys.frame(capture: kept), localPath: "Frames/a.heic")
    try h.database.enqueueBackup(.snapshot, objectKey: BackupKeys.snapshot(week: BackupKeys.week(BackupServiceTests.day)))
    let key = BackupKey(key: SymmetricKey(size: .bits256))
    let report = try await BackupService(database: h.database, location: h.location, store: store, key: key, concurrency: 2).drain()
    #expect(report.uploaded == 2 && report.failed == 0)
    let target = StoreLocation(root: FileManager.default.temporaryDirectory.appendingPathComponent("screencap-restore-\(UUID().uuidString)"))
    let restored = try await BackupRestore(store: store, key: key).restore(into: target)
    #expect(restored.frames == 1)
    #expect(try Data(contentsOf: target.url("Frames/a.heic")) == Data("frame bytes".utf8))
  }
}
