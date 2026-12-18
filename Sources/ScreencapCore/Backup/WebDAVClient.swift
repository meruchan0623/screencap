import Foundation
import Synchronization

public enum WebDAVError: Error, CustomStringConvertible {
  /// A reply the request could not use: the method, the path on the server, the status and the start of the
  /// server's own message. Never the password.
  case http(method: String, path: String, status: Int, message: String)
  /// Nothing was sent: a moment ago the server refused this user name and password (401) or asked to slow down
  /// (429, 503), so requests wait until `until` instead of each failing the same way.
  case paused(until: Date, status: Int)

  public var description: String {
    switch self {
    case .http(let method, let path, let status, let message):
      var text = "WebDAV \(method) \(path): HTTP \(status)"
      if let meaning = Self.meaning(status) { text += " (\(meaning))" }
      return message.isEmpty ? text : "\(text): \(message)"
    case .paused(let until, let status):
      let time = until.formatted(date: .omitted, time: .shortened)
      return status == 401
        ? "the WebDAV server refused the user name or password; they are not sent again before \(time)"
        : "the WebDAV server asked to slow down; nothing is sent before \(time)"
    }
  }

  static func meaning(_ status: Int) -> String? {
    switch status {
    case 200, 201, 204: "not a WebDAV folder at this address"
    case 207: "the listing could not be read"
    case 301, 302, 303, 307, 308: "moved"
    case 401: "user name or password refused"
    case 403: "not allowed"
    case 404: "not found"
    case 409: "a parent folder is missing"
    case 423: "locked"
    case 429, 503: "too many requests"
    case 507: "the server is full"
    default: nil
    }
  }
}

/// The requests the backup needs, against a folder on a WebDAV server (Nextcloud, ownCloud, Jianguoyun, a Synology
/// or other NAS, Apache `mod_dav`), with Basic authentication. A key is a path under the folder.
///
/// Kept to few requests, since some services count them against a quota: folders are made only once per process,
/// deepest first, and a listing asks one folder at a time (`Depth: 1`; many servers refuse `Depth: infinity`).
public struct WebDAVClient: Sendable {
  /// The folder, its path ending in `/`, without a user, password, query or fragment.
  let base: URL
  let authorization: String
  let session: URLSession

