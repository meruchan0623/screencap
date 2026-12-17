import Foundation

/// Whether a capture may happen now, and if not, which hard-boundary marker explains the gap.
public enum CaptureGate {
  public struct State: Sendable {
    public var isPaused = false
    /// Screen locked, asleep, or another user's session.
    public var isScreenUnavailable = false
    public var secondsSinceInput: Double = 0
    public var isSecureInputOn = false
    public var hasScreenRecordingPermission = true
    public var context = ForegroundContext()
    public var excludedBundleIDs: Set<String> = []
    /// The focused window is a private browser window (`PrivateWindows`, read by the capture engine's scanner).
    public var isFocusedWindowPrivate = false
    /// A Touch ID, password or keychain prompt is on screen (`isAuthAgent`), which turns on no secure input.
    public var isAuthDialogShown = false
    /// Sites never captured, with their subdomains (`Settings.excludedDomains`).
    public var excludedDomains: [String] = []

    public init() {}
  }

  public enum Verdict: Equatable, Sendable {
    case capture
    case blocked(MarkerKind)
  }

  /// Why a capture was refused, finer than the marker it leaves: the privacy reasons are counted per day
  /// (`AppDatabase.countBlockedCapture`) so people and agents can tell a quiet hour from a kept-out one.
  public enum BlockReason: String, Sendable, CaseIterable, Codable {
    case paused
    case excludedApp = "excluded_app"
    case excludedSite = "excluded_site"
    case passwordPage = "password_page"
    case privateWindow = "private_window"
    case secureInput = "secure_input"
    case authDialog = "auth_dialog"
    case screenUnavailable = "screen_unavailable"
    case permissionLost = "permission_lost"
    case idle

    /// Reasons worth counting: the person or Screencap kept a moment out on purpose. Idle, locked and a lost
    /// permission are absence, which markers already record.
    public var isCounted: Bool {
      switch self {
      case .screenUnavailable, .permissionLost, .idle: false
      default: true
      }
    }

    public var marker: MarkerKind {
      switch self {
      case .paused: .paused
      case .excludedApp, .excludedSite, .passwordPage, .privateWindow: .excluded
      // An auth prompt is a password field the system draws: like secure input, it says nothing about the activity.
      case .secureInput, .authDialog: .secureInput
      case .screenUnavailable: .screenLocked
      case .permissionLost: .permissionLost
      case .idle: .idle
      }
    }
  }

  /// No input for five minutes is idle.
  public static let idleAfter: Double = 300

  public static func evaluate(_ state: State) -> Verdict {
    reason(state).map { .blocked($0.marker) } ?? .capture
  }

  /// Why `state` refuses a capture, or nil when it allows one.
  public static func reason(_ state: State) -> BlockReason? {
    if state.isPaused { return .paused }
    if state.isScreenUnavailable { return .screenUnavailable }
    if !state.hasScreenRecordingPermission { return .permissionLost }
    if state.secondsSinceInput >= idleAfter { return .idle }
    if state.isAuthDialogShown || isAuthAgent(bundleID: state.context.bundleID) { return .authDialog }
    if state.isSecureInputOn { return .secureInput }
    let excluded = Set(state.excludedBundleIDs.map { $0.lowercased() })
    if let bundleID = state.context.bundleID?.lowercased(), excluded.contains(bundleID) { return .excludedApp }
    if state.isFocusedWindowPrivate || PrivateWindows.isPrivate(bundleID: state.context.bundleID, title: state.context.windowTitle) {
      return .privateWindow
    }
    if isPasswordPage(host: state.context.urlHost, path: state.context.urlPath) { return .passwordPage }
    if isExcludedSite(host: state.context.urlHost, domains: state.excludedDomains) { return .excludedSite }
    return nil
  }

  // MARK: Sites

