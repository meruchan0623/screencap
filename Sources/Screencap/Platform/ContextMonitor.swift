import AppKit
import ApplicationServices
import ScreencapCore

/// Knows the frontmost app, window title and browser page, and reports changes and lifecycle markers.
///
/// Everything is pushed: workspace notifications for app switches, sleep and session changes, distributed
/// notifications for screen lock, and an Accessibility observer on the frontmost app for window and title changes.
/// Busy pages change their title several times a second, so title events are throttled: the first is handled at
/// once, then at most one more per two seconds.
@MainActor
final class ContextMonitor {
  var onContextChange: ((ForegroundContext) -> Void)?
  /// The app, title, site or path in front changed; dwell capture times its view trigger from this.
  var onViewChange: ((ForegroundContext) -> Void)?
  var onMarker: ((MarkerKind) -> Void)?
  var onApplicationsChanged: (() -> Void)?

  private(set) var current = ForegroundContext()
  private var observer: AXObserver?
  private var observedPID: pid_t?
  private var lastTitleEvent = Date.distantPast
  private var pendingTitleRead: Timer?
  private var webArea: (window: AXUIElement, title: String?, area: AXUIElement)?
  /// `webArea` for the window on top of each display that is not the focused one.
  private var displayWebAreas: [CGDirectDisplayID: (window: AXUIElement, title: String?, area: AXUIElement)] = [:]
  private var manualAXEnabledPIDs: Set<pid_t> = []
  private var tokens: [NSObjectProtocol] = []
  static let titleThrottle: TimeInterval = 2

  static let chromiumBrowsers: Set<String> = PrivateWindows.chromiumBundleIDs
  static let browsers: Set<String> = PrivateWindows.urlCapableBundleIDs

