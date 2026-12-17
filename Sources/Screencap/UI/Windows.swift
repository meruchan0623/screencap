import AppKit
import Carbon
import ScreencapCore
import SwiftUI

/// A borderless panel that takes the keys (for the search field) without making Screencap the active app, the way
/// Spotlight does: what you were working in stays in front.
final class KeyPanel: NSPanel {
  override var canBecomeKey: Bool { true }
}

/// The status item and its panel: a borderless, non-activating panel on the popover material, anchored under the
/// status item, built once and shown in one frame.
@MainActor
final class PanelController: NSObject, NSWindowDelegate {
  let model: AppModel
  let search: PanelSearch
  private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  private var panel: NSPanel!
  private var outsideClick: Any?
  private var hotKey: EventHotKeyRef?
  var openMain: () -> Void = {}
  var openSettings: () -> Void = {}
  /// Called after the menu changed the settings (an app left out of capture), so the app applies them as it does for
  /// the Settings window.
  var settingsChanged: () -> Void = {}
  /// The pause shared with `Screencap mcp`: an agent may have set it, and a pause from this menu is written there too.
  private let pauses = CapturePauseStore()

  init(model: AppModel, hasHotKey: Bool = true) {
    self.model = model
    search = PanelSearch(model: model)
    super.init()
    if let button = statusItem.button {
      button.image = MenuBarGlyph.image()
      button.target = self
      button.action = #selector(statusItemClicked(_:))
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
    }
    buildPanel()
    if hasHotKey { registerHotKey() }
  }

  private func buildPanel() {
    let view = PanelView(
      model: model,
      search: search,
      openMain: { [weak self] in
        self?.hide()
        self?.openMain()
      },
      openActivity: { [weak self] activity, capture in
        guard let self else { return }
        self.hide()
        self.openMain()
        self.model.section = .day
        self.model.select(activity, capture: capture)
      },
      openThread: { [weak self] id in
        guard let self else { return }
        self.hide()
        self.openMain()
        self.model.section = .threads
        self.model.openThreadID = id
        self.model.refresh()
      },
      openResult: { [weak self] result in
        guard let self else { return }
        self.hide()
        self.openMain()
        self.model.open(result: result)
      },
      close: { [weak self] in self?.hide() })
    let hosting = NSHostingView(rootView: view)
    let effect = NSVisualEffectView()
    effect.material = .popover
    effect.state = .active
    effect.blendingMode = .behindWindow
    effect.wantsLayer = true
    effect.layer?.cornerRadius = 14
    effect.layer?.masksToBounds = true
    hosting.translatesAutoresizingMaskIntoConstraints = false
    effect.addSubview(hosting)
    NSLayoutConstraint.activate([
      hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor), hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
      hosting.topAnchor.constraint(equalTo: effect.topAnchor), hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
    ])
    panel = KeyPanel(
      contentRect: NSRect(origin: .zero, size: PanelView.size), styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    panel.delegate = self
    panel.isFloatingPanel = true
    panel.level = .popUpMenu
    panel.backgroundColor = .clear
    panel.isOpaque = false
    panel.hasShadow = true
    panel.contentView = effect
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
  }

