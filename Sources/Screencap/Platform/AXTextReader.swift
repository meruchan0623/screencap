import AppKit
import ApplicationServices
import Carbon
import ScreencapCore

/// Reads the text of the frontmost app's focused window through Accessibility as a capture is taken, within a small
/// budget: at most `Limits.seconds` (150 ms) and `Limits.nodes` (2,000) elements, each request bounded by a short
/// messaging timeout, so a busy or hung app costs one timeout, not a stalled capture. It runs on its own queue,
/// never the main thread, and only with the Accessibility permission the app already asks for (`ContextMonitor`).
///
/// What is read is pruned as it is fetched (`AXText`): chrome and password fields are never asked for their text,
/// subtrees outside the window's visible part are not walked, and a long text area (a terminal's scrollback) gives
/// only its visible range.
///
/// An Electron app is first asked, once per process, to build its accessibility tree (`ElectronAccessibility`);
/// it does so in the background, so its text shows from the next captures on.
enum AXTextReader {
  struct Limits: Sendable {
    var seconds = 0.15
    var nodes = 2000
    /// Per request; Accessibility's default is six seconds.
    var messagingTimeout: Float = 0.08
    /// Children asked for per element: a list of thousands of rows shows a few dozen.
    var childrenPerElement = 400
    var depth = 64
    /// A text area longer than this gives only its visible range.
    var longText = 4000
  }

  private static let queue = DispatchQueue(label: "com.screencaping.ax-text", qos: .utility)
  /// A read still running on the queue; the next capture goes without rather than queue behind it.
  private static let busy = Flag()
  /// Electron processes already asked to build their tree.
  static let electron = ElectronAccessibility.Ledger()