  /// Whether `host` is one of `domains` or under one: `example.com` covers `mail.example.com`, not `badexample.com`.
  public static func isExcludedSite(host: String?, domains: [String]) -> Bool {
    guard var host = host?.lowercased(), !host.isEmpty, !domains.isEmpty else { return false }
    if host.hasSuffix(".") { host.removeLast() }
    return domains.contains { domain in
      guard let domain = normalizedDomain(domain) else { return false }
      return host == domain || host.hasSuffix("." + domain)
    }
  }

  /// A site as people type or paste it (`https://www.Example.com/path`, `*.example.com`, `example.com:8443`) reduced
  /// to the domain matched: lower case, without scheme, path, port, a leading `www.` or wildcard. Nil when nothing
  /// like a host is left.
  public static func normalizedDomain(_ input: String) -> String? {
    var text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let scheme = text.range(of: "://") { text = String(text[scheme.upperBound...]) }
    if let end = text.firstIndex(where: { "/?#".contains($0) }) { text = String(text[..<end]) }
    if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
    if let colon = text.lastIndex(of: ":"), text[text.index(after: colon)...].allSatisfy(\.isNumber) { text = String(text[..<colon]) }
    while text.hasPrefix("*.") || text.hasPrefix(".") { text.removeFirst(text.hasPrefix("*.") ? 2 : 1) }
    while text.hasSuffix(".") { text.removeLast() }
    if text.hasPrefix("www."), text.dropFirst(4).contains(".") { text.removeFirst(4) }
    guard !text.isEmpty, !text.contains(where: { $0.isWhitespace || "*/\\".contains($0) }) else { return nil }
    return text
  }

  // MARK: System prompts

  /// The system's Touch ID and password prompts: LocalAuthentication's agent (`coreautha`), the authorization and
  /// keychain prompts (`SecurityAgent`), and network sign-in sheets. None of them turns on secure input.
  public static let authAgentBundleIDs: Set<String> = [
    "com.apple.LocalAuthentication.UIAgent", "com.apple.SecurityAgent", "com.apple.NetAuthAgent",
  ]
  /// The same agents by process name, for windows whose owner has no bundle (the window list names them so).
  public static let authAgentProcessNames: Set<String> = ["coreautha", "SecurityAgent", "NetAuthAgent"]

  public static func isAuthAgent(bundleID: String?, processName: String? = nil) -> Bool {
    if let bundleID, authAgentBundleIDs.contains(bundleID) { return true }
    if let processName, authAgentProcessNames.contains(processName) { return true }
    return false
  }

  /// System interface that is never "the app in front" for context: Control Center, Notification Center, Stage
  /// Manager, the Dock and Spotlight draw over whatever the person is working in, and the auth prompts block capture.
  public static let systemUIBundleIDs: Set<String> = authAgentBundleIDs.union([
    "com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.WindowManager", "com.apple.dock",
    "com.apple.Spotlight", "com.apple.systemuiserver",
  ])

  /// Password managers' web vaults and the browsers' own password pages, where "show password" turns on no secure
  /// input.
  static let passwordHosts: Set<String> = [
    "vault.bitwarden.com", "vault.bitwarden.eu", "my.1password.com", "my.1password.eu", "my.1password.ca",
    "start.1password.com", "passwords.google.com", "app.dashlane.com", "pass.proton.me", "app.nordpass.com",
    "keepersecurity.com", "keepersecurity.eu", "lastpass.com", "lastpass.eu",
    // chrome://password-manager in Chrome, Arc, Brave and Dia; edge://wallet in Edge.
    "password-manager", "wallet",
  ]

  public static func isPasswordPage(host: String?, path: String?) -> Bool {
    guard let host = host?.lowercased() else { return false }
    if host == "lastpass.com" || host == "lastpass.eu" { return (path ?? "").lowercased().hasPrefix("/vault") }
    if passwordHosts.contains(host) { return true }
    // chrome://settings/passwords in older Chromium builds; about:logins in Firefox.
    return (host == "settings" && (path ?? "").lowercased().hasPrefix("/passwords")) || host == "logins"
  }
}
