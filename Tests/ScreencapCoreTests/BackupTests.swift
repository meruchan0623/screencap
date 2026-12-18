import CryptoKit
import Foundation
import GRDB
import Testing

@testable import ScreencapCore

@Suite struct SealerTests {
  let key = BackupKey(key: SymmetricKey(size: .bits256))

  @Test func roundTrip() throws {
    let data = Data("frame bytes".utf8)
    let sealed = try Sealer.seal(data, objectKey: "f1/frames/2026/10/15/A.heic.enc", with: key)
    #expect(sealed.count == data.count + 33)
    #expect(try Sealer.open(sealed, objectKey: "f1/frames/2026/10/15/A.heic.enc", with: key) == data)
  }

  @Test func ciphertextMovedToAnotherNameIsRejected() throws {
    let sealed = try Sealer.seal(Data("frame".utf8), objectKey: "f1/frames/a.heic.enc", with: key)
    #expect(throws: (any Error).self) { try Sealer.open(sealed, objectKey: "f1/frames/b.heic.enc", with: key) }
  }

  @Test func wrongKeyIsRejected() throws {
    let sealed = try Sealer.seal(Data("frame".utf8), objectKey: "k", with: key)
    let other = BackupKey(key: SymmetricKey(size: .bits256))
    #expect(throws: SealError.self) { try Sealer.open(sealed, objectKey: "k", with: other) }
  }

  @Test func recoveryTextRoundTrips() throws {
    let restored = try #require(BackupKey(recoveryText: key.recoveryText))
    #expect(restored.id == key.id)
    #expect(key.recoveryText.split(separator: "-").count == 8)
  }
}

@Suite struct SigV4Tests {
  /// Reference signatures computed by botocore's S3SigV4Auth for the same requests.
  let signer = SigV4(accessKeyID: "AKIDEXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY", region: "auto")
  let date = ISO8601DateFormatter().date(from: "2026-10-15T12:00:35Z")!

  func authorization(_ method: String, _ url: String, body: String = "", region: String = "auto") -> String? {
    var request = URLRequest(url: URL(string: url)!)
    request.httpMethod = method
    SigV4(accessKeyID: signer.accessKeyID, secretAccessKey: signer.secretAccessKey, region: region)
      .sign(&request, payload: Data(body.utf8), date: date)
    return request.value(forHTTPHeaderField: "Authorization")
  }

  @Test func putMatchesBotocore() {
    #expect(
      authorization("PUT", "https://acct.r2.cloudflarestorage.com/screencap/f1/frames/2026/10/15/ABC.heic.enc", body: "sealed bytes")
        == "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20261015/auto/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=fc8dfe958e2aa66748c095f98241d70f534deff30dbf5a52784c083b45839ded")
  }

  @Test func listQueryMatchesBotocore() {
    #expect(
      authorization("GET", "https://acct.r2.cloudflarestorage.com/screencap?list-type=2&prefix=f1%2Frows%2F")
        == "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20261015/auto/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=08a6e6f399d294983392780cc4ad530b7e5e322640a89b96a00369589ef96825")
  }

  @Test func encodedPathAndPortMatchBotocore() {
    #expect(
      authorization("DELETE", "http://127.0.0.1:9123/bucket/f1/frames/2026/10/15/a%20b.heic.enc", region: "us-east-1")
        == "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20261015/us-east-1/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=4635159b99326a631bcaab6340b7b1075773ed3a710f9c0234f0795fe862bd84")
  }
}

@Suite struct BackupSettingsTests {
  @Test func providersBuildTheirEndpoints() {
    var settings = BackupSettings()
    settings.region = "eu-central-1"
    #expect(settings.resolvedEndpoint == "https://s3.eu-central-1.amazonaws.com")
    #expect(settings.signingRegion == "eu-central-1")
    settings.provider = .cloudflareR2
    settings.accountID = "0123abcd"
    #expect(settings.resolvedEndpoint == "https://0123abcd.r2.cloudflarestorage.com")
    #expect(settings.signingRegion == "auto")
    settings.provider = .backblazeB2
    settings.region = "us-west-004"
    #expect(settings.resolvedEndpoint == "https://s3.us-west-004.backblazeb2.com")
  }

  @Test func anAccountCannotPointTheHostElsewhere() {
    var settings = BackupSettings()
    settings.provider = .cloudflareR2
    settings.accountID = "evil.example.com/x?"
    #expect(settings.resolvedEndpoint == "https://evilexamplecomx.r2.cloudflarestorage.com")
  }

  @Test func plainHTTPIsRefusedExceptToThisMac() {
    var settings = BackupSettings()
    settings.provider = .other
    settings.bucket = "b"
    settings.accessKeyID = "k"
    settings.endpoint = "http://s3.example.com"
    #expect(!settings.isConfigured)
    settings.endpoint = "http://localhost:9000"
    #expect(settings.isConfigured)
    settings.endpoint = "https://s3.example.com"
    #expect(settings.isConfigured)
  }

