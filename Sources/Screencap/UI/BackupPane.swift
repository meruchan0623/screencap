import AppKit
import ScreencapCore
import SwiftUI

/// Settings' Backup pane: where the encrypted copy goes, how to reach it, the recovery key and the last run. Its
/// sections go straight into the pane's grouped `Form`.
struct BackupSection: View {
  let model: AppModel
  @Binding var backup: BackupSettings
  let language: AppLanguage
  /// What is being typed into the secret field: the S3 secret access key, or the WebDAV password.
  @State private var secretText = ""
  /// The Keychain items that hold a saved secret, one per kind of storage.
  @State private var savedSecrets = BackupSection.storedSecrets()
  @State private var recoveryMessage: String?
  @State private var recoveryText = ""
  @State private var hasBackupKey = (try? BackupKeyStore.load()) != nil
  @State private var checkMessage: String?
  @State private var isChecking = false
  @State private var shownRecoveryKey: String?

  var body: some View {
    let lang = language
    Section(L10n.text("Backup", language: lang)) {
      Toggle(L10n.text("Back up to your own storage", language: lang), isOn: $backup.isEnabled)
      Picker(L10n.text("Where to back up", language: lang), selection: $backup.provider) {
        ForEach(BackupProvider.allCases, id: \.self) { Text(providerTitle($0)).tag($0) }
      }
      caption(
        "Everything is encrypted on this Mac before it is uploaded. The storage service sees only file names, which include dates, and each file's size and upload time.")
    }
    // Coming back to the window rereads the Keychain, where onboarding or the command line may have saved meanwhile.
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
      let stored = Self.storedSecrets()
      if savedSecrets != stored { savedSecrets = stored }
    }
    .onChange(of: backup.provider) {
      secretText = ""
      checkMessage = nil
    }

    Section(L10n.text("Connection details", language: lang)) {
      if backup.provider == .webDAV {
        webDAVFields
      } else {
        bucketFields
      }
      HStack {
        Button(L10n.text(isChecking ? "Checking…" : "Check connection", language: lang)) {
          isChecking = true
          let backup = backup
          Task {
            checkMessage = L10n.text(await BackupDriver.check(backup), language: lang)
            isChecking = false
          }
        }
        .disabled(isChecking)
        if let checkMessage { Text(checkMessage).font(.caption).foregroundStyle(.secondary) }
      }
    }

    Section(L10n.text("Recovery key", language: lang)) {
      if hasBackupKey {
        if let shownRecoveryKey {
          Text(shownRecoveryKey).font(.system(.body, design: .monospaced)).textSelection(.enabled)
          HStack {
            Button(L10n.text("Copy", language: lang)) { copyConcealed(shownRecoveryKey) }
            Button(L10n.text("Hide", language: lang)) { self.shownRecoveryKey = nil }
          }
        } else {
          Button(L10n.text("Show recovery key", language: lang)) { showRecoveryKey() }
        }
      } else {
        HStack {
          SecureField(L10n.text("Recovery key of an existing backup", language: lang), text: $recoveryText)
          Button(L10n.text("Use", language: lang)) { useRecoveryKey() }.disabled(BackupKey(recoveryText: recoveryText) == nil)
        }
      }
      if let recoveryMessage { Text(recoveryMessage).font(.caption).foregroundStyle(.secondary) }
      caption(
        "The first backup into an empty bucket or folder makes the encryption key and keeps it in this Mac's Keychain. Copy its recovery key into your password manager: another Mac needs it to read or continue this backup, and without it nobody can open the backup.")
    }