  /// One session for every client, configured like `S3Client.session`.
  public static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.waitsForConnectivity = true
    configuration.allowsConstrainedNetworkAccess = false
    configuration.networkServiceType = .background
    configuration.timeoutIntervalForRequest = 120
    configuration.timeoutIntervalForResource = 600
    return URLSession(configuration: configuration)
  }()

  /// Folders known to exist, by URL. Shared by every client because the app builds one per backup run, and asking
  /// again for each folder of each key would multiply the requests.
  static let knownFolders = Mutex<Set<String>>([])
  /// Until when each host and password must not be sent anything, so one drain stops at the first 401 or 429
  /// instead of failing every queued job against it. Repeated refused logins get an address blocked on Nextcloud.
  static let pauses = Mutex<[String: (until: Date, status: Int)]>([:])

  public init(baseURL: URL, username: String, password: String, session: URLSession = WebDAVClient.session) {
    var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
    components.user = nil
    components.password = nil
    components.query = nil
    components.fragment = nil
    if !components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath += "/" }
    base = components.url ?? baseURL
    authorization = "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    self.session = session
  }

  public init?(settings: BackupSettings, secret: String?, session: URLSession = WebDAVClient.session) {
    guard settings.provider == .webDAV, settings.isConfigured, let secret, let url = settings.endpointURL else { return nil }
    self.init(baseURL: url, username: settings.webDAVUsername.trimmingCharacters(in: .whitespaces), password: secret, session: session)
  }

  // MARK: Objects

  public func put(_ key: String, _ data: Data) async throws {
    let folder = Self.parent(of: key)
    let target = url(key)
    let madeNow = try await makeFolder(folder)
    var reply = try await send("PUT", target, body: data, headers: ["Content-Type": "application/octet-stream"])
    if !madeNow, reply.status == 409 || reply.status == 404 {
      // A folder this process made earlier was removed on the server: make it again, once.
      forget(folder)
      try await makeFolder(folder)
      reply = try await send("PUT", target, body: data, headers: ["Content-Type": "application/octet-stream"])
    }
    guard (200..<300).contains(reply.status) else { throw failure("PUT", target, reply) }
  }

  /// Throws `S3Error.notFound` for a missing key, as the restore expects of every store.
  public func get(_ key: String) async throws -> Data {
    let target = url(key)
    let reply = try await send("GET", target)
    if reply.status == 404 || reply.status == 410 { throw S3Error.notFound(key) }
    guard (200..<300).contains(reply.status) else { throw failure("GET", target, reply) }
    return reply.data
  }

  /// Deleting a missing key succeeds.
  public func delete(_ key: String) async throws {
    let target = url(key)
    let reply = try await send("DELETE", target)
    guard (200..<300).contains(reply.status) || reply.status == 404 || reply.status == 410 else { throw failure("DELETE", target, reply) }
  }

  /// Every key that starts with `prefix`, sorted. A missing folder lists nothing.
  public func list(prefix: String) async throws -> [String] {
    try await keys(in: Self.folder(of: prefix), prefix: prefix).sorted()
  }

  /// Stops at the first file found, so it usually costs one or two requests.
  public func contains(prefix: String) async throws -> Bool {
    try await !keys(in: Self.folder(of: prefix), prefix: prefix, limit: 1).isEmpty
  }

  /// Whether the folder itself is there, for the check in Settings: it proves the address and the password without
  /// writing anything.
  public func folderExists() async throws -> Bool {
    let reply = try await propfind(base, depth: "0")
    if [404, 409, 410].contains(reply.status) { return false }
    guard reply.status == 207 else { throw failure("PROPFIND", base, reply) }
    return true
  }

  // MARK: Folders

  /// Makes `folder` (relative to the base, ending in `/`; "" is the base itself) and any missing parent, deepest
  /// first: one request when it is already there, none when this process already knows it is. Returns whether it sent
  /// anything.
  @discardableResult
  func makeFolder(_ folder: String) async throws -> Bool {
    try await makeFolder(at: url(folder))
  }

  /// Climbs above the base too, but only while the server says a parent is missing, so a base whose parent folders
  /// do not exist yet is made whole.
  @discardableResult
  func makeFolder(at target: URL) async throws -> Bool {
    if Self.knownFolders.withLock({ $0.contains(target.absoluteString) }) { return false }
    var reply = try await send("MKCOL", target)
    if reply.status == 409 || reply.status == 404, let parent = Self.parentFolder(of: target) {
      // Make the parent (asking again even if it was known), then try once more.
      forget(parent)
      try await makeFolder(at: parent)
      reply = try await send("MKCOL", target)
    }
    // Some servers answer MKCOL on a folder that is there, or on the account's root, with 403 rather than 405.
    if !Self.exists(afterMakingFolder: reply.status), try await propfind(target, depth: "0").status != 207 {
      throw failure("MKCOL", target, reply)
    }
    remember(target)
    return true
  }

  /// 201 made it; 405 means it is already there, and 301 is how some servers say the same for a folder.
  static func exists(afterMakingFolder status: Int) -> Bool {
    (200..<300).contains(status) || status == 405 || status == 301
  }

  /// A folder is there, and so is every folder above it.
  func remember(_ folder: URL) {
    var urls = [folder.absoluteString]
    var current = folder
    while let parent = Self.parentFolder(of: current) {
      urls.append(parent.absoluteString)
      current = parent
    }
    Self.knownFolders.withLock { $0.formUnion(urls) }
  }

  /// Forgets a folder and everything known below it, after the server said it is gone.
  func forget(_ folder: String) { forget(url(folder)) }

  func forget(_ folder: URL) {
    let prefix = folder.absoluteString
    Self.knownFolders.withLock { known in known = known.filter { !$0.hasPrefix(prefix) } }
  }

  /// The folder above a folder's URL, or nil at the server's root.
  static func parentFolder(of folder: URL) -> URL? {
    guard var components = URLComponents(url: folder, resolvingAgainstBaseURL: false) else { return nil }
    var path = components.percentEncodedPath
    if path.hasSuffix("/") { path.removeLast() }
    guard let slash = path.lastIndex(of: "/"), !path.isEmpty else { return nil }
    components.percentEncodedPath = String(path[...slash])
    return components.url
  }

  /// The folder a key sits in: "f1/db/" for "f1/db/2026-W51.sqlite.enc", "" for a key at the top.
  static func parent(of key: String) -> String {
    guard let slash = key.lastIndex(of: "/") else { return "" }
    return String(key[...slash])
  }

  /// The deepest folder every key with this prefix is inside: "f1/rows/" for "f1/rows/2026-10".
  static func folder(of prefix: String) -> String { parent(of: prefix) }

  // MARK: Listing

  struct Entry: Equatable {
    /// Relative to the base; a folder's ends in `/`.
    let key: String
    let isFolder: Bool
  }

  /// The keys under `folder` that start with `prefix`, files first, then each matching subfolder's.
  func keys(in folder: String, prefix: String, limit: Int = .max) async throws -> [String] {
    guard let entries = try await children(of: folder) else { return [] }
    var keys = entries.filter { !$0.isFolder && $0.key.hasPrefix(prefix) }.map(\.key)
    for entry in entries where entry.isFolder && (entry.key.hasPrefix(prefix) || prefix.hasPrefix(entry.key)) {
      guard keys.count < limit else { break }
      keys += try await self.keys(in: entry.key, prefix: prefix, limit: limit - keys.count)
    }
    return Array(keys.prefix(limit))
  }

  /// A folder's direct children, or nil when it is missing.
  func children(of folder: String) async throws -> [Entry]? {
    let target = url(folder)
    let reply = try await propfind(target, depth: "1")
    if [404, 409, 410].contains(reply.status) { return nil }
    guard reply.status == 207, let entries = Self.entries(in: reply.data, asked: target, base: base) else {
      throw failure("PROPFIND", target, reply)
    }
    return entries
  }

  func propfind(_ target: URL, depth: String) async throws -> Reply {
    try await send("PROPFIND", target, body: Self.propfindBody, headers: ["Depth": depth, "Content-Type": "application/xml; charset=utf-8"])
  }

  /// Asks only whether each entry is a folder, which keeps the reply small.
  static let propfindBody = Data(
    #"<?xml version="1.0" encoding="utf-8"?><d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/></d:prop></d:propfind>"#.utf8)

  /// The entries of a multistatus reply, relative to `base`, without the folder that was asked about; nil when the
  /// reply is not one. Servers write each href as a full URL or an absolute path, percent-encoded to their own taste,
  /// so paths are compared decoded.
  static func entries(in xml: Data, asked: URL, base: URL) -> [Entry]? {
    let parser = MultistatusParser()
    let xmlParser = XMLParser(data: xml)
    xmlParser.shouldProcessNamespaces = true
    xmlParser.delegate = parser
    guard xmlParser.parse(), parser.sawMultistatus else { return nil }
    guard let basePath = decodedPath(base), let askedPath = decodedPath(asked) else { return [] }
    return parser.responses.compactMap { response in
      guard response.isOK, let href = URL(string: response.href, relativeTo: asked) ?? encodedURL(response.href, relativeTo: asked),
        var path = decodedPath(href.absoluteURL)
      else { return nil }
      let isFolder = response.isCollection || path.hasSuffix("/")
      if isFolder, !path.hasSuffix("/") { path += "/" }
      guard path != askedPath, path.hasPrefix(basePath), path.count > basePath.count else { return nil }
      return Entry(key: String(path.dropFirst(basePath.count)), isFolder: isFolder)
    }
  }

  static func decodedPath(_ url: URL) -> String? {
    url.path(percentEncoded: true).removingPercentEncoding?.precomposedStringWithCanonicalMapping
  }

  /// For servers that put unencoded spaces or other characters in an href.
  static func encodedURL(_ href: String, relativeTo base: URL) -> URL? {
    href.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap { URL(string: $0, relativeTo: base) }
  }

  // MARK: Requests

  struct Reply {
    let status: Int
    let data: Data
    let location: String?
  }

  /// A key's or folder's URL under the base, each path segment percent-encoded.
  func url(_ key: String) -> URL {
    guard !key.isEmpty, var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base }
    components.percentEncodedPath += key.split(separator: "/", omittingEmptySubsequences: false).map { SigV4.encode(String($0)) }
      .joined(separator: "/")
    return components.url ?? base
  }

  /// Redirects are refused, so the password never follows one to another host; the reply comes back as it is.
  func send(_ method: String, _ target: URL, body: Data? = nil, headers: [String: String] = [:]) async throws -> Reply {
    // A new password, saved after a refusal, is not held back by it.
    let pauseKey = "\(base.host() ?? "") \(authorization.hashValue)"
    if let pause = Self.pauses.withLock({ $0[pauseKey] }), pause.until > Date() {
      throw WebDAVError.paused(until: pause.until, status: pause.status)
    }
    var request = URLRequest(url: target)
    request.httpMethod = method
    request.httpBody = body
    request.setValue(authorization, forHTTPHeaderField: "Authorization")
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    let (data, response) = try await session.data(for: request, delegate: NoRedirects.shared)
    let http = response as? HTTPURLResponse
    let status = http?.statusCode ?? 0
    if let wait = Self.pause(after: status, retryAfter: http?.value(forHTTPHeaderField: "Retry-After")) {
      Self.pauses.withLock { $0[pauseKey] = (Date().addingTimeInterval(wait), status) }
    }
    return Reply(status: status, data: data, location: http?.value(forHTTPHeaderField: "Location"))
  }

  /// Seconds to send nothing after a reply: ten minutes after a refused password, which will not fix itself, and
  /// what the server asks after 429 or 503 (a minute when it does not say, never more than a quarter hour).
  static func pause(after status: Int, retryAfter: String?) -> Double? {
    switch status {
    case 401: 600
    case 429, 503: min(max(retryAfter.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } ?? 60, 1), 900)
    default: nil
    }
  }

  func failure(_ method: String, _ target: URL, _ reply: Reply) -> WebDAVError {
    let path = Self.decodedPath(target) ?? target.path()
    return .http(method: method, path: path, status: reply.status, message: Self.message(reply))
  }

  /// The start of the server's message as plain text: Nextcloud and ownCloud send XML, others an HTML page.
  static func message(_ reply: Reply) -> String {
    if (300..<400).contains(reply.status), let location = reply.location {
      return "moved to " + (location.split(separator: "?").first.map(String.init) ?? location)
    }
    var text = ""
    var inTag = false
    for character in String(decoding: reply.data.prefix(4000), as: UTF8.self) {
      if character == "<" {
        inTag = true
        text.append(" ")
      } else if character == ">" {
        inTag = false
      } else if !inTag {
        text.append(character)
      }
    }
    return String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200))
  }
}

