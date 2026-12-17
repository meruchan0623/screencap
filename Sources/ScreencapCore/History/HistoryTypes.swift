import Foundation

/// The levels a period digest is written at; leaves live inside the hour row's body.
public enum DigestLevel: String, Codable, Sendable, CaseIterable {
  case hour, day
}

/// One local hour (or, for a day row, one local day) as UTC instants, with the time zone fixed for that day.
public struct HourWindow: Sendable, Hashable, Codable {
  public var start: Double
  public var end: Double
  /// The local day, `YYYY-MM-DD`.
  public var day: String
  public var tzID: String
  /// Seconds east of UTC at `start`.
  public var tzOffset: Int

  public init(start: Double, end: Double, day: String, tzID: String, tzOffset: Int) {
    self.start = start
    self.end = end
    self.day = day
    self.tzID = tzID
    self.tzOffset = tzOffset
  }

  /// The zone the window was cut in; a fixed offset when the identifier is unknown on this Mac.
  public var timeZone: TimeZone {
    TimeZone(identifier: tzID) ?? TimeZone(secondsFromGMT: tzOffset) ?? .gmt
  }
}

/// Everything the planner and the input builder need about one local hour, loaded by the digester from the
/// database. Nothing here is written back; the planner and renderer are pure functions of it.
public struct HourSource: Sendable {
  public var window: HourWindow
  /// Focused captures in `[start, end)`, ordered by `at`. `lines` hold the merged reading order (accessibility text
  /// first, then OCR lines it does not cover), already scrubbed, and are used in the order given: accessibility lines
  /// may carry zero coordinates, so nothing here re-sorts or drops them by position except the notification-banner
  /// filter, which needs a box on the right of the screen.
  public var captures: [CaptureEvidence]
  /// Captures taken because typing paused (`trigger == .typing`).
  public var typingCaptureIDs: Set<String>
  public var markers: [(at: Double, kind: MarkerKind)]
  /// Activities overlapping the hour.
  public var activities: [Activity]
  /// Roster candidates, most relevant first; at most eight are named in the input.
  public var threads: [ActivityThread]
  /// The "before" line: thread names of the previous hour, names only.
  public var previousHourThreadNames: [String]
  /// Extra previous-hour reference hashes, made with `FrozenReferences.key(salt:place:token:)` and this hour's salt
  /// (`PeriodPlanner.salt`). Nil: computed from `previousHourCaptures`.
  public var previousHourTokenHashes: Set<String>?
  public var previousHourCaptures: [CaptureEvidence]
  /// Earlier captures of the same local day, for window chrome: lines of one place seen in three or more earlier hours.
  public var earlierTodayCaptures: [CaptureEvidence]
  /// The exclusions as they are now: settings may have changed since the captures were taken.
  public var excludedBundleIDs: Set<String>
  public var excludedDomains: [String]
  /// The reference sets frozen when the hour was first sealed; reused so that a Forget of an earlier hour never
  /// changes this hour's input.
  public var frozen: FrozenReferences?
  /// The partition stored when the hour was sealed; reused while the hour's capture set is unchanged (plan §6.2).
  public var sealedPlan: HourPlan?
  /// Activities whose caption and title the hour call may rewrite (plan §15): they end in this hour and their
  /// caption is still a local template. Empty when the rewrite is off.
  public var rewritableActivityIDs: Set<Int64>

  public init(
    window: HourWindow, captures: [CaptureEvidence], typingCaptureIDs: Set<String> = [],
    markers: [(at: Double, kind: MarkerKind)] = [], activities: [Activity] = [], threads: [ActivityThread] = [],
    previousHourThreadNames: [String] = [], previousHourTokenHashes: Set<String>? = nil,
    previousHourCaptures: [CaptureEvidence] = [], earlierTodayCaptures: [CaptureEvidence] = [],
    excludedBundleIDs: Set<String> = [], excludedDomains: [String] = [], frozen: FrozenReferences? = nil,
    sealedPlan: HourPlan? = nil, rewritableActivityIDs: Set<Int64> = []
  ) {
    self.window = window
    self.captures = captures
    self.typingCaptureIDs = typingCaptureIDs
    self.markers = markers
    self.activities = activities
    self.threads = threads
    self.previousHourThreadNames = previousHourThreadNames
    self.previousHourTokenHashes = previousHourTokenHashes
    self.previousHourCaptures = previousHourCaptures
    self.earlierTodayCaptures = earlierTodayCaptures
    self.excludedBundleIDs = excludedBundleIDs
    self.excludedDomains = excludedDomains
    self.frozen = frozen
    self.sealedPlan = sealedPlan
    self.rewritableActivityIDs = rewritableActivityIDs
  }
}

