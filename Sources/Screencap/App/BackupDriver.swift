import Foundation
import Observation
import ScreencapCore

/// Runs the backup in the app when it is turned on: every minute it queues what is due (once a day the last week's
/// day files, once a week a snapshot) and drains the outbox.
@MainActor
@Observable
final class BackupDriver {
  let database: AppDatabase
  let location: StoreLocation
  let settings: SettingsStore
  @ObservationIgnored private var timer: Timer?
  @ObservationIgnored private var isRunning = false
  /// Loaded once; a failure to load it stops the backup instead of sealing with a new key.
  @ObservationIgnored private var key: BackupKey?
  private(set) var lastError: String?
  /// When a run last finished with nothing left to upload.
  private(set) var lastBackup: Date?

  init(database: AppDatabase, location: StoreLocation, settings: SettingsStore) {
    self.database = database
    self.location = location
    self.settings = settings
    timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    timer?.tolerance = 15
  }

  func tick() {
    let backup = settings.current.backup
    guard backup.isEnabled, !isRunning,
      let store = BackupStores.make(settings: backup, secret: BackupStores.storedSecret(for: backup.provider))
    else { return }
    isRunning = true
    Task {
      defer { isRunning = false }
      do {
        let key: BackupKey
        if let loaded = self.key {
          key = loaded
        } else {
          key = try await BackupKeyStore.loadOrCreate(for: store)
          self.key = key
        }
        let service = BackupService(
          database: database, location: location, store: store, key: key, concurrency: BackupStores.concurrency(for: backup.provider))
        try await service.scheduleNightly()
        let report = try await service.drain()
        if report.failed == 0 {
          lastError = nil
          lastBackup = Date()
        } else {
          lastError = L10n.format("%ld uploads failed; they are retried later", report.failed)
        }
      } catch {
        lastError = String(describing: error)
        Log.backup.error("backup failed: \(String(describing: error), privacy: .private)")
      }
    }
  }

  /// Lists the bucket or folder with the saved settings and secret, for the check in Settings: it proves the
  /// address, the bucket or folder and the keys or password without writing anything. Returns an English sentence
  /// the caller translates, or one already formatted in the UI language.
  static func check(_ backup: BackupSettings) async -> String {
    let secret = BackupStores.storedSecret(for: backup.provider)
    if backup.provider == .webDAV {
      guard backup.endpointURL != nil else { return "The server address must start with https://." }
      guard let store = BackupStores.make(settings: backup, secret: secret) as? WebDAVClient else {
        return "Fill in the user name and save the password first."
      }
      do {
        guard try await store.folderExists() else {
          return "Connected, but the folder is not there yet. The first backup will make it."
        }
        return try await store.contains(prefix: "f1/")
          ? "Connected. The folder holds a backup, so this Mac needs its recovery key."
          : "Connected. The folder is ready."
      } catch {
        return L10n.format("Could not reach the folder: %@", String(describing: error))
      }
    }
    guard backup.endpointURL != nil else { return "The endpoint must start with https://." }
    guard let store = BackupStores.make(settings: backup, secret: secret) else {
      return "Fill in the bucket and both keys first."
    }
    do {
      return try await store.contains(prefix: "f1/")
        ? "Connected. The bucket holds a backup, so this Mac needs its recovery key."
        : "Connected. The bucket is empty and ready."
    } catch {
      return L10n.format("Could not reach the bucket: %@", String(describing: error))
    }
  }
}
