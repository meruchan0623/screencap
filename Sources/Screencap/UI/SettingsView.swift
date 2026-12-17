import AppKit
import Carbon
import Combine
import ScreencapCore
import ServiceManagement
import SwiftUI

/// Only what operating capture, understanding (with the person's own model service) and the backup needs.
struct SettingsView: View {
  let model: AppModel
  var onChange: () -> Void
  @State private var settings: ScreencapCore.Settings
  @State private var backupSecret = ""
  @State private var newExclusion = ""
  @State private var newDomain = ""
  @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
  @State private var recoveryMessage: String?
  @State private var recoveryText = ""
  @State private var hasBackupKey = (try? BackupKeyStore.load()) != nil
  @State private var hasBackupSecret = Keychain.read(.backupSecretKey) != nil
  @State private var checkMessage: String?
  @State private var isChecking = false
  @State private var shownRecoveryKey: String?

  init(model: AppModel, onChange: @escaping () -> Void) {
    self.model = model
    self.onChange = onChange
    _settings = State(initialValue: model.settings.current)
  }

  var body: some View {
    let lang = settings.language
    Form {
      Section(L10n.text("Appearance", language: lang)) {
        Picker(L10n.text("Theme", language: lang), selection: $settings.appearance) {
          ForEach(Appearance.allCases, id: \.self) { Text(L10n.appearanceTitle($0, in: lang)).tag($0) }
        }
        .pickerStyle(.segmented)
        Picker(L10n.text("Language", language: lang), selection: $settings.language) {
          ForEach(AppLanguage.allCases, id: \.self) { Text(L10n.languageOptionTitle($0, in: lang)).tag($0) }
        }
        .pickerStyle(.segmented)
        Toggle(L10n.text("Show site icons", language: lang), isOn: $settings.fetchesSiteIcons)
        Text(L10n.text("Each site's icon is fetched once from the site itself, so that site sees one request from your Mac. Off shows the browser's icon.", language: lang))
          .font(.caption).foregroundStyle(.secondary)
      }
      ModelsSection(model: model, analysis: $settings.analysis, textOnly: $settings.textOnlyMode, language: lang)
      Section(L10n.text("Capture", language: lang)) {
        Picker(L10n.text("Capture interval", language: lang), selection: $settings.captureInterval) {
          ForEach(intervalOptions, id: \.self) { seconds in
            Text(L10n.intervalTitle(seconds, in: lang)).tag(seconds)
          }
        }
        Text(L10n.text("Maximum time between captures when the screen and input are quiet. Activity changes still capture sooner.", language: lang))
          .font(.caption).foregroundStyle(.secondary)
        Toggle(L10n.text("Open at login", language: lang), isOn: $launchAtLogin)
          .onChange(of: launchAtLogin) { _, enabled in
            do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {
              launchAtLogin = SMAppService.mainApp.status == .enabled
            }
          }
        Text(L10n.text("Captures older than 14 days are deleted from this Mac, with their screenshots and screen text. Activities and threads stay.", language: lang))
          .font(.caption).foregroundStyle(.secondary)
        LabeledContent(L10n.text("Never capture", language: lang), value: L10n.text("Password managers and their web vaults, private browser windows", language: lang))
        Text(L10n.text("Screencap knows the common password managers. If yours is missing, add it here.", language: lang))
          .font(.caption).foregroundStyle(.secondary)
        ForEach(settings.excludedBundleIDs, id: \.self) { bundleID in
          HStack {
            Text(bundleID)
            Spacer()
            Button(L10n.text("Remove", language: lang)) { settings.excludedBundleIDs.removeAll { $0 == bundleID } }
          }
        }
        HStack {
          Picker(L10n.text("Exclude an app", language: lang), selection: $newExclusion) {
            Text(L10n.text("Choose a running app", language: lang)).tag("")
            ForEach(runningApps, id: \.self) { Text($0).tag($0) }
          }
          Button(L10n.text("Add", language: lang)) {
            if !newExclusion.isEmpty, !settings.excludedBundleIDs.contains(newExclusion) { settings.excludedBundleIDs.append(newExclusion) }
            newExclusion = ""
          }
          .disabled(newExclusion.isEmpty)
        }
        ForEach(settings.excludedDomains, id: \.self) { domain in
          HStack {
            Text(domain)
            Spacer()
            Button(L10n.text("Remove", language: lang)) { settings.excludedDomains.removeAll { $0 == domain } }
          }
        }
        HStack {
          TextField(L10n.text("Exclude a site", language: lang), text: $newDomain, prompt: Text("example.com"))
            .onSubmit(addDomain)
          Button(L10n.text("Add", language: lang), action: addDomain)
            .disabled(CaptureGate.normalizedDomain(newDomain) == nil)
        }
        Text(L10n.text("Nothing is captured while one of these sites, or a subdomain of it, is the page in front. The browser is still captured on other sites.", language: lang))
          .font(.caption).foregroundStyle(.secondary)
        BlockedTodayRow(database: model.database, language: lang)
      }
      AgentsSection(access: $settings.agents, location: model.location, language: lang)
      Section(L10n.text("Backup", language: lang)) {
        Toggle(L10n.text("Back up to your own storage", language: lang), isOn: $settings.backup.isEnabled)
        Picker(L10n.text("Provider", language: lang), selection: $settings.backup.provider) {
          ForEach(BackupProvider.allCases, id: \.self) { Text(L10n.backupProviderTitle($0, in: lang)).tag($0) }
        }
        switch settings.backup.provider {
        case .amazonS3:
          TextField(L10n.text("Region", language: lang), text: $settings.backup.region, prompt: Text("eu-central-1"))
        case .cloudflareR2:
          TextField(L10n.text("Account ID", language: lang), text: $settings.backup.accountID, prompt: Text(L10n.text("From the R2 overview page", language: lang)))
        case .backblazeB2:
          TextField(L10n.text("Region", language: lang), text: $settings.backup.region, prompt: Text("us-west-004"))
        case .other:
          TextField(L10n.text("Endpoint", language: lang), text: $settings.backup.endpoint, prompt: Text("https://s3.example.com"))
          TextField(L10n.text("Region", language: lang), text: $settings.backup.region, prompt: Text("us-east-1"))
        }
        TextField(L10n.text("Bucket", language: lang), text: $settings.backup.bucket)
        TextField(L10n.text("Access key ID", language: lang), text: $settings.backup.accessKeyID)
        HStack {
          SecureField(L10n.text(hasBackupSecret ? "Secret saved in the Keychain" : "Secret access key", language: lang), text: $backupSecret)
          Button(L10n.text("Save", language: lang)) {
            guard Keychain.write(Data(backupSecret.utf8), for: .backupSecretKey) else {
              checkMessage = L10n.text("The Keychain refused the secret; nothing was saved.", language: lang)
              return
            }
            backupSecret = ""
            hasBackupSecret = true
          }
          .disabled(backupSecret.isEmpty)
        }
        HStack {
          Button(L10n.text(isChecking ? "Checking…" : "Check connection", language: lang)) {
            isChecking = true
            let backup = settings.backup
            Task {
              checkMessage = L10n.text(await BackupDriver.check(backup), language: lang)
              isChecking = false
            }
          }
          .disabled(isChecking)
          if let checkMessage { Text(checkMessage).font(.caption).foregroundStyle(.secondary) }
        }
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
        Text(
          L10n.text("Screenshots and history are encrypted on this Mac before upload, so the provider sees only object names, which carry dates, their sizes and upload times. The first backup into an empty bucket makes the key. Copy its recovery key into your password manager: another Mac needs it to read or continue the backup, and without it nobody can read the backup.", language: lang)
        )
        .font(.caption).foregroundStyle(.secondary)
        if let problem = model.backup?.lastError {
          Text(L10n.format("Last problem: %@", problem, language: lang)).font(.caption).foregroundStyle(.red)
        } else if settings.backup.isEnabled, let last = model.backup?.lastBackup {
          Text(L10n.format("Up to date as of %@", last.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale(for: lang))), language: lang)).font(.caption).foregroundStyle(.secondary)
        }
      }
      ResumeSection(database: model.database, location: model.location, language: lang, resume: $settings.resume)
      if let updates = model.updates { UpdatesSection(updates: updates, language: lang) }
    }
    .formStyle(.grouped)
    .frame(minWidth: 520, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
    .onChange(of: settings) { old, value in
      guard value != model.settings.current else { return }
      model.settings.update { $0 = value }
      if old.language != value.language {
        LanguageState.shared.set(value.language)
        L10n.apply(toBundle: value.language)
      }
      onChange()
    }
    // Any defaults write in the process posts this, window frames included, so it only rereads the settings.
    // Posted on whichever thread wrote (Sparkle writes from its own), so it is brought to the main thread first.
    .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: DispatchQueue.main)) { _ in
      syncFromStore()
    }
    // Coming back to the window also rereads the Keychain, where onboarding may have saved a key meanwhile.
    .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
      syncFromStore(keychain: true)
    }
  }

  private func syncFromStore(keychain: Bool = false) {
    let latest = model.settings.current
    if settings != latest {
      settings = latest
    }
    guard keychain else { return }
    let storedHasSecret = Keychain.read(.backupSecretKey) != nil
    if hasBackupSecret != storedHasSecret {
      hasBackupSecret = storedHasSecret
    }
  }

  private func addDomain() {
    settings.excludeDomain(newDomain)
    newDomain = ""
  }

  var runningApps: [String] {
    NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleIdentifier).sorted()
  }

  private var intervalOptions: [Double] {
    let presets: [Double] = [10, 15, 30, 60, 120, 300]
    if presets.contains(settings.captureInterval) { return presets }
    return (presets + [settings.captureInterval]).sorted()
  }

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
    recoveryMessage = L10n.text("Copied. Paste it into your password manager.", language: settings.language)
  }

  /// Keeps backing up into a bucket made on another Mac, with the key it was sealed with.
  func useRecoveryKey() {
    guard let key = BackupKey(recoveryText: recoveryText) else { return }
    do {
      try BackupKeyStore.save(key)
      recoveryText = ""
      hasBackupKey = true
      recoveryMessage = L10n.text("Saved in the Keychain.", language: settings.language)
    } catch {
      recoveryMessage = String(describing: error)
    }
  }
}