/// How an hour is cut: leaves of up to three active slots and the segments inside them. Decided from local capture
/// data only, once, when the hour is sealed.
public struct HourPlan: Codable, Sendable, Hashable {
  public var leaves: [Leaf]
  public var segments: [Segment]
  /// Hash of the hour's capture ids: the plan is reused while it is unchanged.
  public var captureIDsHash: String

  public init(leaves: [Leaf], segments: [Segment], captureIDsHash: String) {
    self.leaves = leaves
    self.segments = segments
    self.captureIDsHash = captureIDsHash
  }
}

public struct Leaf: Codable, Sendable, Hashable {
  /// `l1`, `l2`, … in time order.
  public var id: String
  public var start: Double
  public var end: Double
  public var segmentIDs: [String]

  public init(id: String, start: Double, end: Double, segmentIDs: [String]) {
    self.id = id
    self.start = start
    self.end = end
    self.segmentIDs = segmentIDs
  }
}

/// Adjacent captures of one place (`ForegroundContext.key`) inside one leaf.
public struct Segment: Codable, Sendable, Hashable {
  /// `s1`, `s2`, … in time order across the hour.
  public var id: String
  public var leafID: String
  public var from: Double
  public var to: Double
  public var bundleID: String?
  public var appName: String?
  /// The stable window title (unread counters removed).
  public var title: String
  public var host: String?
  /// Hints only: refreshed from the current activities and never part of the input digest.
  public var activityID: Int64?
  public var threadID: Int64?
  public var typed: Bool
  /// Dwell, capped per capture like `timeByPlace`.
  public var seconds: Double
  /// The captures in the segment, for evidence in agents and for rebuilding text on a rewrite.
  public var captureIDs: [String]

  public init(
    id: String, leafID: String, from: Double, to: Double, bundleID: String?, appName: String?, title: String,
    host: String?, activityID: Int64?, threadID: Int64?, typed: Bool, seconds: Double, captureIDs: [String] = []
  ) {
    self.id = id
    self.leafID = leafID
    self.from = from
    self.to = to
    self.bundleID = bundleID
    self.appName = appName
    self.title = title
    self.host = host
    self.activityID = activityID
    self.threadID = threadID
    self.typed = typed
    self.seconds = seconds
    self.captureIDs = captureIDs
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    leafID = try c.decode(String.self, forKey: .leafID)
    from = try c.decode(Double.self, forKey: .from)
    to = try c.decode(Double.self, forKey: .to)
    bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID)
    appName = try c.decodeIfPresent(String.self, forKey: .appName)
    title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
    host = try c.decodeIfPresent(String.self, forKey: .host)
    activityID = try c.decodeIfPresent(Int64.self, forKey: .activityID)
    threadID = try c.decodeIfPresent(Int64.self, forKey: .threadID)
    typed = try c.decodeIfPresent(Bool.self, forKey: .typed) ?? false
    seconds = try c.decodeIfPresent(Double.self, forKey: .seconds) ?? 0
    captureIDs = try c.decodeIfPresent([String].self, forKey: .captureIDs) ?? []
  }
}

/// The two novelty reference sets, frozen at sealing as salted hashes of local text only (never model output).
/// They only ever remove lines from this hour's input, and hold only the entries that matched this hour's own text,
/// so a Forget of an earlier hour cannot change the input and the stored set stays small.
public struct FrozenReferences: Codable, Sendable, Hashable {
  public var salt: String
  /// `key(salt, place, token)` of words seen in the previous hour at the same place.
  public var previousHour: Set<String>
  /// `key(salt, place, line)` of lines seen at the same place in three or more earlier hours of the day.
  public var chrome: Set<String>

