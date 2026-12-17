import Foundation

/// Cuts a local hour into leaves and segments from local capture data alone (plan §6), and derives the hour's facts.
/// Threads, tiers and captions never move a leaf boundary: they change after the hour is sealed (thread moves,
/// nightly merges, late captions), and the partition is stored with the hour so a rewrite reads the same leaves.
public enum PeriodPlanner {
  /// A slot is active with at least this much focused dwell (plan §6.1).
  public static let activeSlotSeconds: Double = 60
  /// A longer silence between captures ends a leaf: `UnderstandingConfig.hardGap`.
  public static let hardGap: Double = UnderstandingConfig().hardGap
  /// The leaf's dominant place must hold this share of the merged dwell.
  public static let dominantShare = 0.6
  /// A slot with more places held a minute or longer starts a new leaf.
  public static let maxContextsPerSlot = 3
  public static let maxSlotsPerLeaf = 3
  /// An hour is written this long after it ends, and waits for OCR at most until `ocrWait` (plan §6.3).
  public static let settleDelay: Double = 300
  public static let ocrWait: Double = 900
  /// Low information: fewer new-text tokens than this (plan §6.4).
  public static let lowInfoTokens = 150

  // MARK: - Readiness

  /// Whether the hour can be written: five minutes past its end, and its OCR settled or fifteen minutes past.
  public static func isReady(window: HourWindow, now: Double, ocrResolved: Bool) -> Bool {
    guard now >= window.end + settleDelay else { return false }
    return ocrResolved || now >= window.end + ocrWait
  }

  // MARK: - Dwell

  /// Seconds each capture stands for: the time to the next capture, at least 5 s and at most 90 s (as
  /// `ActivityEvidence.timeByPlace`), 30 s for the last one, cut at a break marker and at the hour's end.
  static func dwells(_ captures: [CaptureEvidence], window: HourWindow, breaks: [Double]) -> [Double] {
    var result: [Double] = []
    result.reserveCapacity(captures.count)
    var breakIndex = 0
    for (index, item) in captures.enumerated() {
      let at = item.capture.at
      let gap = index + 1 < captures.count ? captures[index + 1].capture.at - at : 30
      var dwell = max(5, min(gap, 90))
      while breakIndex < breaks.count, breaks[breakIndex] <= at { breakIndex += 1 }
      if breakIndex < breaks.count, breaks[breakIndex] < at + dwell { dwell = max(1, breaks[breakIndex] - at) }
      dwell = min(dwell, max(0, window.end - at))
      result.append(dwell)
    }
    return result
  }

  /// The place a leaf is "about": app, title stem, and for pages the host (plan §6.2).
  static func dominantKey(_ context: ForegroundContext) -> String {
    [context.bundleID ?? context.appName ?? "", TitleStem.stem(context.windowTitle, appName: context.appName), context.urlHost ?? ""]
      .joined(separator: "|")
  }

  /// App and site, the place reference sets are kept by.
  static func placeKey(_ context: ForegroundContext) -> String { context.placeKey }

  static func breakTimes(_ source: HourSource) -> [Double] {
    source.markers.filter { $0.kind.breaksActivity }.map(\.at).sorted()
  }

  public static func captureIDsHash(_ captures: [CaptureEvidence]) -> String {
    HistoryHash.hex(captures.map(\.capture.id).joined(separator: "\n"), bytes: 8)
  }

  /// The hour's salt for its reference sets: stable for one capture set, so planning and rendering the same hour twice
  /// freeze the same hashes.
  public static func salt(_ window: HourWindow, captureIDsHash: String) -> String {
    HistoryHash.hex("history-salt|\(Int(window.start))|\(window.tzID)|\(captureIDsHash)", bytes: 8)
  }

  // MARK: - Plan

  struct Slot {
    var start: Double
    var end: Double
    var captures: [Int] = []
    var dwell: [String: Double] = [:]
    var total: Double = 0
  }