  /// The focused window's text, read off the caller's thread. Nil without the permission, for Screencap's own
  /// windows (their requests would wait on the main thread), for system interface, and when the read is not back
  /// within `seconds` plus a margin: a capture never waits on an app that stopped answering.
  static func read(pid: pid_t, bundleID: String?, limits: Limits = Limits()) async -> AXCapture? {
    guard pid != getpid(), !CaptureGate.systemUIBundleIDs.contains(bundleID ?? ""), AXIsProcessTrusted() else { return nil }
    guard busy.claim() else { return nil }
    let answer = Once()
    let read = await withCheckedContinuation { (continuation: CheckedContinuation<AXCapture?, Never>) in
      answer.set(continuation)
      queue.async {
        let result = readNow(pid: pid, bundleID: bundleID, limits: limits)
        busy.release()
        answer.resume(result)
      }
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + limits.seconds + 0.35) { answer.resume(nil) }
    }
    // A password field that took focus while the window was read: its neighbours may show what was typed.
    return IsSecureEventInputEnabled() ? nil : read
  }

  /// Resumes a continuation once, from whichever of the read and its deadline comes first.
  private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<AXCapture?, Never>?

    func set(_ continuation: CheckedContinuation<AXCapture?, Never>) { lock.withLock { self.continuation = continuation } }

    func resume(_ value: AXCapture?) {
      let pending = lock.withLock { () -> CheckedContinuation<AXCapture?, Never>? in
        defer { continuation = nil }
        return continuation
      }
      pending?.resume(returning: value)
    }
  }

  private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false

    func claim() -> Bool {
      lock.withLock {
        if isSet { return false }
        isSet = true
        return true
      }
    }
    func release() { lock.withLock { isSet = false } }
  }

  static func readNow(pid: pid_t, bundleID: String?, limits: Limits) -> AXCapture? {
    let start = DispatchTime.now().uptimeNanoseconds
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, limits.messagingTimeout)
    enableElectronAccessibility(app, pid: pid, bundleID: bundleID)
    guard let window = element(app, kAXFocusedWindowAttribute) ?? element(app, kAXMainWindowAttribute) else { return nil }
    // The gate checked the window a moment ago; a private window that came forward since is not read.
    AXUIElementSetMessagingTimeout(window, limits.messagingTimeout)
    if PrivateWindows.isPrivate(
      bundleID: bundleID, title: string(window, kAXTitleAttribute), identifier: string(window, kAXIdentifierAttribute))
    {
      return nil
    }
    var walker = Walker(limits: limits, deadline: start + UInt64(limits.seconds * 1_000_000_000))
    let frame = walker.frame(of: window)
    let visible = frame.map { Self.onScreen($0) } ?? nil
    walker.visible = visible
    let root = walker.node(window, depth: 0)
    let lines = AXText.lines(from: root, visible: visible)
    let milliseconds = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    return AXCapture(lines: lines, nodes: walker.visited, milliseconds: milliseconds, isTruncated: walker.truncated)
  }

  /// Asks an Electron app to build its accessibility tree, once per process: one request, bounded by the messaging
  /// timeout and counted in the read's budget. Other apps cost a look at their bundle the first time they are read.
  static func enableElectronAccessibility(_ app: AXUIElement, pid: pid_t, bundleID: String?) {
    let ask = electron.shouldAsk(pid: pid, bundleID: bundleID) {
      ElectronAccessibility.shouldEnable(bundleID: bundleID, bundleURL: NSRunningApplication(processIdentifier: pid)?.bundleURL)
    }
    guard ask else { return }
    let result = AXUIElementSetAttributeValue(app, ElectronAccessibility.attribute as CFString, kCFBooleanTrue)
    switch result {
    case .success: electron.record(pid: pid, .enabled)
    case .cannotComplete: electron.record(pid: pid, .noAnswer)
    default: electron.record(pid: pid, .refused)
    }
  }

  /// The part of `rect` on any display, in the same global top-left coordinates Accessibility uses.
  static func onScreen(_ rect: CGRect) -> CGRect? {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return rect }
    var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return rect }
    let visible = displays.prefix(Int(count)).map { CGDisplayBounds($0).intersection(rect) }.filter { !$0.isNull && !$0.isEmpty }
    guard let first = visible.first else { return nil }
    return visible.dropFirst().reduce(first) { $0.union($1) }
  }

  /// One walk of a window's tree within the budget.
  struct Walker {
    let limits: Limits
    let deadline: UInt64
    var visible: CGRect?
    var visited = 0
    var truncated = false

    init(limits: Limits, deadline: UInt64) {
      self.limits = limits
      self.deadline = deadline
    }

    var isOutOfBudget: Bool { visited >= limits.nodes || DispatchTime.now().uptimeNanoseconds >= deadline }

    static let attributes = [
      kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPositionAttribute,
      kAXSizeAttribute,
    ]

    mutating func node(_ element: AXUIElement, depth: Int) -> AXNode {
      visited += 1
      AXUIElementSetMessagingTimeout(element, limits.messagingTimeout)
      var values: CFArray?
      guard AXUIElementCopyMultipleAttributeValues(element, Self.attributes as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
        let list = values as? [AnyObject], list.count == 6
      else { return AXNode(role: "AXUnknown") }
      let role = list[0] as? String ?? "AXUnknown"
      let subrole = list[1] as? String
      var node = AXNode(
        role: role, subrole: subrole, title: list[2] as? String, description: list[3] as? String,
        frame: Self.rect(position: list[4], size: list[5]))
      if AXText.isSkipped(role: role, subrole: subrole)
        || AXText.isSecure(role: role, subrole: subrole, title: node.title, description: node.description)
        || AXText.isOffscreen(node.frame, visible: visible)
      {
        return node
      }
      if AXText.readsValue(role: role) { node.value = textValue(element, role: role) }
      guard AXText.readsChildren(role: role) else { return node }
      if depth >= limits.depth {
        truncated = true
        return node
      }
      for child in children(of: element, role: role) {
        if isOutOfBudget {
          truncated = true
          break
        }
        node.children.append(self.node(child, depth: depth + 1))
      }
      return node
    }

    /// The rows a list or table shows, else the first children.
    func children(of element: AXUIElement, role: String) -> [AXUIElement] {
      if ["AXTable", "AXOutline", "AXList", "AXBrowser", "AXGrid"].contains(role) {
        for attribute in [kAXVisibleRowsAttribute, kAXVisibleChildrenAttribute] {
          var value: CFTypeRef?
          if AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let rows = value as? [AXUIElement],
            !rows.isEmpty
          {
            return Array(rows.prefix(limits.childrenPerElement))
          }
        }
      }
      var values: CFArray?
      guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, limits.childrenPerElement, &values) == .success,
        let list = values as? [AXUIElement]
      else { return [] }
      return list
    }

    /// The element's text; for a long text area only the part in view.
    func textValue(_ element: AXUIElement, role: String) -> String? {
      if role == "AXTextArea" {
        var count: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) == .success,
          let length = (count as? NSNumber)?.intValue, length > limits.longText
        {
          return visibleText(element)
        }
      }
      var value: CFTypeRef?
      guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else { return nil }
      if let text = value as? String { return String(text.prefix(AXText.maxCharacters)) }
      if let text = value as? NSAttributedString { return String(text.string.prefix(AXText.maxCharacters)) }
      return nil
    }

    /// The characters a text area shows ("truncated to the visible range").
    func visibleText(_ element: AXUIElement) -> String? {
      var range: CFTypeRef?
      guard AXUIElementCopyAttributeValue(element, kAXVisibleCharacterRangeAttribute as CFString, &range) == .success, let range,
        CFGetTypeID(range) == AXValueGetTypeID()
      else { return nil }
      var visibleRange = CFRange()
      guard AXValueGetValue(range as! AXValue, .cfRange, &visibleRange), visibleRange.length > 0 else { return nil }
      visibleRange.length = min(visibleRange.length, AXText.maxCharacters)
      guard let parameter = AXValueCreate(.cfRange, &visibleRange) else { return nil }
      var text: CFTypeRef?
      guard AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, parameter, &text) == .success
      else { return nil }
      return text as? String
    }

    func frame(of element: AXUIElement) -> CGRect? {
      var position: CFTypeRef?
      var size: CFTypeRef?
      AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position)
      AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size)
      return Self.rect(position: position, size: size)
    }

    static func rect(position: AnyObject?, size: AnyObject?) -> CGRect? {
      guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
      var point = CGPoint.zero
      var extent = CGSize.zero
      guard AXValueGetValue(position as! AXValue, .cgPoint, &point), AXValueGetValue(size as! AXValue, .cgSize, &extent) else { return nil }
      return CGRect(origin: point, size: extent)
    }
  }

  static func string(_ element: AXUIElement, _ attribute: String) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
    return value as? String
  }

  static func element(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success, let value,
      CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return (value as! AXUIElement)
  }
}

/// The system's own password and Touch ID prompts, which draw over the app in front without making it lose focus
/// or turning on secure input.
enum SystemPrompts {
  /// Whether one is on screen now: a window of a running auth agent (`CaptureGate.authAgentBundleIDs`), or one
  /// whose owner the window list names as one. Reading the window list costs about a millisecond.
  static func isAuthPromptShown() -> Bool {
    let agents = Set(
      NSWorkspace.shared.runningApplications
        .filter { CaptureGate.isAuthAgent(bundleID: $0.bundleIdentifier) }
        .map(\.processIdentifier))
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return false }
    return windows.contains { window in
      let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? -1
      let name = window[kCGWindowOwnerName as String] as? String
      guard agents.contains(pid) || CaptureGate.isAuthAgent(bundleID: nil, processName: name) else { return false }
      if let alpha = (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha <= 0 { return false }
      if let bounds = window[kCGWindowBounds as String] as? NSDictionary,
        let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.width < 40 || rect.height < 40
      {
        return false
      }
      return true
    }
  }
}