  public init(salt: String, previousHour: Set<String>, chrome: Set<String>) {
    self.salt = salt
    self.previousHour = previousHour
    self.chrome = chrome
  }

  /// Sorted, so the stored facts and the input digest are byte-stable.
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(salt, forKey: .salt)
    try c.encode(previousHour.sorted(), forKey: .previousHour)
    try c.encode(chrome.sorted(), forKey: .chrome)
  }

  /// A reference entry: a 64-bit hash of salt, place and text, in hex.
  public static func key(salt: String, place: String, token: String) -> String {
    HistoryHash.fnv(salt, place, token)
  }
}

/// Facts stored as JSON in `periodDigest.facts`. The top-level `bundleIDs`, `hosts` and `captureIDs` are read by the
/// store's Forget filter, so they list every capture of the hour, active or not.
public struct HourFacts: Codable, Sendable, Hashable {
  public var activeMinutes: Double
  public var awayMinutes: Double
  public var blockedMinutes: Double
  public var bundleIDs: [String]
  public var hosts: [String]
  /// App name → minutes in active slots.
  public var apps: [String: Double]
  public var captureIDs: [String]
  public var activityIDs: [Int64]
  public var threadIDs: [Int64]
  /// `t1` … `t8` → thread id.
  public var roster: [String: Int64]
  /// `a1` … → activity id, every activity overlapping the hour.
  public var activityRefs: [String: Int64]
  /// The activity refs whose caption and title the hour call may rewrite (plan §15).
  public var rewriteRefs: [String]
  /// The share of frames that needed text and have it (OCR done or accessibility text).
  public var textCoverage: Double
  public var plan: HourPlan
  public var frozen: FrozenReferences
  public var lowInfo: Bool

  public init(
    activeMinutes: Double, awayMinutes: Double, blockedMinutes: Double, bundleIDs: [String], hosts: [String],
    apps: [String: Double], captureIDs: [String], activityIDs: [Int64], threadIDs: [Int64], roster: [String: Int64],
    activityRefs: [String: Int64], rewriteRefs: [String] = [], textCoverage: Double, plan: HourPlan,
    frozen: FrozenReferences, lowInfo: Bool
  ) {
    self.activeMinutes = activeMinutes
    self.awayMinutes = awayMinutes
    self.blockedMinutes = blockedMinutes
    self.bundleIDs = bundleIDs
    self.hosts = hosts
    self.apps = apps
    self.captureIDs = captureIDs
    self.activityIDs = activityIDs
    self.threadIDs = threadIDs
    self.roster = roster
    self.activityRefs = activityRefs
    self.rewriteRefs = rewriteRefs
    self.textCoverage = textCoverage
    self.plan = plan
    self.frozen = frozen
    self.lowInfo = lowInfo
  }

  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    activeMinutes = try c.decodeIfPresent(Double.self, forKey: .activeMinutes) ?? 0
    awayMinutes = try c.decodeIfPresent(Double.self, forKey: .awayMinutes) ?? 0
    blockedMinutes = try c.decodeIfPresent(Double.self, forKey: .blockedMinutes) ?? 0
    bundleIDs = try c.decodeIfPresent([String].self, forKey: .bundleIDs) ?? []
    hosts = try c.decodeIfPresent([String].self, forKey: .hosts) ?? []
    apps = try c.decodeIfPresent([String: Double].self, forKey: .apps) ?? [:]
    captureIDs = try c.decodeIfPresent([String].self, forKey: .captureIDs) ?? []
    activityIDs = try c.decodeIfPresent([Int64].self, forKey: .activityIDs) ?? []
    threadIDs = try c.decodeIfPresent([Int64].self, forKey: .threadIDs) ?? []
    roster = try c.decodeIfPresent([String: Int64].self, forKey: .roster) ?? [:]
    activityRefs = try c.decodeIfPresent([String: Int64].self, forKey: .activityRefs) ?? [:]
    rewriteRefs = try c.decodeIfPresent([String].self, forKey: .rewriteRefs) ?? []
    textCoverage = try c.decodeIfPresent(Double.self, forKey: .textCoverage) ?? 1
    plan = try c.decodeIfPresent(HourPlan.self, forKey: .plan) ?? HourPlan(leaves: [], segments: [], captureIDsHash: "")
    frozen = try c.decodeIfPresent(FrozenReferences.self, forKey: .frozen) ?? FrozenReferences(salt: "", previousHour: [], chrome: [])
    lowInfo = try c.decodeIfPresent(Bool.self, forKey: .lowInfo) ?? false
  }

  /// Facts of nothing: the day call's placeholder.
  public static let empty = HourFacts(
    activeMinutes: 0, awayMinutes: 0, blockedMinutes: 0, bundleIDs: [], hosts: [], apps: [:], captureIDs: [],
    activityIDs: [], threadIDs: [], roster: [:], activityRefs: [:], textCoverage: 1,
    plan: HourPlan(leaves: [], segments: [], captureIDsHash: ""), frozen: FrozenReferences(salt: "", previousHour: [], chrome: []),
    lowInfo: false)

  /// The facts as stored: sorted keys, so equal facts are equal strings.
  public func json() -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }

  public static func decode(_ json: String) -> HourFacts? {
    try? JSONDecoder().decode(HourFacts.self, from: Data(json.utf8))
  }
}