/// How many captures were kept out today and why (`AppDatabase.blockedCaptures`), so a quiet day can be told from
/// one Screencap left out on purpose.
struct BlockedTodayRow: View {
  let database: AppDatabase
  let language: AppLanguage
  @State private var summary: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      LabeledContent(L10n.text("Kept out today", language: language), value: summary ?? "")
      Text(L10n.text("Captures left out on purpose: an excluded app or site, a private window, a password field or prompt, or a pause.", language: language))
        .font(.caption).foregroundStyle(.secondary)
    }
    .task {
      let database = database
      let language = language
      summary = await Task.detached(priority: .utility) {
        BlockedTally.summary((try? database.blockedCaptures(day: TimeFormatter().day(Date().timeIntervalSince1970))) ?? [], language: language)
      }.value
    }
  }
}

/// Words for `CaptureGate.BlockReason`s, for Settings and the menu.
enum BlockedTally {
  static func title(_ reason: CaptureGate.BlockReason, language: AppLanguage) -> String {
    let english =
      switch reason {
      case .paused: "Paused"
      case .excludedApp: "Excluded app"
      case .excludedSite: "Excluded site"
      case .passwordPage: "Password page"
      case .privateWindow: "Private window"
      case .secureInput: "Password field"
      case .authDialog: "Password prompt"
      case .screenUnavailable, .permissionLost, .idle: reason.rawValue
      }
    return L10n.text(english, language: language)
  }

