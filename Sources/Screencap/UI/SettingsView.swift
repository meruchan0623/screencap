import AppKit
import Carbon
import ScreencapCore
import ServiceManagement
import SwiftUI

/// The settings window's panes, in toolbar order. `rawValue` names the pane in defaults and snapshot files.
enum SettingsPane: String, CaseIterable {
  case general, capture, privacy, storage, models, agents, resume, backup

  /// The English name, which is also the key of its translation.
  var title: String {
    switch self {
    case .general: "General"
    case .capture: "Capture"
    case .privacy: "Privacy"
    case .storage: "Storage"
    case .models: "Models"
    case .agents: "AI Agents"
    case .resume: "Resume"
    case .backup: "Backup"
    }
  }

  func title(in language: AppLanguage) -> String { L10n.text(title, language: language) }

  /// The SF Symbol on its toolbar tab.
  var symbol: String {
    switch self {
    case .general: "gearshape"
    case .capture: "camera.viewfinder"
    case .privacy: "hand.raised"
    case .storage: "internaldrive"
    case .models: "brain"
    case .agents: "sparkles"
    case .resume: "arrow.uturn.backward.circle"
    case .backup: "externaldrive"
    }
  }
}

/// One pane of the settings window: a grouped form over the settings every pane shares.
struct SettingsPaneView: View {
  let pane: SettingsPane
  let model: AppModel
  @Bindable var state: SettingsState

  var body: some View {
    let lang = state.settings.language
    Form {
      switch pane {
      case .general:
        GeneralPane(model: model, state: state)
      case .capture:
        CapturePane(state: state)
      case .privacy:
        PrivacyPane(model: model, state: state)
      case .storage:
        RetentionSection(
          retention: $state.settings.retention, analysis: $state.settings.analysis, textOnly: $state.settings.textOnlyMode,
          language: lang, location: model.location)
      case .models:
        ModelsSection(model: model, analysis: $state.settings.analysis, textOnly: state.settings.textOnlyMode, language: lang)
      case .agents:
        AgentsSection(access: $state.settings.agents, location: model.location, language: lang)
      case .resume:
        ResumeSection(database: model.database, location: model.location, language: lang, resume: $state.settings.resume)
      case .backup:
        BackupSection(model: model, backup: $state.settings.backup, language: lang)
      }
    }
    .formStyle(.grouped)
  }
}

/// How the app looks and speaks, whether it opens at login, and updates.
private struct GeneralPane: View {
  let model: AppModel
  @Bindable var state: SettingsState
  @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

  var body: some View {
    let lang = state.settings.language
    Section(L10n.text("Appearance", language: lang)) {
      Picker(L10n.text("Theme", language: lang), selection: $state.settings.appearance) {
        ForEach(Appearance.allCases, id: \.self) { Text(L10n.appearanceTitle($0, in: lang)).tag($0) }
      }
      .pickerStyle(.segmented)
      Picker(L10n.text("Language", language: lang), selection: $state.settings.language) {
        ForEach(AppLanguage.allCases, id: \.self) { Text(L10n.languageOptionTitle($0, in: lang)).tag($0) }
      }
      .pickerStyle(.segmented)
      Toggle(L10n.text("Show site icons", language: lang), isOn: $state.settings.fetchesSiteIcons)
      caption("Each site's icon is fetched once from the site itself, so that site sees one request from your Mac. Off shows the browser's icon.", lang)
    }
    Section(L10n.text("Startup", language: lang)) {
      Toggle(L10n.text("Open at login", language: lang), isOn: $launchAtLogin)
        .onChange(of: launchAtLogin) { _, enabled in
          do { if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
          }
        }
      caption("Screencap opens in the menu bar when you log in to this Mac, and starts capturing.", lang)
    }
    if let updates = model.updates { UpdatesSection(updates: updates, language: lang) }
  }
}

/// How often a screenshot is taken when nothing on screen changes.
private struct CapturePane: View {
  @Bindable var state: SettingsState

  var body: some View {
    let lang = state.settings.language
    Section(L10n.text("When to capture", language: lang)) {
      Picker(L10n.text("Capture interval", language: lang), selection: $state.settings.captureInterval) {
        ForEach(intervalOptions, id: \.self) { seconds in
          Text(L10n.intervalTitle(seconds, in: lang)).tag(seconds)
        }
      }
      caption("Maximum time between captures when the screen and input are quiet. Activity changes still capture sooner.", lang)
    }
  }

  private var intervalOptions: [Double] {
    let presets: [Double] = [10, 15, 30, 60, 120, 300]
    let current = state.settings.captureInterval
    if presets.contains(current) { return presets }
    return (presets + [current]).sorted()
  }
}

/// What is never captured, the apps and sites the person leaves out, and how many captures were left out today.
private struct PrivacyPane: View {
  let model: AppModel
  @Bindable var state: SettingsState
  @State private var newExclusion = ""
  @State private var newDomain = ""

  var body: some View {
    let lang = state.settings.language
    Section(L10n.text("Never captured", language: lang)) {
      Text(
        L10n.text(
          "Password managers and their web vaults, password pages, private browser windows, password fields, the locked screen and Screencap's own windows.",
          language: lang))
    }
    Section(L10n.text("Apps to skip", language: lang)) {
      ForEach(state.settings.excludedBundleIDs, id: \.self) { bundleID in
        HStack {
          Text(bundleID)
          Spacer()
          Button(L10n.text("Remove", language: lang)) { state.settings.excludedBundleIDs.removeAll { $0 == bundleID } }
        }
      }
      HStack {
        Picker(L10n.text("Exclude an app", language: lang), selection: $newExclusion) {
          Text(L10n.text("Choose a running app", language: lang)).tag("")
          ForEach(runningApps, id: \.self) { Text($0).tag($0) }
        }
        Button(L10n.text("Add", language: lang)) {
          if !newExclusion.isEmpty, !state.settings.excludedBundleIDs.contains(newExclusion) {
            state.settings.excludedBundleIDs.append(newExclusion)
          }
          newExclusion = ""
        }
        .disabled(newExclusion.isEmpty)
      }
      caption("Nothing is captured while one of these apps is in front, and its windows are left out of other screenshots.", lang)
      caption("Screencap knows the common password managers. If yours is missing, add it here.", lang)
    }
    Section(L10n.text("Sites to skip", language: lang)) {
      ForEach(state.settings.excludedDomains, id: \.self) { domain in
        HStack {
          Text(domain)
          Spacer()
          Button(L10n.text("Remove", language: lang)) { state.settings.excludedDomains.removeAll { $0 == domain } }
        }
      }
      HStack {
        TextField(L10n.text("Exclude a site", language: lang), text: $newDomain, prompt: Text("example.com"))
          .onSubmit(addDomain)
        Button(L10n.text("Add", language: lang), action: addDomain)
          .disabled(CaptureGate.normalizedDomain(newDomain) == nil)
      }
      caption(
        "Nothing is captured while one of these sites, or a subdomain of it, is the page in front. The browser is still captured on other sites.",
        lang)
    }
    Section(L10n.text("Today", language: lang)) {
      BlockedTodayRow(database: model.database, language: lang)
    }
  }

  private func addDomain() {
    state.settings.excludeDomain(newDomain)
    newDomain = ""
  }

  private var runningApps: [String] {
    NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleIdentifier).sorted()
  }
}

/// A grey line under a setting saying what it does.
private func caption(_ english: String, _ language: AppLanguage) -> some View {
  Text(L10n.text(english, language: language)).font(.caption).foregroundStyle(.secondary)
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

/// Sparkle's two switches, the running version and a way to check now.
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