  /// The hour's leaves and segments. A sealed plan is reused while the capture set is unchanged, with its activity and
  /// thread hints refreshed.
  public static func plan(_ source: HourSource) -> HourPlan {
    let hash = captureIDsHash(source.captures)
    if let sealed = source.sealedPlan, sealed.captureIDsHash == hash {
      return refreshedHints(sealed, source: source)
    }
    let captures = source.captures
    let breaks = breakTimes(source)
    let dwell = dwells(captures, window: source.window, breaks: breaks)
    var slots = HourClock.slots(of: source.window).map { Slot(start: $0.start, end: $0.end) }
    var slotIndex = 0
    for (index, item) in captures.enumerated() {
      let at = item.capture.at
      guard at >= source.window.start, at < source.window.end else { continue }
      while slotIndex + 1 < slots.count, slots[slotIndex].end <= at { slotIndex += 1 }
      let key = dominantKey(item.capture.context)
      slots[slotIndex].captures.append(index)
      slots[slotIndex].dwell[key, default: 0] += dwell[index]
      slots[slotIndex].total += dwell[index]
    }

    // Leaves: runs of adjacent active slots that keep one dominant place.
    var leaves: [[Int]] = []
    for (index, slot) in slots.enumerated() where slot.total >= activeSlotSeconds {
      if let current = leaves.last, canExtend(current, with: index, slots: slots, captures: captures, breaks: breaks) {
        leaves[leaves.count - 1].append(index)
      } else {
        leaves.append([index])
      }
    }

    var planLeaves: [Leaf] = []
    var segments: [Segment] = []
    for (leafIndex, slotIndexes) in leaves.enumerated() {
      let leafID = "l\(leafIndex + 1)"
      var segmentIDs: [String] = []
      var run: [Int] = []
      func closeRun() {
        guard !run.isEmpty else { return }
        let id = "s\(segments.count + 1)"
        segments.append(segment(id: id, leafID: leafID, indexes: run, captures: captures, dwell: dwell, source: source))
        segmentIDs.append(id)
        run = []
      }
      for slot in slotIndexes {
        for index in slots[slot].captures {
          if let last = run.last, captures[last].capture.context.key != captures[index].capture.context.key { closeRun() }
          run.append(index)
        }
      }
      closeRun()
      planLeaves.append(Leaf(id: leafID, start: slots[slotIndexes[0]].start, end: slots[slotIndexes[slotIndexes.count - 1]].end, segmentIDs: segmentIDs))
    }
    return HourPlan(leaves: planLeaves, segments: segments, captureIDsHash: hash)
  }

  static func canExtend(_ leaf: [Int], with next: Int, slots: [Slot], captures: [CaptureEvidence], breaks: [Double]) -> Bool {
    guard leaf.count < maxSlotsPerLeaf, let last = leaf.last, next == last + 1 else { return false }
    let candidate = slots[next]
    guard let lastCapture = slots[last].captures.last, let firstCapture = candidate.captures.first else { return false }
    let from = captures[lastCapture].capture.at
    let to = captures[firstCapture].capture.at
    if to - from > hardGap { return false }
    if breaks.contains(where: { $0 > from && $0 <= to }) { return false }
    if candidate.dwell.values.filter({ $0 >= 60 }).count > maxContextsPerSlot { return false }
    var leafDwell: [String: Double] = [:]
    for slot in leaf { leafDwell.merge(slots[slot].dwell, uniquingKeysWith: +) }
    guard let dominant = argmax(leafDwell) else { return false }
    let merged = leafDwell.merging(candidate.dwell, uniquingKeysWith: +)
    guard let mergedDominant = argmax(merged), mergedDominant == dominant else { return false }
    let total = merged.values.reduce(0, +)
    return total > 0 && (merged[dominant] ?? 0) / total >= dominantShare
  }

  /// The key with the most dwell; ties go to the smaller key, so the plan never depends on dictionary order.
  static func argmax(_ dwell: [String: Double]) -> String? {
    dwell.max { a, b in a.value == b.value ? a.key > b.key : a.value < b.value }?.key
  }

  static func segment(id: String, leafID: String, indexes: [Int], captures: [CaptureEvidence], dwell: [Double], source: HourSource) -> Segment {
    let first = captures[indexes[0]].capture
    let last = captures[indexes[indexes.count - 1]]
    let ids = indexes.map { captures[$0].capture.id }
    let hint = activityHint(ids: ids, ats: indexes.map { captures[$0].capture.at }, source: source)
    return Segment(
      id: id, leafID: leafID, from: first.at, to: last.capture.at + dwell[indexes[indexes.count - 1]],
      bundleID: first.context.bundleID, appName: first.context.appName,
      title: HistoryText.oneLine(ForegroundContext.stableTitle(first.context.windowTitle)), host: first.context.urlHost,
      activityID: hint?.id, threadID: hint?.threadID, typed: ids.contains(where: source.typingCaptureIDs.contains),
      seconds: indexes.reduce(0) { $0 + dwell[$1] }, captureIDs: ids)
  }