  func start() {
    let workspace = NSWorkspace.shared.notificationCenter
    let markers: [(NSNotification.Name, MarkerKind)] = [
      (NSWorkspace.willSleepNotification, .sleep), (NSWorkspace.didWakeNotification, .wake),
      (NSWorkspace.screensDidSleepNotification, .sleep), (NSWorkspace.screensDidWakeNotification, .wake),
      (NSWorkspace.sessionDidResignActiveNotification, .screenLocked),
      (NSWorkspace.sessionDidBecomeActiveNotification, .screenUnlocked),
    ]
    for (name, kind) in markers {
      tokens.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.onMarker?(kind) }
      })
    }
    let distributed = DistributedNotificationCenter.default()
    for (name, kind) in [("com.apple.screenIsLocked", MarkerKind.screenLocked), ("com.apple.screenIsUnlocked", .screenUnlocked)] {
      tokens.append(distributed.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.onMarker?(kind) }
      })
    }
    tokens.append(workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
      [weak self] _ in MainActor.assumeIsolated { self?.frontmostAppChanged() }
    })
    for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
      tokens.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
        let terminatedPID =
          name == NSWorkspace.didTerminateApplicationNotification
          ? (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
          : nil
        MainActor.assumeIsolated {
          if let terminatedPID { self?.manualAXEnabledPIDs.remove(terminatedPID) }
          self?.onApplicationsChanged?()
        }
      })
    }
    frontmostAppChanged()
  }

  /// Reads the context now. Cheap: tens of microseconds once the page element is cached. While system interface
  /// is in front (Control Center, Notification Center, Stage Manager, the Dock, an auth prompt) the context stays
  /// the app it covers.
  func readContext() -> ForegroundContext {
    guard let app = NSWorkspace.shared.frontmostApplication else { return ForegroundContext() }
    if Self.isSystemUI(app) { return current.bundleID == nil ? ForegroundContext(bundleID: app.bundleIdentifier, appName: app.localizedName) : current }
    let pid = app.processIdentifier
    let bundleID = app.bundleIdentifier
    var context = ForegroundContext(bundleID: bundleID, appName: app.localizedName ?? bundleID)
    if AXIsProcessTrusted() {
      let element = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(element, 0.25)
      if let bundleID, Self.chromiumBrowsers.contains(bundleID) {
        ensureChromiumAccessibility(pid: pid, appElement: element)
      }
      if let window = Self.element(element, kAXFocusedWindowAttribute) {
        context.windowTitle = Self.string(window, kAXTitleAttribute)
        if let bundleID, Self.browsers.contains(bundleID),
          let url = pageURL(app: element, window: window, title: context.windowTitle)
        {
          context.urlHost = url.host()
          context.urlPath = url.path().isEmpty ? nil : url.path()
        }
      }
    }
    if context.windowTitle == nil { context.windowTitle = Self.windowListTitle(pid: pid) }
    return context
  }

  /// What a display other than the focused one shows: the app, title and page of its frontmost normal window (the
  /// one whose centre is on it). Apps left out of capture and private windows are passed over, since they are cut
  /// out of that display's frame. Empty when only the desktop shows.
  func context(
    onDisplay displayID: CGDirectDisplayID, excludedBundleIDs: Set<String>, privateScan: PrivateWindowScanner.Scan
  ) -> ForegroundContext {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]]
    else { return ForegroundContext() }
    let displayBounds = CGDisplayBounds(displayID)
    let ownPID = ProcessInfo.processInfo.processIdentifier
    let excluded = Set(excludedBundleIDs.map { $0.lowercased() })
    for info in windows {
      guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != ownPID,
        (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
        ((info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1) >= 0.1,
        let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
        let bounds = CGRect(dictionaryRepresentation: boundsDict), bounds.width >= 50, bounds.height >= 50,
        displayBounds.contains(CGPoint(x: bounds.midX, y: bounds.midY)),
        let app = NSRunningApplication(processIdentifier: pid), !Self.isSystemUI(app)
      else { continue }
      let bundleID = app.bundleIdentifier
      let windowName = info[kCGWindowName as String] as? String
      if excluded.contains(bundleID?.lowercased() ?? "") || privateScan.contains(pid: pid, frame: bounds)
        || PrivateWindows.isPrivate(bundleID: bundleID, title: nil, windowName: windowName)
      {
        continue
      }
      var context = ForegroundContext(bundleID: bundleID, appName: app.localizedName ?? bundleID, windowTitle: windowName)
      if AXIsProcessTrusted() {
        if let bundleID, Self.chromiumBrowsers.contains(bundleID) {
          ensureChromiumAccessibility(pid: pid)
        }
        if let window = Self.axWindow(pid: pid, matching: bounds) {
          if let title = Self.string(window, kAXTitleAttribute), !title.isEmpty { context.windowTitle = title }
          if PrivateWindows.isPrivate(bundleID: bundleID, title: context.windowTitle, windowName: windowName) { continue }
          if let bundleID, Self.browsers.contains(bundleID),
            let url = pageURL(display: displayID, window: window, title: context.windowTitle)
          {
            context.urlHost = url.host()
            context.urlPath = url.path().isEmpty ? nil : url.path()
          }
        } else {
          displayWebAreas[displayID] = nil
        }
      } else {
        displayWebAreas[displayID] = nil
      }
      return context
    }
    displayWebAreas[displayID] = nil
    return ForegroundContext()
  }

  /// The app's Accessibility window at `bounds` (global, top-left origin), which the window list cannot name.
  static func axWindow(pid: pid_t, matching bounds: CGRect) -> AXUIElement? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
      let windows = value as? [AXUIElement]
    else { return nil }
    return windows.first { window in
      var position = CGPoint.zero
      var size = CGSize.zero
      var positionValue: CFTypeRef?
      var sizeValue: CFTypeRef?
      guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
        AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success,
        let positionValue, let sizeValue,
        CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID(),
        AXValueGetValue(positionValue as! AXValue, .cgPoint, &position),
        AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
      else { return false }
      return abs(position.x - bounds.minX) <= 2 && abs(position.y - bounds.minY) <= 2
        && abs(size.width - bounds.width) <= 2 && abs(size.height - bounds.height) <= 2
    }
  }

  /// `pageURL` for a window that is not focused: its own web area, cached per display while its title holds.
  private func pageURL(display: CGDirectDisplayID, window: AXUIElement, title: String?) -> URL? {
    if let cached = displayWebAreas[display], CFEqual(cached.window, window), cached.title == title,
      let url = Self.url(cached.area)
    {
      return url
    }
    var budget = 3000
    guard let area = Self.findWebArea(window, depth: 0, budget: &budget) else {
      displayWebAreas[display] = nil
      return nil
    }
    displayWebAreas[display] = (window, title, area)
    return Self.url(area)
  }

  /// Interface the system draws over the app in front, which is never the context (`CaptureGate.systemUIBundleIDs`).
  static func isSystemUI(_ app: NSRunningApplication) -> Bool {
    CaptureGate.systemUIBundleIDs.contains(app.bundleIdentifier ?? "")
  }

  private func frontmostAppChanged() {
    guard let app = NSWorkspace.shared.frontmostApplication, !Self.isSystemUI(app) else { return }
    attachObserver(to: app)
    publish()
  }

  /// A new app or site is a switch (the capture filter may need new windows); any change of the context key is a
  /// view change.
  private func publish() {
    let context = readContext()
    // A browser page that is still loading has no URL yet; its site is unknown, not a new one.
    if let bundleID = context.bundleID, Self.browsers.contains(bundleID), context.urlHost == nil,
      bundleID == current.bundleID
    {
      return
    }
    let switched = context.placeKey != current.placeKey
    let viewChanged = context.key != current.key
    current = context
    if switched { onContextChange?(context) }
    if viewChanged { onViewChange?(context) }
  }

  private func titleEvent() {
    let now = Date()
    if now.timeIntervalSince(lastTitleEvent) >= Self.titleThrottle, pendingTitleRead == nil {
      lastTitleEvent = now
      publish()
      return
    }
    guard pendingTitleRead == nil else { return }
    let delay = max(0.1, Self.titleThrottle - now.timeIntervalSince(lastTitleEvent))
    pendingTitleRead = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.pendingTitleRead = nil
        self.lastTitleEvent = Date()
        self.publish()
      }
    }
  }

  private func ensureChromiumAccessibility(pid: pid_t, appElement: AXUIElement? = nil) {
    guard !manualAXEnabledPIDs.contains(pid) else { return }
    let element = appElement ?? {
      let app = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(app, 0.25)
      return app
    }()
    // Chromium builds its web accessibility tree only for assistive clients that ask for it.
    if AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success {
      if manualAXEnabledPIDs.count >= 64 { manualAXEnabledPIDs.removeAll() }
      manualAXEnabledPIDs.insert(pid)
    }
  }

  private func attachObserver(to app: NSRunningApplication) {
    let pid = app.processIdentifier
    guard pid != observedPID || observer == nil else { return }
    if let observer {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }
    observer = nil
    observedPID = nil
    webArea = nil
    guard AXIsProcessTrusted() else { return }
    let appElement = AXUIElementCreateApplication(pid)
    if let bundleID = app.bundleIdentifier, Self.chromiumBrowsers.contains(bundleID) {
      ensureChromiumAccessibility(pid: pid, appElement: appElement)
    }
    let callback: AXObserverCallback = { _, _, _, refcon in
      guard let refcon else { return }
      let monitor = Unmanaged<ContextMonitor>.fromOpaque(refcon).takeUnretainedValue()
      MainActor.assumeIsolated { monitor.titleEvent() }
    }
    var created: AXObserver?
    guard AXObserverCreate(pid, callback, &created) == .success, let created else { return }
    let refcon = Unmanaged.passUnretained(self).toOpaque()
    for name in [kAXFocusedWindowChangedNotification, kAXTitleChangedNotification, kAXMainWindowChangedNotification] {
      AXObserverAddNotification(created, appElement, name as CFString, refcon)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(created), .defaultMode)
    observer = created
    observedPID = pid
  }

  /// The URL of the page in a browser window, from its AXWebArea. A tab switch keeps the window but replaces the
  /// page, and the old tab's element stays valid and keeps answering with the old URL, so the cache holds only
  /// while the window title is unchanged.
  private func pageURL(app: AXUIElement, window: AXUIElement, title: String?) -> URL? {
    if let cached = webArea, CFEqual(cached.window, window), cached.title == title, let url = Self.url(cached.area) {
      return url
    }
    var budget = 3000
    guard let area = Self.focusedWebArea(app) ?? Self.findWebArea(window, depth: 0, budget: &budget) else {
      return nil
    }
    webArea = (window, title, area)
    return Self.url(area)
  }

  /// The web area that contains the focused element: the page the person is looking at.
  static func focusedWebArea(_ app: AXUIElement) -> AXUIElement? {
    var current = element(app, kAXFocusedUIElementAttribute)
    var steps = 0
    while let node = current, steps < 40 {
      if string(node, kAXRoleAttribute) == "AXWebArea" { return node }
      current = element(node, kAXParentAttribute)
      steps += 1
    }
    return nil
  }

  static func findWebArea(_ element: AXUIElement, depth: Int, budget: inout Int) -> AXUIElement? {
    budget -= 1
    if budget < 0 || depth > 14 { return nil }
    if string(element, kAXRoleAttribute) == "AXWebArea" { return element }
    var children: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children) == .success,
      let list = children as? [AXUIElement]
    else { return nil }
    for child in list {
      if let found = findWebArea(child, depth: depth + 1, budget: &budget) { return found }
    }
    return nil
  }

  static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
      CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return (value as! AXUIElement)
  }

  static func string(_ element: AXUIElement, _ attribute: String) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value as? String
  }

  static func url(_ element: AXUIElement) -> URL? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, "AXURL" as CFString, &value) == .success, let value else { return nil }
    if let url = value as? URL { return url }
    if let text = value as? String { return URL(string: text) }
    return nil
  }

  static func windowListTitle(pid: pid_t) -> String? {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]]
    else { return nil }
    return windows.first {
      ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
        && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0
    }?[kCGWindowName as String] as? String
  }
}