/// Facts stored for a day row. The same top-level keys as an hour's, so the store's Forget filter reads both alike.
public struct DayFacts: Codable, Sendable, Hashable {
  public var day: String
  /// Start of every hour the day call read.
  public var hourStarts: [Double]
  /// Hours that were local templates when the day call ran (makes the day `partial`).
  public var localHours: Int
  public var bundleIDs: [String]
  public var hosts: [String]
  public var captureIDs: [String]

  public init(day: String, hourStarts: [Double], localHours: Int, bundleIDs: [String] = [], hosts: [String] = [], captureIDs: [String] = []) {
    self.day = day
    self.hourStarts = hourStarts
    self.localHours = localHours
    self.bundleIDs = bundleIDs
    self.hosts = hosts
    self.captureIDs = captureIDs
  }

  public func json() -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }
}

/// Per-field limits (display width, a CJK character counting 2) and array caps of one call, after the output
/// budget is shared out (plan §8). They are written into the prompt and enforced by the validator alike.
public struct OutputLimits: Codable, Sendable, Hashable {
  public var hourTitle: Int
  public var hourSummary: Int
  public var hourThreads: Int
  public var threadLabel: Int
  public var threadDid: Int
  public var threadLeftOff: Int
  public var outcomes: Int
  public var outcomeText: Int
  public var open: Int
  public var openText: Int
  public var leafTitle: Int
  public var leafSummary: Int
  public var leafThreads: Int
  public var leafDid: Int
  public var leafLeftOff: Int
  public var artifacts: Int
  public var artifactName: Int
  public var people: Int
  public var personName: Int
  /// Day call: headline, summary, threads (arc, outcome), open loops.
  public var dayHeadline: Int
  public var daySummary: Int
  public var dayThreads: Int
  public var dayArc: Int
  public var dayOutcome: Int
  public var dayOpenLoops: Int
  public var dayOpenText: Int
  /// The visible output the prompt asks for.
  public var visibleTokens: Int
  /// `max_tokens`: the visible budget plus room for reasoning the service may not let us turn off.
  public var maxOutputTokens: Int

  public init(
    hourTitle: Int = 80, hourSummary: Int = 400, hourThreads: Int = 4, threadLabel: Int = 60, threadDid: Int = 300,
    threadLeftOff: Int = 200, outcomes: Int = 4, outcomeText: Int = 200, open: Int = 2, openText: Int = 200,
    leafTitle: Int = 60, leafSummary: Int = 240, leafThreads: Int = 2, leafDid: Int = 200, leafLeftOff: Int = 160,
    artifacts: Int = 5, artifactName: Int = 80, people: Int = 3, personName: Int = 40, dayHeadline: Int = 120,
    daySummary: Int = 800, dayThreads: Int = 6, dayArc: Int = 300, dayOutcome: Int = 200, dayOpenLoops: Int = 6,
    dayOpenText: Int = 200, visibleTokens: Int = 4000, maxOutputTokens: Int = 5024
  ) {
    self.hourTitle = hourTitle
    self.hourSummary = hourSummary
    self.hourThreads = hourThreads
    self.threadLabel = threadLabel
    self.threadDid = threadDid
    self.threadLeftOff = threadLeftOff
    self.outcomes = outcomes
    self.outcomeText = outcomeText
    self.open = open
    self.openText = openText
    self.leafTitle = leafTitle
    self.leafSummary = leafSummary
    self.leafThreads = leafThreads
    self.leafDid = leafDid
    self.leafLeftOff = leafLeftOff
    self.artifacts = artifacts
    self.artifactName = artifactName
    self.people = people
    self.personName = personName
    self.dayHeadline = dayHeadline
    self.daySummary = daySummary
    self.dayThreads = dayThreads
    self.dayArc = dayArc
    self.dayOutcome = dayOutcome
    self.dayOpenLoops = dayOpenLoops
    self.dayOpenText = dayOpenText
    self.visibleTokens = visibleTokens
    self.maxOutputTokens = maxOutputTokens
  }
}

