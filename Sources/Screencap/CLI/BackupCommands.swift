import CryptoKit
import Foundation
import GRDB
import ScreencapCore

/// Backup from the command line, for checks and recovery:
///
///   Screencap backup-once --store DIR [--endpoint URL --bucket B --region R --access-key ID]
///   Screencap backup-once --store DIR [--webdav-url URL --webdav-user NAME]
///   Screencap restore --to DIR [same bucket or WebDAV options]
///   Screencap compare-stores --store SOURCE --restored COPY
///
/// Without options the saved settings are used. The secret (S3 secret access key or WebDAV password) comes from
/// `SCREENCAP_BACKUP_SECRET` or the Keychain, the encryption key from `SCREENCAP_BACKUP_RECOVERY_KEY` (its recovery
/// text) or the Keychain.
enum BackupCommands {
  static func client(_ option: (String) -> String?) async throws -> (store: any ObjectStore, key: BackupKey, concurrency: Int) {
    var settings = SettingsStore().current.backup
    if option("--endpoint") != nil, option("--webdav-url") != nil {
      throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "give --endpoint (S3) or --webdav-url, not both"])
    }
    if let endpoint = option("--endpoint") {
      settings.provider = .other
      settings.endpoint = endpoint
    }
    if let bucket = option("--bucket") { settings.bucket = bucket }
    if let region = option("--region") { settings.region = region }
    if let access = option("--access-key") { settings.accessKeyID = access }
    if let url = option("--webdav-url") {
      settings.provider = .webDAV
      settings.webDAVURL = url
    }
    if let user = option("--webdav-user") {
      settings.provider = .webDAV
      settings.webDAVUsername = user
    }
    if let folder = option("--webdav-folder") {
      settings.provider = .webDAV
      settings.webDAVFolder = folder
    }
    let secret = ProcessInfo.processInfo.environment["SCREENCAP_BACKUP_SECRET"] ?? BackupStores.storedSecret(for: settings.provider)
    guard let store = BackupStores.make(settings: settings, secret: secret) else {
      let needs = settings.provider == .webDAV
        ? "--webdav-url (https://, or http:// to this Mac), --webdav-user, the password"
        : "endpoint, bucket, access key, secret"
      throw CocoaError(.featureUnsupported, userInfo: [NSLocalizedDescriptionKey: "backup is not configured (\(needs))"])
    }
    let concurrency = BackupStores.concurrency(for: settings.provider)
    if let text = ProcessInfo.processInfo.environment["SCREENCAP_BACKUP_RECOVERY_KEY"] {
      guard let key = BackupKey(recoveryText: text) else { throw CocoaError(.coderInvalidValue) }
      return (store, key, concurrency)
    }
    return (store, try await BackupKeyStore.loadOrCreate(for: store), concurrency)
  }

  /// Queues a day file for every UTC day with captures and a snapshot, then drains the outbox until nothing is due.
  static func backupOnce(location: StoreLocation, option: (String) -> String?) async throws {
    let database = try location.openDatabase()
    let (store, key, concurrency) = try await client(option)
    let service = BackupService(database: database, location: location, store: store, key: key, concurrency: concurrency)
    let days = Set(try database.focusedCaptures(from: 0).map { BackupKeys.day($0.at) }).sorted()
    for day in days { try database.enqueueBackup(.rows, objectKey: BackupKeys.rows(day: day)) }
    try database.enqueueBackup(.snapshot, objectKey: BackupKeys.snapshot(week: BackupKeys.week(Date().timeIntervalSince1970)))
    var total = BackupService.DrainReport()
    while true {
      let report = try await service.drain(limit: 500)
      total.uploaded += report.uploaded
      total.deleted += report.deleted
      total.failed += report.failed
      if report.uploaded + report.deleted + report.failed == 0 || report.failed > 0 { break }
    }
    print("backup: \(days.count) day files, uploaded \(total.uploaded), deleted \(total.deleted), failed \(total.failed); outbox \(try database.backupCounts())")
  }

  static func restore(to target: StoreLocation, option: (String) -> String?) async throws {
    let (store, key, _) = try await client(option)
    let report = try await BackupRestore(store: store, key: key).restore(into: target)
    print(
      "restore: snapshot \(report.snapshot ?? "none"), \(report.dayFiles) day files applied, \(report.skippedDayFiles) older than the snapshot, "
        + "\(report.frames) frames, \(report.missingFrames) never uploaded, \(report.deletedCaptures) deleted captures and "
        + "\(report.deletedActivities) deleted activities dropped")
  }

  /// The restore check: every table holds the same rows, and every frame's bytes hash the same.
  static func compare(source: StoreLocation, restored: StoreLocation) throws -> Bool {
    let a = try source.openDatabase()
    let b = try restored.openDatabase()
    var ok = true
    // Frame paths are compared through the frames' bytes below; a tombstone's time is when this store learned of it.
    let ignored: [String: Set<String>] = ["capture": ["framePath", "thumbPath"], "tombstone": ["at"]]
    for table in ["capture", "captureText", "boundary", "activity", "thread", "decision", "correction", "marker", "tombstone"] {
      let left = try a.digest(of: table, ignoring: ignored[table] ?? [])
      let right = try b.digest(of: table, ignoring: ignored[table] ?? [])
      let same = left == right
      print("\(table): \(left.rows) vs \(right.rows) rows, \(same ? "identical" : "CONTENT DIFFERS")")
      ok = ok && same
    }
    var frames = 0, mismatched = 0
    for capture in try a.capturesWithFrames() {
      guard let restoredCapture = try b.capture(id: capture.id), let path = capture.framePath, let copy = restoredCapture.framePath else {
        mismatched += 1
        continue
      }
      let original = try Data(contentsOf: source.url(path))
      let restoredBytes = try Data(contentsOf: restored.url(copy))
      if SHA256.hash(data: original) != SHA256.hash(data: restoredBytes) { mismatched += 1 }
      frames += 1
    }
    print("frames: \(frames) compared, \(mismatched) mismatched")
    return ok && mismatched == 0
  }
}
