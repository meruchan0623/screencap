import Foundation

/// Electron apps (Slack, Discord, Notion, Claude…) build their accessibility tree only when assistive technology
/// asks for it, so without help their windows give `AXTextReader` no text at all. Setting the app's
/// `AXManualAccessibility` attribute (Electron's own switch) turns the tree on for that process. The alternative,
/// `AXEnhancedUserInterface`, is never set: it is VoiceOver's switch, and apps that see it turn off window
/// animations and resize windows in steps.
///
/// Browsers are never asked: Chrome and its kin would build the tree for every tab, which slows them. Neither are
/// editors built on VS Code, which take the tree being on to mean a screen reader is running and switch their editor
/// into screen-reader mode.
public enum ElectronAccessibility {
  public static let attribute = "AXManualAccessibility"

  /// Editors built on VS Code, besides those found by their bundle's layout (`isVSCodeFamily`).
  static let vsCodeFamily: Set<String> = [
    "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium", "com.visualstudio.code.oss",
    "com.todesktop.230313mzl4w4u92",  // Cursor
    "com.exafunction.windsurf", "com.trae.app", "dev.kiro.desktop", "com.google.antigravity",
  ]

  /// Whether the app at `bundleURL` should be asked to build its tree: an Electron app that is neither a browser
  /// nor a VS Code editor.
  public static func shouldEnable(bundleID: String?, bundleURL: URL?) -> Bool {
    guard let bundleURL else { return false }
    if let bundleID, PrivateWindows.browsers[bundleID] != nil || vsCodeFamily.contains(bundleID) { return false }
    return isElectron(bundleURL: bundleURL) && !isVSCodeFamily(bundleURL: bundleURL)
  }

  /// Whether the bundle ships Electron's framework.
  public static func isElectron(bundleURL: URL) -> Bool {
    directoryExists(bundleURL.appendingPathComponent("Contents/Frameworks/Electron Framework.framework"))
  }

  /// Whether the bundle holds VS Code's workbench, as every fork of it does.
  static func isVSCodeFamily(bundleURL: URL) -> Bool {
    directoryExists(bundleURL.appendingPathComponent("Contents/Resources/app/out/vs/workbench"))
  }

  static func directoryExists(_ url: URL) -> Bool {
    var isDirectory: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
  }

  /// What became of asking a process.
  public enum Outcome: Sendable {
    /// The app took the attribute.
    case enabled
    /// The app answered but does not have it (not Electron after all, or too old an Electron).
    case refused
    /// The app did not answer in time; it is asked again at a later capture, up to `Ledger.attempts` times.
    case noAnswer
  }

  /// Which processes were asked, so each is asked once, and whether each is Electron, so its bundle is looked at
  /// once. Keyed by process id and bundle id, so a process id the system reuses for another app starts afresh.
  public final class Ledger: @unchecked Sendable {
    struct Entry {
      var bundleID: String?
      var eligible: Bool
      var tries = 0
      var settled = false
    }

    private let lock = NSLock()
    private var entries: [Int32: Entry] = [:]
    public let attempts: Int
    /// Entries kept; past this the ledger starts over, which costs each running app one more ask.
    let capacity: Int

    public init(attempts: Int = 3, capacity: Int = 256) {
      self.attempts = attempts
      self.capacity = capacity
    }

    /// Whether to set the attribute on `pid` now. `eligible` (`shouldEnable`) is called only the first time a
    /// process is seen.
    public func shouldAsk(pid: Int32, bundleID: String?, eligible: () -> Bool) -> Bool {
      lock.withLock {
        if let entry = entries[pid], entry.bundleID == bundleID {
          return entry.eligible && !entry.settled && entry.tries < attempts
        }
        if entries.count >= capacity { entries.removeAll() }
        let entry = Entry(bundleID: bundleID, eligible: eligible())
        entries[pid] = entry
        return entry.eligible
      }
    }

    public func record(pid: Int32, _ outcome: Outcome) {
      lock.withLock {
        guard var entry = entries[pid] else { return }
        entry.tries += 1
        if outcome != .noAnswer { entry.settled = true }
        entries[pid] = entry
      }
    }
  }
}