  /// The activity holding most of a segment's captures.
  static func activityHint(ids: [String], ats: [Double], source: HourSource) -> Activity? {
    guard !source.activities.isEmpty else { return nil }
    var counts: [Int: Int] = [:]
    for at in ats {
      if let index = source.activities.firstIndex(where: { $0.startAt <= at && at <= max($0.endAt, $0.startAt) }) {
        counts[index, default: 0] += 1
      }
    }
    guard let best = counts.max(by: { a, b in a.value == b.value ? a.key > b.key : a.value < b.value }) else { return nil }
    return source.activities[best.key]
  }

  static func refreshedHints(_ plan: HourPlan, source: HourSource) -> HourPlan {
    var plan = plan
    let at = Dictionary(source.captures.map { ($0.capture.id, $0.capture.at) }, uniquingKeysWith: { a, _ in a })
    for index in plan.segments.indices {
      let ids = plan.segments[index].captureIDs
      let ats = ids.compactMap { at[$0] }
      let hint = activityHint(ids: ids, ats: ats.isEmpty ? [plan.segments[index].from] : ats, source: source)
      plan.segments[index].activityID = hint?.id
      plan.segments[index].threadID = hint?.threadID
    }
    return plan
  }

  // MARK: - Facts

  /// The hour's facts: minutes, apps, ids, refs, coverage, the plan and the frozen reference sets.
  public static func facts(_ source: HourSource, plan: HourPlan) -> HourFacts {
    let analysis = Analysis(source, plan: plan)
    let frozen = source.frozen ?? frozenReferences(source, plan: plan)
    let novel = HourInput.novelTokenCount(source, plan: plan, frozen: frozen)
    return analysis.facts(plan: plan, frozen: frozen, novelTokens: novel)
  }

  /// The reference sets as they stand now, holding only the entries this hour's own text matches (plan §7.3).
  public static func frozenReferences(_ source: HourSource, plan: HourPlan) -> FrozenReferences {
    let salt = salt(source.window, captureIDsHash: plan.captureIDsHash)
    let inPlan = Set(plan.segments.flatMap(\.captureIDs))
    let current = source.captures.filter { inPlan.contains($0.capture.id) }

    var previous: Set<String> = []
    for item in source.previousHourCaptures {
      let place = placeKey(item.capture.context)
      for line in item.lines {
        for token in NoveltyTokens.tokens(line.text) { previous.insert(place + "\u{1F}" + token) }
      }
    }
    var lineHours: [String: Set<Int>] = [:]
    for item in source.earlierTodayCaptures where item.capture.at < source.window.start {
      let place = placeKey(item.capture.context)
      let hour = Int(((item.capture.at + Double(source.window.tzOffset)) / 3600).rounded(.down))
      for line in item.lines {
        let normalized = HourInput.normalizedLine(line.text)
        guard !normalized.isEmpty else { continue }
        lineHours[place + "\u{1F}" + normalized, default: []].insert(hour)
      }
    }

    var previousHour = source.previousHourTokenHashes ?? []
    var chrome: Set<String> = []
    for item in current {
      let place = placeKey(item.capture.context)
      for line in item.lines {
        let normalized = HourInput.normalizedLine(line.text)
        if let hours = lineHours[place + "\u{1F}" + normalized], hours.count >= 3 {
          chrome.insert(FrozenReferences.key(salt: salt, place: place, token: normalized))
        }
        guard !previous.isEmpty else { continue }
        for token in NoveltyTokens.tokens(line.text) where previous.contains(place + "\u{1F}" + token) {
          previousHour.insert(FrozenReferences.key(salt: salt, place: place, token: token))
        }
      }
    }
    return FrozenReferences(salt: salt, previousHour: previousHour, chrome: chrome)
  }

  /// What facts are computed from, once per hour.
  struct Analysis {
    var source: HourSource
    var dwell: [Double]
    var inPlan: Set<String>

    init(_ source: HourSource, plan: HourPlan) {
      self.source = source
      dwell = PeriodPlanner.dwells(source.captures, window: source.window, breaks: PeriodPlanner.breakTimes(source))
      inPlan = Set(plan.segments.flatMap(\.captureIDs))
    }