  @Test func settingsFromOlderBuildsKeepTheirProvider() throws {
    let saved = #"{"isEnabled":true,"endpoint":"https://0123abcd.r2.cloudflarestorage.com","bucket":"b","region":"auto","accessKeyID":"k"}"#
    let settings = try JSONDecoder().decode(BackupSettings.self, from: Data(saved.utf8))
    #expect(settings.provider == .cloudflareR2)
    #expect(settings.accountID == "0123abcd")
    #expect(settings.resolvedEndpoint == "https://0123abcd.r2.cloudflarestorage.com")
    let empty = try JSONDecoder().decode(BackupSettings.self, from: Data(#"{"region":"auto"}"#.utf8))
    #expect(empty.provider == .amazonS3)
    #expect(empty.region == "us-east-1")
  }

  @Test func webDAVNeedsHTTPSExceptToThisMacAndAUserName() {
    var settings = BackupSettings()
    settings.provider = .webDAV
    settings.webDAVUsername = "alice"
    settings.webDAVURL = "http://dav.example.com/remote.php/dav/files/alice/Screencap/"
    #expect(!settings.isConfigured)
    settings.webDAVURL = "ftp://dav.example.com/backup/"
    #expect(!settings.isConfigured)
    settings.webDAVURL = "http://127.0.0.1:8080/backup/"
    #expect(settings.isConfigured)
    #expect(settings.endpointURL?.absoluteString == "http://127.0.0.1:8080/backup/Screencap/")
    settings.webDAVURL = " https://dav.example.com/remote.php/dav/files/alice/Screencap/ "
    #expect(settings.isConfigured)
    #expect(settings.endpointURL?.absoluteString == "https://dav.example.com/remote.php/dav/files/alice/Screencap/")
    // Default subfolder is Screencap/, and a custom subfolder appends under the directory URL.
    settings.webDAVURL = "https://dav.example.com/remote.php/dav/files/alice"
    #expect(settings.endpointURL?.absoluteString == "https://dav.example.com/remote.php/dav/files/alice/Screencap/")
    settings.webDAVFolder = ""
    #expect(settings.endpointURL?.absoluteString == "https://dav.example.com/remote.php/dav/files/alice/Screencap/")
    settings.webDAVFolder = "my-mac"
    #expect(settings.endpointURL?.absoluteString == "https://dav.example.com/remote.php/dav/files/alice/my-mac/")
    // No bucket or access key is needed, but a user name is.
    #expect(settings.bucket.isEmpty && settings.accessKeyID.isEmpty)
    settings.webDAVUsername = "  "
    #expect(!settings.isConfigured)
  }

  @Test func webDAVSettingsRoundTripAndOlderSettingsStillLoad() throws {
    var settings = BackupSettings()
    settings.provider = .webDAV
    settings.webDAVURL = "https://dav.example.com/dav/Screencap/"
    settings.webDAVUsername = "alice@example.com"
    #expect(try JSONDecoder().decode(BackupSettings.self, from: JSONEncoder().encode(settings)) == settings)

    // Saved before WebDAV existed: the provider and the S3 fields stay, the WebDAV fields are empty.
    let old = #"{"isEnabled":true,"provider":"Backblaze B2","bucket":"b","region":"us-west-004","accessKeyID":"k","endpoint":"","accountID":""}"#
    let loaded = try JSONDecoder().decode(BackupSettings.self, from: Data(old.utf8))
    #expect(loaded.provider == .backblazeB2 && loaded.isEnabled && loaded.bucket == "b" && loaded.region == "us-west-004")
    #expect(loaded.webDAVURL.isEmpty && loaded.webDAVUsername.isEmpty)
    let whole = try JSONDecoder().decode(Settings.self, from: Data(#"{"captureInterval":60,"backup":\#(old)}"#.utf8))
    #expect(whole.backup == loaded && whole.captureInterval == 60)

    // A provider from a newer build falls back as if none were saved, instead of losing every setting.
    let newer = #"{"isEnabled":true,"provider":"Carrier Pigeon","endpoint":"https://0123abcd.r2.cloudflarestorage.com","bucket":"b"}"#
    let fallback = try JSONDecoder().decode(BackupSettings.self, from: Data(newer.utf8))
    #expect(fallback.provider == .cloudflareR2 && fallback.bucket == "b")
  }
}

@Suite struct BackupStoresTests {
  func s3() -> BackupSettings {
    var settings = BackupSettings()
    settings.provider = .other
    settings.endpoint = "https://s3.example.com"
    settings.bucket = "backups"
    settings.accessKeyID = "AKIDEXAMPLE"
    return settings
  }

  func webDAV() -> BackupSettings {
    var settings = BackupSettings()
    settings.provider = .webDAV
    settings.webDAVURL = "https://dav.example.com/remote.php/dav/files/alice/Screencap"
    settings.webDAVUsername = "alice"
    return settings
  }

  @Test func eachProviderGetsItsOwnClientAndKeychainItem() throws {
    #expect(BackupStores.make(settings: s3(), secret: "secret") is S3Client)
    let client = try #require(BackupStores.make(settings: webDAV(), secret: "app password") as? WebDAVClient)
    #expect(client.base.absoluteString == "https://dav.example.com/remote.php/dav/files/alice/Screencap/")
    #expect(client.authorization == "Basic " + Data("alice:app password".utf8).base64EncodedString())
    #expect(BackupStores.secretAccount(for: .webDAV) == .backupWebDAVPassword)
    #expect(BackupProvider.allCases.filter { $0 != .webDAV }.allSatisfy { BackupStores.secretAccount(for: $0) == .backupSecretKey })
    #expect(BackupStores.concurrency(for: .webDAV) < BackupStores.concurrency(for: .amazonS3))
  }

  @Test func incompleteOrUnsafeSettingsMakeNoClient() {
    #expect(BackupStores.make(settings: webDAV(), secret: nil) == nil)
    #expect(BackupStores.make(settings: s3(), secret: nil) == nil)
    var plain = webDAV()
    plain.webDAVURL = "http://dav.example.com/backup/"
    #expect(BackupStores.make(settings: plain, secret: "pw") == nil)
    var nameless = webDAV()
    nameless.webDAVUsername = ""
    #expect(BackupStores.make(settings: nameless, secret: "pw") == nil)
    // WebDAV fields filled in while an S3 provider is chosen do not make a WebDAV client.
    var switched = webDAV()
    switched.provider = .amazonS3
    #expect(BackupStores.make(settings: switched, secret: "pw") == nil)
    #expect(WebDAVClient(settings: s3(), secret: "pw") == nil)
  }
}

@Suite struct FrameFileTests {
  @Test func onlyStoreFramesAndImagesElsewhereAreUploaded() {
    #expect(BackupService.isFrameFile("Frames/2026/10/15/A.heic"))
    #expect(BackupService.isFrameFile("/Users/someone/experiments/data/img/A.jpg"))
    #expect(!BackupService.isFrameFile("/Users/someone/.ssh/id_ed25519"))
    #expect(!BackupService.isFrameFile("Frames/../../.ssh/id_ed25519"))
    #expect(!BackupService.isFrameFile("/Users/someone/Frames/../.zshrc.heic"))
  }
}

/// Period digests in day files, tombstones and restore (plan §12.3, "备份细节").
@Suite struct DigestBackupTests {
  typealias F = DigestFixture

  func dayFile() throws -> String {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("day-\(UUID().uuidString).sqlite").path
    _ = try AppDatabase(path: path)
    return path
  }

  @Test func aDayFileCarriesTheDaysDigestsWithoutTheirClaims() throws {
    let (_, database) = try temporaryStore()
    let hour = try F.written(database, .hour, F.hour(1), title: "Planned the Kyoto trip")
    try F.written(database, .hour, F.hour(30), title: "Another day")
    let running = try database.upsertDigestShell(
      level: .hour, window: F.hour(2), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
      facts: F.facts(), now: 1)
    #expect(try database.claimDigest(id: running.id!, token: "t", leaseUntil: 99, epoch: 0, reserve: nil))
    #expect(AppDatabase.dayFileTables.contains("periodDigest"))

    let file = try dayFile()
    try database.exportDayRows(start: 0, end: 86_400, into: file, exportedAt: 10)
    let rows = try DatabaseQueue(path: file).read { db in
      try Row.fetchAll(db, sql: "SELECT id, title, state, claimToken, leaseUntil FROM periodDigest ORDER BY startAt")
    }
    #expect(rows.map { $0["id"] as Int64 } == [hour.id!, running.id!])
    #expect(rows.allSatisfy { ($0["claimToken"] as String?) == nil && ($0["leaseUntil"] as Double?) == nil })
    #expect(try DatabaseQueue(path: file).read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM modelSpend") } == 0)

    // Restored elsewhere, the row mid-claim is waiting again and the index finds the text.
    let (_, target) = try temporaryStore()
    #expect(try target.applyDayFile(at: file, ifExportedAfter: nil))
    try target.rebuildSearchIndex()
    #expect(try target.digest(id: running.id!)?.state == .pending)
    #expect(try target.searchDigests("Kyoto", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [hour.id])
  }

  @Test func tombstonesFromAnOlderBuildStillDecode() throws {
    let old = try JSONDecoder().decode(Tombstones.self, from: Data(#"{"captures":["a"],"activities":[3]}"#.utf8))
    #expect(old == Tombstones(captures: ["a"], activities: [3], digests: []))
    #expect(try JSONDecoder().decode(Tombstones.self, from: Data("{}".utf8)) == Tombstones())
    let now = Tombstones(captures: [], activities: [], digests: [7, 9])
    #expect(try JSONDecoder().decode(Tombstones.self, from: try JSONEncoder().encode(now)) == now)
  }

  /// The snapshot has the hour's first summary; after a forget the hour was written again under a new id, carried
  /// by a later day file. The old id's tombstone must not take the new row.
  @Test func restoreKeepsARowRebuiltAfterAForget() throws {
    let (_, source) = try temporaryStore()
    try F.capture(source, "a", at: 3700)
    try F.capture(source, "b", at: 3800)
    let first = try F.written(source, .hour, F.hour(1), title: "Planned the Kyoto trip")
    let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent("snap-\(UUID().uuidString).sqlite").path
    try source.writeSnapshot(to: snapshot, takenAt: 100)

    _ = try source.forget(ForgetRequest(start: 3650, end: 3750), now: 200)
    #expect(try source.digest(id: first.id!) == nil)
    let rebuilt = try F.written(source, .hour, F.hour(1), title: "Tuned the tokenizer")
    #expect(rebuilt.id != first.id)
    let file = try dayFile()
    try source.exportDayRows(start: 0, end: 86_400, into: file, exportedAt: 300)

    let target = try AppDatabase(path: snapshot)
    #expect(try target.searchDigests("Kyoto", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [first.id])
    #expect(try target.applyDayFile(at: file, ifExportedAfter: try target.snapshotTakenAt()))
    let tombstones = try source.tombstones()
    #expect(tombstones.digests == [first.id!])
    try target.apply(tombstones)
    try target.rebuildSearchIndex()

    let restored = try #require(try target.digest(level: .hour, startAt: 3600))
    #expect(restored.id == rebuilt.id && restored.title == "Tuned the tokenizer")
    #expect(try target.searchDigests("Kyoto", from: nil, to: nil, limit: 10, offset: 0).isEmpty)
    #expect(try target.searchDigests("tokenizer", from: nil, to: nil, limit: 10, offset: 0).map(\.id) == [rebuilt.id])
    // A deleted id is never handed out again on the restored store.
    let next = try target.upsertDigestShell(
      level: .hour, window: F.hour(5), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
      facts: F.facts(), now: 1)
    #expect(next.id! > rebuilt.id!)
    #expect(try target.tombstones().digests == [first.id!])
  }

  /// Model spend is not backed up: a snapshot leaves it behind, and a restore from an older snapshot that carried it
  /// starts with none.
  @Test func modelSpendStaysOutOfSnapshotsAndRestores() throws {
    let (_, source) = try temporaryStore()
    try F.written(source, .hour, F.hour(1), title: "Planned the Kyoto trip")
    try source.writer.write { db in
      try db.execute(
        sql: "INSERT INTO modelSpend (day, endpointID, purpose, calls, reservedTokens, inputTokens, costUSD) VALUES ('1970-01-01', 'e1', 'hour', 2, 0, 900, 0.5)")
    }
    let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent("snap-\(UUID().uuidString).sqlite").path
    try source.writeSnapshot(to: snapshot, takenAt: 100)
    #expect(try F.count(source, "SELECT COUNT(*) FROM modelSpend") == 1)
    let restored = try AppDatabase(path: snapshot)
    #expect(try F.count(restored, "SELECT COUNT(*) FROM modelSpend") == 0)
    #expect(try F.count(restored, "SELECT COUNT(*) FROM periodDigest") == 1)
    #expect(try restored.snapshotTakenAt() == 100)

    // An older build's snapshot still holds spend: the restore's last step clears it.
    try restored.writer.write { db in
      try db.execute(
        sql: "INSERT INTO modelSpend (day, endpointID, purpose, calls, reservedTokens) VALUES ('1970-01-01', 'e1', 'hour', 1, 0)")
    }
    try restored.markOutboxDone()
    #expect(try F.count(restored, "SELECT COUNT(*) FROM modelSpend") == 0)
  }

  @Test func tombstonesDeleteDigestsAndKeepTheirIDsRetired() throws {
    let (_, database) = try temporaryStore()
    let row = try F.written(database, .hour, F.hour(1), title: "Planned the Kyoto trip")
    try database.apply(Tombstones(digests: [row.id!, 40]))
    #expect(try database.digest(id: row.id!) == nil)
    #expect(try database.searchDigests("Kyoto", from: nil, to: nil, limit: 10, offset: 0).isEmpty)
    let next = try database.upsertDigestShell(
      level: .hour, window: F.hour(2), tier: .standard, state: .pending, reason: "", promptVersion: 1, inputDigest: "in",
      facts: F.facts(), now: 1)
    #expect(next.id == 41)
  }
}
