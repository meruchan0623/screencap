import Foundation

/// Builds the store the backup settings point at, so the app, the check in Settings and the command line agree on
/// which client and which Keychain item a provider uses.
public enum BackupStores {
  /// The Keychain item holding the provider's secret: the WebDAV password, or the S3 secret access key.
  public static func secretAccount(for provider: BackupProvider) -> Keychain.Account {
    provider == .webDAV ? .backupWebDAVPassword : .backupSecretKey
  }

  /// The provider's saved secret, from this Mac's Keychain.
  public static func storedSecret(for provider: BackupProvider) -> String? {
    Keychain.readString(secretAccount(for: provider))
  }

  /// The store, or nil while the settings are incomplete, point somewhere unsafe, or the secret is missing.
  public static func make(settings: BackupSettings, secret: String?) -> (any ObjectStore)? {
    switch settings.provider {
    case .webDAV: return WebDAVClient(settings: settings, secret: secret)
    case .amazonS3, .cloudflareR2, .backblazeB2, .other: return S3Client(settings: settings, secret: secret)
    }
  }

  /// Uploads run at once. WebDAV servers take fewer: Jianguoyun limits requests per account, and a home NAS is slow.
  public static func concurrency(for provider: BackupProvider) -> Int {
    provider == .webDAV ? 2 : 4
  }
}