    if let problem = model.backup?.lastError {
      Section(L10n.text("Backup status", language: lang)) {
        Text(L10n.format("Last problem: %@", problem, language: lang)).font(.caption).foregroundStyle(.red)
      }
    } else if backup.isEnabled, let last = model.backup?.lastBackup {
      Section(L10n.text("Backup status", language: lang)) {
        Text(
          L10n.format(
            "Up to date as of %@", last.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale(for: lang))),
            language: lang)
        )
        .font(.caption).foregroundStyle(.secondary)
      }
    }
  }

  // MARK: Where the backup goes

  /// A folder on a WebDAV server: directory URL, user name, app password and subfolder.
  @ViewBuilder private var webDAVFields: some View {
    let lang = language
    TextField(
      L10n.text("WebDAV directory URL", language: lang), text: $backup.webDAVURL,
      prompt: Text("https://dav.example.com/remote.php/dav/files/you")
    )
    .textContentType(.URL)
    .autocorrectionDisabled()
    TextField(L10n.text("User name", language: lang), text: $backup.webDAVUsername)
      .textContentType(.username)
      .autocorrectionDisabled()
    secretField(title: "App password")
    TextField(L10n.text("Subfolder", language: lang), text: $backup.webDAVFolder, prompt: Text("Screencap"))
      .autocorrectionDisabled()
    caption(
      "Compatible with Jianguoyun, Nextcloud, AList / OpenList, NAS and other standard WebDAV servers (HTTPS for remote, HTTP allowed on this Mac). Leave Subfolder empty to save under Screencap/; missing folders are created automatically. App passwords are kept in this Mac's Keychain.")
  }

  /// An S3-compatible bucket: where it is, its name, and an access key for it.
  @ViewBuilder private var bucketFields: some View {
    let lang = language
    switch backup.provider {
    case .amazonS3:
      TextField(L10n.text("Region", language: lang), text: $backup.region, prompt: Text("eu-central-1"))
    case .cloudflareR2:
      TextField(L10n.text("Account ID", language: lang), text: $backup.accountID, prompt: Text(L10n.text("From the R2 overview page", language: lang)))
    case .backblazeB2:
      TextField(L10n.text("Region", language: lang), text: $backup.region, prompt: Text("us-west-004"))
    case .other, .webDAV:
      TextField(L10n.text("Endpoint", language: lang), text: $backup.endpoint, prompt: Text("https://s3.example.com"))
        .autocorrectionDisabled()
      TextField(L10n.text("Region", language: lang), text: $backup.region, prompt: Text("us-east-1"))
    }
    TextField(L10n.text("Bucket", language: lang), text: $backup.bucket)
      .autocorrectionDisabled()
    TextField(L10n.text("Access key ID", language: lang), text: $backup.accessKeyID)
      .autocorrectionDisabled()
    secretField(title: "Secret access key")
    caption(
      "Make the bucket in your provider's console first, then an access key that can read and write it. The secret is kept in this Mac's Keychain.")
  }

  /// The secret's field, saved to the provider's own Keychain item, with whether one is saved as its placeholder.
  private func secretField(title: String) -> some View {
    let lang = language
    let saved = savedSecrets.contains(BackupStores.secretAccount(for: backup.provider))
    return HStack {
      SecureField(
        L10n.text(title, language: lang), text: $secretText,
        prompt: Text(L10n.text(saved ? "Saved in the Keychain" : "Not saved yet", language: lang))
      )
      .textContentType(.password)
      .onSubmit(saveSecret)
      Button(L10n.text("Save", language: lang), action: saveSecret)
        .disabled(secretText.isEmpty)
    }
  }

  func saveSecret() {
    guard !secretText.isEmpty else { return }
    let account = BackupStores.secretAccount(for: backup.provider)
    guard Keychain.write(Data(secretText.utf8), for: account) else {
      checkMessage = L10n.text(
        backup.provider == .webDAV ? "The Keychain refused the password; nothing was saved." : "The Keychain refused the secret; nothing was saved.",
        language: language)
      return
    }
    secretText = ""
    savedSecrets.insert(account)
  }

  static func storedSecrets() -> Set<Keychain.Account> {
    Set([Keychain.Account.backupSecretKey, .backupWebDAVPassword].filter { Keychain.read($0) != nil })
  }

  /// "Other" says which kind it is, now that WebDAV sits next to it.
  func providerTitle(_ provider: BackupProvider) -> String {
    provider == .other ? L10n.text("Other S3-compatible", language: language) : L10n.backupProviderTitle(provider, in: language)
  }

  func caption(_ english: String) -> some View {
    Text(L10n.text(english, language: language)).font(.caption).foregroundStyle(.secondary)
  }

  // MARK: Recovery key

  /// Shows the recovery key in this window, which Screencap never captures. It is never written to a file, which a
  /// synced folder could copy.
  func showRecoveryKey() {
    do {
      shownRecoveryKey = try BackupKeyStore.load()?.recoveryText
    } catch {
      recoveryMessage = String(describing: error)
    }
  }

  /// Copies text marked concealed, so clipboard managers that honour the mark keep no copy.
  func copyConcealed(_ text: String) {
    let pasteboard = NSPasteboard.general
    let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    pasteboard.declareTypes([.string, concealed], owner: nil)
    pasteboard.setString(text, forType: .string)
    pasteboard.setString("", forType: concealed)
    recoveryMessage = L10n.text("Copied. Paste it into your password manager.", language: language)
  }

  /// Keeps backing up into a bucket or folder made on another Mac, with the key it was sealed with.
  func useRecoveryKey() {
    guard let key = BackupKey(recoveryText: recoveryText) else { return }
    do {
      try BackupKeyStore.save(key)
      recoveryText = ""
      hasBackupKey = true
      recoveryMessage = L10n.text("Saved in the Keychain.", language: language)
    } catch {
      recoveryMessage = String(describing: error)
    }
  }
}