    func facts(plan: HourPlan, frozen: FrozenReferences, novelTokens: Int) -> HourFacts {
      let window = source.window
      var activeSeconds: Double = 0
      var apps: [String: Double] = [:]
      var bundles: Set<String> = []
      var hosts: Set<String> = []
      var activeKeys: Set<String> = []
      var needingText = 0
      var withText = 0
      for (index, item) in source.captures.enumerated() {
        let context = item.capture.context
        if let bundle = context.bundleID, !bundle.isEmpty { bundles.insert(bundle) }
        if let host = context.urlHost, !host.isEmpty { hosts.insert(host.lowercased()) }
        guard inPlan.contains(item.capture.id) else { continue }
        activeSeconds += dwell[index]
        apps[context.appName ?? context.bundleID ?? "?", default: 0] += dwell[index] / 60
        activeKeys.insert(context.key)
        if item.capture.ocrState != .notNeeded, !item.capture.isDuplicate {
          needingText += 1
          if item.capture.ocrState == .done || !item.lines.isEmpty { withText += 1 }
        }
      }
      let coverage = needingText == 0 ? 1 : Double(withText) / Double(needingText)

      // Blocked: from an "excluded" marker to the next capture.
      var blocked: Double = 0
      let ats = source.captures.map(\.capture.at)
      for marker in source.markers where marker.kind == .excluded && marker.at >= window.start && marker.at < window.end {
        let next = ats.first { $0 > marker.at } ?? window.end
        blocked += max(0, min(next, window.end) - marker.at)
      }
      let length = window.end - window.start
      blocked = min(blocked, max(0, length - activeSeconds))
      let away = max(0, length - activeSeconds - blocked)

      let activities = source.activities
        .filter { $0.id != nil && $0.startAt < window.end && max($0.endAt, $0.startAt) >= window.start }
        .sorted { $0.startAt == $1.startAt ? ($0.id ?? 0) < ($1.id ?? 0) : $0.startAt < $1.startAt }
      var activityRefs: [String: Int64] = [:]
      var rewriteRefs: [String] = []
      for (index, activity) in activities.enumerated() {
        let ref = "a\(index + 1)"
        activityRefs[ref] = activity.id
        if let id = activity.id, source.rewritableActivityIDs.contains(id) { rewriteRefs.append(ref) }
      }
      let roster = PeriodPlanner.roster(source, plan: plan)
      var rosterMap: [String: Int64] = [:]
      for (index, thread) in roster.enumerated() { rosterMap["t\(index + 1)"] = thread.id }
      let typed = source.captures.contains { inPlan.contains($0.capture.id) && source.typingCaptureIDs.contains($0.capture.id) }

      return HourFacts(
        activeMinutes: round1(activeSeconds / 60), awayMinutes: round1(away / 60), blockedMinutes: round1(blocked / 60),
        bundleIDs: bundles.sorted(), hosts: hosts.sorted(), apps: apps.mapValues(round1),
        captureIDs: source.captures.map(\.capture.id), activityIDs: activities.compactMap(\.id),
        threadIDs: Array(Set(activities.compactMap(\.threadID))).sorted(), roster: rosterMap, activityRefs: activityRefs,
        rewriteRefs: rewriteRefs, textCoverage: round2(coverage), plan: plan, frozen: frozen,
        lowInfo: activeSeconds == 0
          || (activeKeys.count <= 1 && novelTokens < lowInfoTokens && !typed && coverage >= 0.5))
    }

    func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }
    func round2(_ value: Double) -> Double { (value * 100).rounded() / 100 }
  }

  /// The roster: up to eight live threads, those with the most time in this hour first, then in the order given.
  static func roster(_ source: HourSource, plan: HourPlan) -> [ActivityThread] {
    var seconds: [Int64: Double] = [:]
    for segment in plan.segments { if let thread = segment.threadID { seconds[thread, default: 0] += segment.seconds } }
    let candidates = source.threads.enumerated().filter { $0.element.id != nil && $0.element.mergedInto == nil }
    var seen: Set<Int64> = []
    let ordered = candidates.sorted { a, b in
      let sa = seconds[a.element.id!] ?? 0
      let sb = seconds[b.element.id!] ?? 0
      return sa == sb ? a.offset < b.offset : sa > sb
    }
    return ordered.map(\.element).filter { seen.insert($0.id!).inserted }.prefix(8).map { $0 }
  }
}
