import Foundation

/// A pause of capture that any process can set and read: a moment in the app's defaults domain, the same domain its
/// settings live in, so `Screencap mcp` (a separate process) can pause the app and both can tell whether it is paused.
///
/// `capturePausedUntil` holds seconds since 1970; a value in the past, or none, means not paused. `capturePausedBy`
/// says who asked ("menu", or "agent: <client>"), for the menu and the `status` tool. The app's capture loop reads
/// `isPaused(at:)` before each capture; a pause it sets itself is written here too, so every reader sees one state.
public struct CapturePauseStore: @unchecked Sendable {
  public static let untilKey = "capturePausedUntil"
  public static let byKey = "capturePausedBy"
  /// The longest pause an agent may ask for: it ends on its own within a day, whatever the agent does next.
  public static let longestAgentPause: Double = 24 * 3600

  let defaults: UserDefaults

  /// Inside the app bundle the standard domain is the bundle identifier, `com.screencaping.app`, as for `SettingsStore`.
  public init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
  }

  public struct State: Sendable, Equatable {
    public var until: Double
    public var by: String?
  }

  /// The pause in force at `now`, if any.
  public func current(at now: Double = Date().timeIntervalSince1970) -> State? {
    guard let until = defaults.object(forKey: Self.untilKey) as? Double, until > now else { return nil }
    return State(until: until, by: defaults.string(forKey: Self.byKey))
  }

  public func isPaused(at now: Double = Date().timeIntervalSince1970) -> Bool { current(at: now) != nil }

  public func pause(until: Double, by: String) {
    defaults.set(until, forKey: Self.untilKey)
    defaults.set(by, forKey: Self.byKey)
  }

  public func resume() {
    defaults.removeObject(forKey: Self.untilKey)
    defaults.removeObject(forKey: Self.byKey)
  }
}