extension WebDAVClient: ObjectStore {}

/// Reads the `href`, the folder mark and the status of each `response` in a multistatus reply, by local name, so
/// any namespace prefix (`d:`, `D:`, `lp1:`, none) works.
final class MultistatusParser: NSObject, XMLParserDelegate {
  struct Response {
    var href = ""
    var isCollection = false
    /// The response's own status, which a server sends instead of properties for a member it cannot show.
    var status: Int?
    var isOK: Bool { status.map { (200..<300).contains($0) } ?? true }
  }

  var responses: [Response] = []
  var sawMultistatus = false
  private var current: Response?
  private var stack: [String] = []
  private var text = ""

  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]
  ) {
    switch name {
    case "multistatus": sawMultistatus = true
    case "response": current = Response()
    case "collection" where stack.last == "resourcetype": current?.isCollection = true
    default: break
    }
    stack.append(name)
    text = ""
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    stack.removeLast()
    switch name {
    case "href" where stack.last == "response":
      current?.href = text.trimmingCharacters(in: .whitespacesAndNewlines)
    case "status" where stack.last == "response":
      current?.status = text.split(separator: " ").dropFirst().first.flatMap { Int($0) }
    case "response":
      if let current { responses.append(current) }
      current = nil
    default: break
    }
  }
}