  /// "Private window 3 · Excluded site 2", or "None".
  static func summary(_ counts: [(reason: CaptureGate.BlockReason, count: Int, lastAt: Double)], language: AppLanguage) -> String {
    guard !counts.isEmpty else { return L10n.text("None", language: language) }
    return counts.map { "\(title($0.reason, language: language)) \($0.count)" }.joined(separator: " · ")
  }
}

/// Sparkle's two switches, the running version and a way to check now.
/// Resume: what opens it, and which browsers it may ask about their tabs.
struct ResumeSection: View {
  let database: AppDatabase
  let location: StoreLocation
  let language: AppLanguage
  @Binding var resume: ResumeSettings
  @State private var recording = false
  @State private var keyMonitor: Any?
  @State private var recordingHint: String?
  @State private var excluded: [ThingExclusion] = []
  @State private var automation = AutomationAccess.summary()
  @State private var asking = false
  @State private var rebuilt: String?

  var body: some View {
    Section(L10n.text("Resume", language: language)) {
      Toggle(L10n.text("Jump back into a thread", language: language), isOn: $resume.isEnabled)
      if resume.isEnabled {
        details
      } else {
        Text(L10n.text("Off, the shortcut opens nothing and Screencap stops working out the places of each thread.", language: language))
          .font(.caption).foregroundStyle(.secondary)
      }
    }
    .onAppear { excluded = (try? database.excludedPlaces()) ?? [] }
    .onDisappear { stopRecording() }
  }

