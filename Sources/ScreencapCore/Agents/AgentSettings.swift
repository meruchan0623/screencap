import Foundation

/// What AI agents may read through `Screencap mcp`. Every switch is off until the person turns it on in Settings.
public struct AgentSettings: Sendable, Equatable, Codable {
  /// Agents may search the history and read days, threads and activities.
  public var isEnabled = false
  /// Agents may also see screenshots. Only counts while `isEnabled` is on.
  public var includesScreenshots = false
  /// Agents may pause and resume capture (the `pause` and `resume` tools). Only counts while `isEnabled` is on.
  public var allowsCaptureControl = false

  public init(isEnabled: Bool = false, includesScreenshots: Bool = false, allowsCaptureControl: Bool = false) {
    self.isEnabled = isEnabled
    self.includesScreenshots = includesScreenshots
    self.allowsCaptureControl = allowsCaptureControl
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
    includesScreenshots = try c.decodeIfPresent(Bool.self, forKey: .includesScreenshots) ?? false
    allowsCaptureControl = try c.decodeIfPresent(Bool.self, forKey: .allowsCaptureControl) ?? false
  }
}