  @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
    if NSApp.currentEvent?.type == .rightMouseUp {
      showMenu()
    } else {
      toggle()
    }
  }

  var isShown: Bool { panel.isVisible }

  func toggle() {
    panel.isVisible ? hide() : show()
  }

  func show() {
    model.go(toDay: Date())
    guard let button = statusItem.button, let window = button.window else { return }
    let size = PanelView.size
    let anchor = window.convertToScreen(button.frame)
    let screen = window.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
    let x = min(max(anchor.midX - size.width / 2, screen.minX + 8), screen.maxX - size.width - 8)
    panel.setFrame(NSRect(x: x, y: anchor.minY - size.height - 6, width: size.width, height: size.height), display: true)
    panel.orderFrontRegardless()
    panel.makeKey()
    search.requestFocus()
    outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
      MainActor.assumeIsolated { self?.hide() }
    }
  }

  func hide() {
    panel.orderOut(nil)
    // A cursor the panel set under the pointer, such as the strip's pointing hand, would outlast the panel.
    if panel.frame.contains(NSEvent.mouseLocation) { NSCursor.arrow.set() }
    search.reset()
    if let outsideClick { NSEvent.removeMonitor(outsideClick) }
    outsideClick = nil
  }

  /// Switching to another app or space puts the panel away, as a menu would be.
  func windowDidResignKey(_ notification: Notification) {
    if panel.isVisible { hide() }
  }

  private func showMenu() {
    let menu = NSMenu()
    menu.autoenablesItems = false
    let engine = model.captureEngine
    if engine?.isPaused == true || pauses.isPaused() {
      if let shared = pauses.current() {
        let until = Date(timeIntervalSince1970: shared.until).formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(L10n.locale))
        let note = (shared.by ?? "").hasPrefix("agent") ? "Paused by an agent until %@" : "Paused until %@"
        menu.addItem(withTitle: L10n.format(note, until), action: nil, keyEquivalent: "").isEnabled = false
      }
      menu.addItem(withTitle: L10n.text("Resume capture"), action: #selector(resume), keyEquivalent: "").target = self
    } else {
      for (title, seconds) in [("Pause for 30 minutes", 1800), ("Pause for 1 hour", 3600), ("Pause until tomorrow", -1)] {
        let item = menu.addItem(withTitle: L10n.text(title), action: #selector(pause(_:)), keyEquivalent: "")
        item.target = self
        item.tag = seconds
      }
    }
    menu.addItem(withTitle: L10n.text("Capture now"), action: #selector(captureNow), keyEquivalent: "").target = self
    menu.addItem(.separator())
    addPrivacyItems(to: menu)
    menu.addItem(.separator())
    menu.addItem(withTitle: L10n.text("Open Screencap"), action: #selector(openMainFromMenu), keyEquivalent: "").target = self
    menu.addItem(withTitle: L10n.text("Settings…"), action: #selector(openSettingsFromMenu), keyEquivalent: ",").target = self
    if let updates = model.updates {
      menu.addItem(withTitle: updates.actionTitle ?? L10n.text("Check for Updates…"), action: #selector(checkForUpdates), keyEquivalent: "").target = self
    }
    menu.addItem(.separator())
    menu.addItem(withTitle: L10n.text("Quit Screencap"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    statusItem.menu = menu
    statusItem.button?.performClick(nil)
    statusItem.menu = nil
  }

  @objc private func pause(_ sender: NSMenuItem) {
    let duration: TimeInterval
    if sender.tag > 0 {
      duration = TimeInterval(sender.tag)
    } else {
      let tomorrow = Calendar.current.startOfDay(for: Date().addingTimeInterval(86_400)).addingTimeInterval(4 * 3600)
      duration = tomorrow.timeIntervalSinceNow
    }
    model.captureEngine?.pause(for: duration)
    // Written where agents and `status` read it: a pause the person set is theirs, and no agent can end it.
    pauses.pause(until: Date().timeIntervalSince1970 + duration, by: "menu")
  }

  @objc private func resume() {
    pauses.resume()
    model.captureEngine?.resume()
  }
  @objc private func captureNow() { model.captureEngine?.capture(.manual) }
  @objc private func openMainFromMenu() { openMain() }
  @objc private func openSettingsFromMenu() { openSettings() }
  @objc private func checkForUpdates() { model.updates?.checkOrInstall() }

  // MARK: Forget and leave out

  /// What a forget menu item carries: its request and the question that confirms it.
  private final class ForgetChoice: NSObject {
    let request: ForgetRequest
    let question: String
    let count: Int
    let summaries: ForgetSummaries
    init(request: ForgetRequest, question: String, count: Int, summaries: ForgetSummaries) {
      self.request = request
      self.question = question
      self.count = count
      self.summaries = summaries
    }
  }

  /// "Forget Recent History" (the last 10 minutes, the last hour, today) and today's apps, each with its sites, to
  /// forget from today or to stop capturing. An item that would forget nothing is shown but disabled.
  private func addPrivacyItems(to menu: NSMenu) {
    let database = model.database
    let now = Date()
    let forget = NSMenu()
    forget.autoenablesItems = false
    let spans: [(String, String, ForgetRequest)] = [
      ("Last 10 minutes", "Forget the last 10 minutes?", .last(600, now: now.timeIntervalSince1970)),
      ("Last hour", "Forget the last hour?", .last(3600, now: now.timeIntervalSince1970)),
      ("All of today", "Forget everything from today?", .today(now: now)),
    ]
    for (title, question, request) in spans {
      addForgetItem(to: forget, title: L10n.text(title), question: L10n.text(question), request: request, database: database)
    }
    let forgetItem = menu.addItem(withTitle: L10n.text("Forget Recent History"), action: nil, keyEquivalent: "")
    forgetItem.submenu = forget
    addBlockedItem(to: menu, database: database, now: now)

    let today = ForgetRequest.today(now: now)
    let apps = ((try? database.recentApps(from: today.start, to: today.end)) ?? []).filter { $0.bundleID != Bundle.main.bundleIdentifier }
    guard !apps.isEmpty else { return }
    let appsMenu = NSMenu()
    appsMenu.autoenablesItems = false
    let current = model.settings.current
    let excluded = current.allExcludedBundleIDs
    for app in apps {
      let item = appsMenu.addItem(withTitle: L10n.format("%1$@ (%2$ld screens)", app.name, app.screens), action: nil, keyEquivalent: "")
      if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID) {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        item.image = icon
      }
      let sub = NSMenu()
      sub.autoenablesItems = false
      addForgetItem(
        to: sub, title: L10n.format("Forget %@ from today…", app.name), question: L10n.format("Forget %@ from today?", app.name),
        request: .today(bundleID: app.bundleID, now: now), database: database)
      for host in app.hosts {
        addForgetItem(
          to: sub, title: L10n.format("Forget %@ from today…", host), question: L10n.format("Forget %@ from today?", host),
          request: .today(bundleID: app.bundleID, host: host, now: now), database: database)
      }
      sub.addItem(.separator())
      if excluded.contains(app.bundleID) {
        sub.addItem(withTitle: L10n.format("%@ is not captured", app.name), action: nil, keyEquivalent: "").isEnabled = false
      } else {
        let exclude = sub.addItem(withTitle: L10n.format("Don't capture %@…", app.name), action: #selector(exclude(_:)), keyEquivalent: "")
        exclude.target = self
        exclude.representedObject = [app.bundleID, app.name]
      }
      // A site can be left out without leaving out the browser.
      var offered = Set<String>()
      for host in app.hosts {
        guard let domain = CaptureGate.normalizedDomain(host), offered.insert(domain).inserted else { continue }
        if current.isExcludedSite(host) {
          sub.addItem(withTitle: L10n.format("%@ is not captured", domain), action: nil, keyEquivalent: "").isEnabled = false
        } else {
          let exclude = sub.addItem(withTitle: L10n.format("Don't capture %@…", domain), action: #selector(excludeSite(_:)), keyEquivalent: "")
          exclude.target = self
          exclude.representedObject = domain
        }
      }
      item.submenu = sub
    }
    menu.addItem(withTitle: L10n.text("Today's Apps"), action: nil, keyEquivalent: "").submenu = appsMenu
  }

  private func addForgetItem(to menu: NSMenu, title: String, question: String, request: ForgetRequest, database: AppDatabase) {
    let count = (try? database.forgettableCount(request)) ?? 0
    let summaries = ForgetSummaries.count(request, in: database)
    let any = count + summaries.total > 0
    let item = menu.addItem(withTitle: any ? title + (title.hasSuffix("…") ? "" : "…") : title, action: #selector(forget(_:)), keyEquivalent: "")
    item.target = self
    item.isEnabled = any
    item.representedObject = ForgetChoice(request: request, question: question, count: count, summaries: summaries)
  }

  /// Asks first, then forgets in the background: the rows in one transaction, then their files, then every view
  /// and the understanding passes catch up.
  @objc private func forget(_ sender: NSMenuItem) {
    guard let choice = sender.representedObject as? ForgetChoice else { return }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = choice.question
    alert.informativeText = Self.forgetText(count: choice.count, summaries: choice.summaries)
    alert.addButton(withTitle: L10n.text("Forget")).hasDestructiveAction = true
    alert.addButton(withTitle: L10n.text("Cancel"))
    NSApp.activate()
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    hide()
    let database = model.database
    let location = model.location
    // "The last 10 minutes" means up to the moment the person said yes, not when the menu opened.
    var request = choice.request
    request.end = max(request.end, Date().timeIntervalSince1970)
    Task.detached(priority: .userInitiated) { [weak self] in
      let outcome: Result<ForgetReport, any Error> = Result { try database.forget(request) }
      if case .success(let report) = outcome { report.removeFiles(in: location) }
      await self?.forgot(outcome)
      // A sorting pass that read an activity before the forget may have written it back after: put it right.
      try? await Task.sleep(for: .seconds(5))
      if (try? database.repairDanglingActivities()) ?? 0 > 0 { await self?.forgot(nil) }
    }
  }

  /// What a forget deletes: the screenshots, and the hour and day summaries written about them, by level.
  static func forgetText(count: Int, summaries: ForgetSummaries) -> String {
    var parts: [String] = []
    if count > 0 {
      parts.append(L10n.format(
        "This deletes %ld screenshots and their text from this Mac and from the backup, with the activities made only from them.",
        count))
    }
    if summaries.total > 0 {
      parts.append(L10n.format(
        count > 0 ? "It also deletes %1$ld hour summaries and %2$ld day summaries written about them."
          : "This deletes %1$ld hour summaries and %2$ld day summaries of this time from this Mac and from the backup.",
        summaries.hours, summaries.days))
    }
    parts.append(L10n.text("It cannot be undone."))
    return parts.joined(separator: " ")
  }

  private func forgot(_ outcome: Result<ForgetReport, any Error>?) {
    if case .failure(let error) = outcome {
      Log.ui.error("forget failed: \(String(describing: error), privacy: .public)")
      let alert = NSAlert()
      alert.messageText = L10n.format("Could not forget: %@", error.localizedDescription)
      NSApp.activate()
      alert.runModal()
      return
    }
    if case .success(let report) = outcome {
      Log.ui.info("forgot captures=\(report.captures, privacy: .public) activities=\(report.deletedActivities.count, privacy: .public)")
      // The recorder's remembered last frames may be gone; an identical next frame must not point at them.
      model.captureEngine?.historyForgotten()
    }
    model.refresh()
    model.understanding?.poke()
    model.digests?.poke()
  }

  /// "Kept Out Today (n)": how many captures were refused today and why, when any were.
  private func addBlockedItem(to menu: NSMenu, database: AppDatabase, now: Date) {
    let counts = (try? database.blockedCaptures(day: TimeFormatter().day(now.timeIntervalSince1970))) ?? []
    let total = counts.reduce(0) { $0 + $1.count }
    guard total > 0 else { return }
    let sub = NSMenu()
    sub.autoenablesItems = false
    for entry in counts {
      let title = "\(BlockedTally.title(entry.reason, language: L10n.language))  \(entry.count)"
      sub.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
    }
    menu.addItem(withTitle: L10n.format("Kept Out Today (%ld)", total), action: nil, keyEquivalent: "").submenu = sub
  }

  /// Leaves a site (with its subdomains) out of capture from now on, as adding it under Settings does.
  @objc private func excludeSite(_ sender: NSMenuItem) {
    guard let domain = sender.representedObject as? String else { return }
    let alert = NSAlert()
    alert.messageText = L10n.format("Stop capturing %@?", domain)
    alert.informativeText = L10n.format(
      "Screencap will capture nothing while %@ or one of its subdomains is the page in front. What was already captured stays until you forget it. You can change this in Settings.",
      domain)
    alert.addButton(withTitle: L10n.text("Don't Capture"))
    alert.addButton(withTitle: L10n.text("Cancel"))
    NSApp.activate()
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    model.settings.update { $0.excludeDomain(domain) }
    settingsChanged()
  }

  /// Leaves an app out of capture from now on, as adding it under Settings > Excluded apps does.
  @objc private func exclude(_ sender: NSMenuItem) {
    guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
    let (bundleID, name) = (pair[0], pair[1])
    let alert = NSAlert()
    alert.messageText = L10n.format("Stop capturing %@?", name)
    alert.informativeText = L10n.format(
      "Screencap will leave %@ out of every screenshot from now on. What was already captured stays until you forget it. You can change this in Settings.",
      name)
    alert.addButton(withTitle: L10n.text("Don't Capture"))
    alert.addButton(withTitle: L10n.text("Cancel"))
    NSApp.activate()
    guard alert.runModal() == .alertFirstButtonReturn else { return }
    model.settings.update { settings in
      if !settings.excludedBundleIDs.contains(bundleID) { settings.excludedBundleIDs.append(bundleID) }
    }
    settingsChanged()
  }

  /// ⌥⌘S anywhere toggles the panel; ⌥⌘R, registered by `ResumePaletteController`, opens the resume palette.
  /// Carbon hot keys need no Accessibility permission.
  private func registerHotKey() {
    var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let selfPointer = Unmanaged.passUnretained(self).toOpaque()
    InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
      guard let userData, let event else { return noErr }
      // Every installed handler sees every hot key, so each answers only to its own.
      var pressed = EventHotKeyID()
      GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
        MemoryLayout<EventHotKeyID>.size, nil, &pressed)
      guard pressed.id == 1 else { return noErr }
      let controller = Unmanaged<PanelController>.fromOpaque(userData).takeUnretainedValue()
      MainActor.assumeIsolated { controller.toggle() }
      return noErr
    }, 1, &spec, selfPointer, nil)
    let id = EventHotKeyID(signature: OSType(0x5343_4150), id: 1)
    RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(cmdKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
  }
}

/// The main window: transparent title bar over the app's own top bar, flat content.
@MainActor
final class MainWindowController: NSWindowController, NSWindowDelegate {
  /// Called when the window closes, so the owner can let the whole view tree and its loaded screenshots go.
  var onClose: () -> Void = {}
  private weak var model: AppModel?
  private var keyMonitor: Any?

  convenience init(model: AppModel) {
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
      styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.titlebarAppearsTransparent = true
    window.titleVisibility = .hidden
    window.title = "Screencap"
    window.minSize = NSSize(width: 980, height: 560)
    let hosting = NSHostingView(rootView: MainView(model: model))
    // The window keeps its own size; by default the hosting view would shrink it to the content's minimum.
    hosting.sizingOptions = []
    // The view's toolbar (day, search, Day/Threads) becomes the window's, in one row with the window buttons.
    hosting.sceneBridgingOptions = [.toolbars]
    window.toolbarStyle = .unified
    window.contentView = hosting
    window.isReleasedWhenClosed = false
    let restored = window.setFrameUsingName("ScreencapMain")
    if !restored || window.frame.width < window.minSize.width || window.frame.height < window.minSize.height {
      window.setContentSize(NSSize(width: 1180, height: 780))
      window.center()
    }
    window.setFrameAutosaveName("ScreencapMain")
    self.init(window: window)
    self.model = model
    window.delegate = self
  }

  /// Space expands the selected activity's screenshot (unless a text field has the keys); while one is expanded,
  /// ← and → step through the activity's screenshots and Esc or Space close it. Keys open it at once, without motion.
  private func watchKeys() {
    guard keyMonitor == nil else { return }
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      let keyCode = event.keyCode
      let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
      let number = event.window?.windowNumber
      let characters = event.charactersIgnoringModifiers
      let handled = MainActor.assumeIsolated { self?.handle(keyCode: keyCode, characters: characters, plain: plain, windowNumber: number) ?? false }
      return handled ? nil : event
    }
  }

  /// Whether the key was taken (see `watchKeys`).
  private func handle(keyCode: UInt16, characters: String?, plain: Bool, windowNumber: Int?) -> Bool {
    guard let model, let window, windowNumber == window.windowNumber else { return false }
    // "+" needs Shift on most keyboards.
    if model.section == .canvas, plain || characters == "+", !(window.firstResponder is NSText) {
      return model.canvas.handle(keyCode: keyCode, characters: characters)
    }
    guard plain else { return false }
    if model.expandedCaptureID != nil {
      // Typing in a field inside the lightbox (the text drawer's "Find in text") keeps Space and arrows; Esc still closes.
      guard !(window.firstResponder is NSText) || keyCode == 53 else { return false }
      switch keyCode {
      case 123: model.step(-1)
      case 124: model.step(1)
      case 49, 53: model.collapse()
      default: return false
      }
      return true
    }
    if keyCode == 49, model.selectedActivityID != nil, !(window.firstResponder is NSText) {
      model.expand()
      return true
    }
    return false
  }

  func show() {
    watchKeys()
    let switching = NSApp.activationPolicy() != .regular
    NSApp.setActivationPolicy(.regular)
    showWindow(nil)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate()
    guard switching else { return }
    // Becoming a regular app can drop the activation just asked for, and Stage Manager then files the window in its
    // side strip; once the switch has settled, ask again so the window comes to the front.
    DispatchQueue.main.async { [weak self] in
      NSApp.activate()
      self?.window?.makeKeyAndOrderFront(nil)
    }
  }

  func windowWillClose(_ notification: Notification) {
    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
    keyMonitor = nil
    model?.expandedCaptureID = nil
    NSApp.setActivationPolicy(.accessory)
    onClose()
  }
}

/// How many hour and day summaries a forget would delete, chosen as the store's forget chooses them (plan §12.3): the
/// hours overlapping the span (for one app or site, only the hours whose facts name it) and the days holding them.
/// For the confirmation only; the forget itself picks the rows in its own transaction.
struct ForgetSummaries: Equatable {
  var hours = 0
  var days = 0
  var total: Int { hours + days }

  static func count(_ request: ForgetRequest, in database: AppDatabase) -> ForgetSummaries {
    guard request.start <= request.end,
      let rows = try? database.digests(level: nil, from: request.start, to: max(request.end, request.start + 0.001))
    else { return ForgetSummaries() }
    let hours = rows.filter { row in
      guard row.level == .hour else { return false }
      guard request.bundleID != nil || request.host != nil else { return true }
      guard let facts = HourFacts.decode(row.facts) else { return false }
      if let host = request.host { return facts.hosts.contains(host) }
      return request.bundleID.map(facts.bundleIDs.contains) ?? false
    }
    let filtered = request.bundleID != nil || request.host != nil
    let days = rows.filter { day in
      guard day.level == .day else { return false }
      return !filtered || hours.contains { $0.startAt >= day.startAt && $0.startAt < day.endAt }
    }
    return ForgetSummaries(hours: hours.count, days: days.count)
  }
}