  @ViewBuilder private var details: some View {
    HStack {
      Text(L10n.text("Shortcut", language: language))
      Spacer()
      if resume.shortcut != nil, !recording {
        Button(L10n.text("Use ⌥Space", language: language)) { resume.shortcut = nil }
          .buttonStyle(.borderless)
      }
      Button(recording ? L10n.text("Type the shortcut…", language: language) : ResumePaletteController.shortcutName) {
        recording ? stopRecording() : startRecording()
      }
      .font(.mono(12))
    }
    if let note = recordingHint ?? ResumeShortcut.shared.problem {
      Text(note).font(.caption).foregroundStyle(.orange)
    }
    HStack {
      Text(L10n.text(automation, language: language)).font(.caption).foregroundStyle(.secondary)
      Spacer()
      if AutomationAccess.anyUnasked() {
        Button(L10n.text(asking ? "Asking…" : "Ask", language: language)) {
          asking = true
          Task {
            let states = await AutomationAccess.request()
            automation = AutomationAccess.outcome(of: states)
            asking = false
          }
        }
        .disabled(asking)
      } else {
        Button(L10n.text("Open Settings", language: language)) { AutomationAccess.openSettings() }
      }
    }
    Text(
      L10n.text("To put you back on the right page, Screencap asks your browser which tabs are open. Without that it can only bring the browser's window forward.", language: language)
    )
    .font(.caption).foregroundStyle(.secondary)
    HStack {
      Text(rebuilt ?? L10n.text("Places are worked out again every ten minutes.", language: language)).font(.caption).foregroundStyle(.secondary)
      Spacer()
      Button(L10n.text("Rebuild now", language: language)) {
        rebuilt = L10n.text("Working…", language: language)
        let database = database
        let cache = location.claudeSessionCache
        Task.detached(priority: .utility) {
          let sessions = ClaudeSessionIndex.build(cache: cache)
          let report = try? BindingBuilder().rebuild(
            in: database, readers: ThingReaders.standard(sessions: sessions))
          let said =
            report.map { L10n.format("%ld places in %ld threads.", $0.things, $0.threads, language: language) }
            ?? L10n.text("Could not rebuild.", language: language)
          await MainActor.run { rebuilt = said }
        }
      }
    }
    if !excluded.isEmpty {
      DisclosureGroup(L10n.format("Places taken out of threads (%ld)", excluded.count, language: language)) {
        ForEach(excluded) { item in
          HStack {
            VStack(alignment: .leading, spacing: 1) {
              Text(item.thing.label).lineLimit(1).truncationMode(.middle)
              Text(L10n.format("Out of %@", item.threadName, language: language)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button(L10n.text("Put back", language: language)) {
              guard let thingID = item.thing.id else { return }
              try? database.include(thingID: thingID, inThread: item.threadID)
              excluded = (try? database.excludedPlaces()) ?? []
            }
          }
        }
      }
    }
  }

  /// Takes the next key press in this window as the new shortcut. The current one is let go meanwhile, so it can be
  /// typed without opening the palette; escape leaves things as they were.
  private func startRecording() {
    recording = true
    recordingHint = nil
    ResumeShortcut.shared.pause(true)
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
      MainActor.assumeIsolated {
        let bare = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        if bare, Int(event.keyCode) == kVK_Escape {
          stopRecording()
        } else if let shortcut = Shortcut(event: event) {
          resume.shortcut = shortcut == .optionSpace ? nil : shortcut
          stopRecording()
        } else {
          recordingHint = L10n.text("Hold ⌘, ⌥ or ⌃ with the key, or press escape to keep the shortcut you have.", language: language)
        }
      }
      return nil
    }
  }

  private func stopRecording() {
    guard recording else { return }
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    keyMonitor = nil
    recording = false
    recordingHint = nil
    ResumeShortcut.shared.pause(false)
  }
}

struct UpdatesSection: View {
  @Bindable var updates: Updates
  let language: AppLanguage

  var body: some View {
    Section(L10n.text("Updates", language: language)) {
      Toggle(L10n.text("Check for updates automatically", language: language), isOn: $updates.automaticallyChecks)
      Toggle(L10n.text("Download and install updates automatically", language: language), isOn: $updates.automaticallyInstalls)
        .disabled(!updates.automaticallyChecks)
      HStack {
        Text("Screencap \(Updates.currentVersion)")
        Spacer()
        Button(updates.actionTitle(language: language) ?? L10n.text("Check Now", language: language)) { updates.checkOrInstall() }
          .disabled(updates.actionTitle == nil && !updates.canCheck)
      }
      Text(caption).font(.caption).foregroundStyle(.secondary)
    }
  }

  var caption: String {
    if case .ready = updates.state {
      return L10n.text("The update installs the next time your screen locks, or when you quit Screencap.", language: language)
    }
    let installs = updates.automaticallyInstalls && updates.automaticallyChecks
      ? L10n.text("Updates install while your screen is locked.", language: language)
      : L10n.text("Screencap asks before it installs an update.", language: language)
    guard let last = updates.lastCheck else { return installs }
    let when = last.formatted(Date.RelativeFormatStyle(presentation: .named).locale(L10n.locale(for: language)))
    return L10n.format("%@ Last checked %@.", installs, when, language: language)
  }
}
