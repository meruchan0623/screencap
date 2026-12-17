import Foundation

/// What each tier allows an hour call to read and write (plan §9.1). Tiers change quotas only, never how an hour is
/// cut, so a deeper rewrite of an hour keeps its leaves.
public enum TierQuota {
  /// Array caps of one hour call.
  public struct ArrayCaps: Sendable, Hashable {
    public var hourThreads: Int
    public var outcomes: Int
    public var open: Int
    public var leafThreads: Int
    public var artifacts: Int
    public var people: Int
  }

  /// New screen text an hour may send, in estimated tokens.
  public static func newTextTokens(_ tier: DigestTier) -> Int {
    switch tier {
    case .local: 0
    case .lean: 1_500
    case .standard: 8_000
    case .detailed: 16_000
    }
  }

  /// A line stays when fewer than this share of its words were seen before.
  public static func noveltyThreshold(_ tier: DigestTier) -> Double {
    tier == .detailed ? 0.7 : 0.5
  }

  /// The share of the new-text budget kept for how the two longest segments ended.
  public static func endStateReserve(_ tier: DigestTier) -> Double {
    switch tier {
    case .local: 0
    case .lean: 0.6
    case .standard, .detailed: 0.2
    }
  }

  /// The visible output an hour call may write, in tokens.
  public static func visibleOutputCap(_ tier: DigestTier) -> Int {
    switch tier {
    case .local: 0
    case .lean: 1_200
    case .standard: 4_000
    case .detailed: 7_000
    }
  }

  /// Header, roster, activity and segment lines: trimmed past this (segments first, then activities).
  public static func metadataTokens(_ tier: DigestTier) -> Int {
    switch tier {
    case .local: 0
    case .lean: 1_200
    case .standard: 2_000
    case .detailed: 3_000
    }
  }

  public static func arrayCaps(_ tier: DigestTier) -> ArrayCaps {
    switch tier {
    case .local: ArrayCaps(hourThreads: 0, outcomes: 0, open: 0, leafThreads: 0, artifacts: 0, people: 0)
    case .lean: ArrayCaps(hourThreads: 2, outcomes: 2, open: 1, leafThreads: 0, artifacts: 0, people: 0)
    case .standard: ArrayCaps(hourThreads: 4, outcomes: 4, open: 2, leafThreads: 2, artifacts: 5, people: 3)
    case .detailed: ArrayCaps(hourThreads: 6, outcomes: 6, open: 3, leafThreads: 3, artifacts: 8, people: 5)
    }
  }

  /// Room for reasoning a service will not turn off, added to `max_tokens` on top of the visible budget.
  public static let reasoningHeadroom = 1_024
  /// Output tokens kept per rewritten activity caption (plan §15).
  public static let tokensPerRewrite = 40
  /// Display width per output token, conservatively for Chinese (plan §8).
  static let widthPerToken = 2.4
  /// Fields are seldom all full; the sum of limits may exceed the budget by this factor's inverse.
  static let fillFactor = 1.2

  /// The hour call's limits: 35% of the visible budget for `hour`, 65% shared by the leaves, after taking 40 tokens
  /// per rewritten activity. Every field is its base width times one factor per part, chosen so that the sum of
  /// limits × 1.2 ÷ 2.4 fits the part's tokens; never scaled up.
  public static func limits(_ tier: DigestTier, leafCount: Int, rewriteCount: Int) -> OutputLimits {
    let caps = arrayCaps(tier)
    let visible = visibleOutputCap(tier)
    let budget = max(Double(visible - tokensPerRewrite * rewriteCount), Double(visible) * 0.4)
    let hourTokens = budget * 0.35
    let leafTokens = budget * 0.65 / Double(max(leafCount, 1))
    let lean = tier == .lean

    let hourBase = 80 + 400 + caps.hourThreads * (60 + 300 + 200) + caps.outcomes * 200 + caps.open * 200
    let leafSummaryBase = lean ? 120 : 240
    let leafBase = 60 + leafSummaryBase + caps.leafThreads * (200 + 160) + caps.artifacts * 80 + caps.people * 40
    let hourScale = min(1, hourTokens * widthPerToken / (Double(hourBase) * fillFactor))
    let leafScale = min(1, leafTokens * widthPerToken / (Double(leafBase) * fillFactor))
    func scaled(_ base: Int, _ scale: Double, floor: Int) -> Int { max(floor, Int((Double(base) * scale).rounded(.down))) }

    return OutputLimits(
      hourTitle: scaled(80, hourScale, floor: 24), hourSummary: scaled(400, hourScale, floor: 80),
      hourThreads: caps.hourThreads, threadLabel: scaled(60, hourScale, floor: 16), threadDid: scaled(300, hourScale, floor: 40),
      threadLeftOff: scaled(200, hourScale, floor: 30), outcomes: caps.outcomes, outcomeText: scaled(200, hourScale, floor: 30),
      open: caps.open, openText: scaled(200, hourScale, floor: 30),
      leafTitle: scaled(60, leafScale, floor: 16), leafSummary: scaled(leafSummaryBase, leafScale, floor: 40),
      leafThreads: caps.leafThreads, leafDid: scaled(200, leafScale, floor: 30), leafLeftOff: scaled(160, leafScale, floor: 24),
      artifacts: caps.artifacts, artifactName: scaled(80, leafScale, floor: 24), people: caps.people,
      personName: scaled(40, leafScale, floor: 12),
      visibleTokens: visible, maxOutputTokens: visible + reasoningHeadroom)
  }

  /// The day call's limits (plan §8): fixed, the day's input is small.
  public static let dayVisibleTokens = 2_000
  public static func dayLimits() -> OutputLimits {
    OutputLimits(visibleTokens: dayVisibleTokens, maxOutputTokens: dayVisibleTokens + reasoningHeadroom)
  }
}