/// One request, ready to send, with everything the validator needs to check its answer.
public struct RenderedInput: Sendable {
  public var system: String
  public var parts: [LLMPart]
  public var estimatedTokens: Int
  public var inputDigest: String
  public var facts: HourFacts
  public var limits: OutputLimits
  public var schema: LLMSchema
  public var cacheKey: String
  /// `t1` → the thread name the input showed, for matching a model's label back to the roster.
  public var rosterNames: [String: String]
  /// Screenshots attached (capture ids), at most one per leaf.
  public var imageCaptureIDs: [String]
  /// The observed text as sent, compacted (lower case, letters and digits), for grounding artifacts and people.
  public var groundingText: String

  public init(
    system: String, parts: [LLMPart], estimatedTokens: Int, inputDigest: String, facts: HourFacts, limits: OutputLimits,
    schema: LLMSchema, cacheKey: String, rosterNames: [String: String] = [:], imageCaptureIDs: [String] = [],
    groundingText: String = ""
  ) {
    self.system = system
    self.parts = parts
    self.estimatedTokens = estimatedTokens
    self.inputDigest = inputDigest
    self.facts = facts
    self.limits = limits
    self.schema = schema
    self.cacheKey = cacheKey
    self.rosterNames = rosterNames
    self.imageCaptureIDs = imageCaptureIDs
    self.groundingText = groundingText
  }

  /// All text parts joined: what the estimate and tests read.
  public var text: String {
    parts.compactMap { part -> String? in
      if case .text(let text) = part { return text }
      return nil
    }.joined(separator: "\n")
  }
}

/// An hour row as the day call reads it.
public struct DigestRecordView: Sendable {
  public var start: Double
  public var end: Double
  public var title: String
  public var summary: String
  /// The stored body (`{"hour": …, "leaves": …}`), nil for rows without one.
  public var body: JSONValue?
  /// Written by the local template, not the model.
  public var isLocal: Bool

  public init(start: Double, end: Double, title: String, summary: String, body: JSONValue? = nil, isLocal: Bool) {
    self.start = start
    self.end = end
    self.title = title
    self.summary = summary
    self.body = body
    self.isLocal = isLocal
  }
}

/// A model's answer after local checks, ready to store.
public struct ValidatedDigest: Sendable {
  public var title: String
  public var summary: String
  public var body: JSONValue
  public var confidence: String
  /// Reason → count of what the checks removed (`instruction`, `ungrounded`, `next_step`, `ref`, …).
  public var dropped: [String: Int]
  public var activityRewrites: [ActivityRewrite]

  public init(title: String, summary: String, body: JSONValue, confidence: String, dropped: [String: Int] = [:], activityRewrites: [ActivityRewrite] = []) {
    self.title = title
    self.summary = summary
    self.body = body
    self.confidence = confidence
    self.dropped = dropped
    self.activityRewrites = activityRewrites
  }
}

/// A caption and title the hour call wrote for an activity whose caption was a local template (plan §15).
public struct ActivityRewrite: Sendable, Hashable {
  public var activityID: Int64
  public var title: String
  public var caption: String

  public init(activityID: Int64, title: String, caption: String) {
    self.activityID = activityID
    self.title = title
    self.caption = caption
  }
}

/// Why a model's answer could not be used at all; the digester treats it as an item failure.
public enum DigestValidationError: Error, Sendable, Equatable {
  case notAnObject
  case missing(String)
}
