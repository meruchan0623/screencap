import Foundation

/// The facts a question is about, as values rather than text: what the on-device models read. Remote models never
/// receive them; they read the same captures rendered as text.
public enum StateFacts: Sendable, Hashable {
  /// The boundary question's window (anchors, oldest first) and the positions of the two captures it asks about.
  case boundary(window: [CaptureEvidence], left: Int, right: Int)
  /// The join question's two activities.
  case join(before: [CaptureEvidence], after: [CaptureEvidence])
  /// One activity's captures, with the threads the thread question offers (empty for the caption).
  case activity([CaptureEvidence], threads: [ActivityThread])
  /// A thread and captures of its latest activities, for its card and category.
  case thread(ActivityThread, [CaptureEvidence])
  /// The threads the merge question's keys (`i_j`) index into.
  case threads([ActivityThread])
}

/// Whether text the app writes itself (the on-device captions, titles and thread names) is in Simplified Chinese.
public enum LocalLanguage {
  public static func isChinese(_ language: AppLanguage) -> Bool {
    switch language {
    case .system: Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
    case .english: false
    case .chineseSimplified: true
    }
  }
}

/// The decision and text models in use. Decisions that need calibrated probabilities (boundaries, joins, threads,
/// categories, the nightly merge) are always answered on this Mac: a chat model would only imitate probabilities.
/// Captions, titles, thread cards and the day's headline go to the person's own model service while one is
/// configured, else they are written on this Mac too; `client` is asked for every question, so configuring or
/// removing the service takes effect on the next one.
public enum UnderstandingModels {
  public static func standard(
    client: @escaping @Sendable () -> (any LLMClient)?, language: @escaping @Sendable () -> AppLanguage = { .system },
    forceLocal: Bool = false, prices: @escaping @Sendable () -> (input: Double?, output: Double?) = { (nil, nil) }
  ) -> (decider: any DecisionModel, writer: any TextModel) {
    let useLocal: @Sendable () -> Bool = { forceLocal || client() == nil }
    return (
      LocalDecider(),
      FallbackWriter(
        primary: LLMTextModel(client: { forceLocal ? nil : client() }, language: language, prices: prices),
        local: LocalWriter(language: language), useLocal: useLocal)
    )
  }

  /// The model name decisions are recorded under.
  public static let localModel = "local"

  static let localUsage = ModelUsage(model: localModel, inputTokens: 0, costUSD: 0, latencyMS: 0)
}

/// Asks the primary writer, or the on-device one when `useLocal` says so or no model service is configured. When
/// the primary fails for any reason (the service refused the key, ran out of quota, is down, its breaker is open,
/// or this item's answer could not be read) the on-device writer answers that request instead, recorded under
/// model "local" so a later rewrite can improve it: a caption is never left blank and the pass goes on. Only the
/// error's short summary is logged. Cancellation is passed on.
public struct FallbackWriter: TextModel {
  let primary: any TextModel
  let local: LocalWriter
  let useLocal: @Sendable () -> Bool

  public init(primary: any TextModel, local: LocalWriter = LocalWriter(), useLocal: @escaping @Sendable () -> Bool) {
    self.primary = primary
    self.local = local
    self.useLocal = useLocal
  }

  public var readsImages: Bool { !useLocal() && primary.readsImages }

  public var isSemantic: Bool { !useLocal() && primary.isSemantic }

  public func semanticJSON(content: [StatePart], keys: [String], purpose: String) async throws -> TextResult? {
    guard !useLocal() else { return nil }
    return try await primary.semanticJSON(content: content, keys: keys, purpose: purpose)
  }

  public func json(content: [StatePart], keys: [String], purpose: String) async throws -> TextResult {
    if useLocal() { return try await local.json(content: content, keys: keys, purpose: purpose) }
    do {
      return try await primary.json(content: content, keys: keys, purpose: purpose)
    } catch {
      if error is CancellationError || Task.isCancelled { throw error }
      if case ModelError.missingKey = error {} else {
        let reason = (error as? ModelError)?.summary ?? String(describing: type(of: error))
        Log.understanding.notice(
          "\(purpose, privacy: .public) written on this Mac: \(reason, privacy: .private)")
      }
      return try await local.json(content: content, keys: keys, purpose: purpose)
    }
  }
}

// MARK: - Decisions

/// Answers the decision questions on this Mac, with no network and no model, from the facts each question carries:
/// apps, window titles and sites. The same facts always get the same answer.
public struct LocalDecider: DecisionModel {
  public init() {}

  public var readsImages: Bool { false }

  public func decide(state: [StatePart], questions: [(key: String, question: DecisionQuestion)]) async throws -> DecisionResult {
    let facts = state.compactMap { part -> StateFacts? in
      if case .facts(let facts) = part { return facts }
      return nil
    }.first
    var answers: [String: DecisionAnswer] = [:]
    for (key, question) in questions {
      switch (question, facts) {
      case (.noul, .boundary(let window, let left, let right)?):
        answers[key] = .noul(LocalJudge.boundary(window: window.map(\.capture), left: left, right: right))
      case (.noul, .join(let before, let after)?):
        answers[key] = .noul(LocalJudge.join(before: before.map(\.capture), after: after.map(\.capture)))
      case (.noul, .threads(let threads)?):
        let pair = key.split(separator: "_").compactMap { Int($0) }
        let same = pair.count == 2 && pair.allSatisfy { threads.indices.contains($0) }
          && LocalJudge.shouldMerge(threads[pair[0]], threads[pair[1]])
        answers[key] = .noul(same ? 0.95 : 0.02)
      case (.noul, _):
        answers[key] = .noul(0.1)
      case (.choice(_, let options), .activity(let captures, let threads)?) where key == "thread":
        let chosen = LocalJudge.thread(for: captures.map(\.capture), among: threads).flatMap { id in
          options.first { $0.key == "t\(id)" }?.key
        }
        let answer = chosen ?? Questions.newThreadKey
        answers[key] = .choice(answer, [answer: chosen == nil ? 0.8 : 0.9])
      case (.choice(_, let options), .thread(_, let captures)?) where key == "cat":
        let category = LocalReading(captures.map(\.capture)).category.rawValue
        let answer = options.contains { $0.key == category } ? category : options.last?.key ?? category
        answers[key] = .choice(answer, [answer: 0.7])
      case (.choice(_, let options), _):
        guard let first = options.first else { throw ModelError.malformed("no options") }
        answers[key] = .choice(first.key, [first.key: 0.5])
      }
    }
    return DecisionResult(answers: answers, usage: UnderstandingModels.localUsage)
  }
}

// MARK: - Text

/// Writes captions, titles, thread cards and day headlines on this Mac from the facts each request carries, in
/// Simplified Chinese when the app's language is Chinese and in English otherwise.
public struct LocalWriter: TextModel {
  let language: @Sendable () -> AppLanguage

  public init(language: @escaping @Sendable () -> AppLanguage = { .system }) {
    self.language = language
  }

  public var readsImages: Bool { false }

  public func json(content: [StatePart], keys: [String], purpose: String) async throws -> TextResult {
    let chinese = LocalLanguage.isChinese(language())
    let facts = content.compactMap { part -> StateFacts? in
      if case .facts(let facts) = part { return facts }
      return nil
    }.first
    let text = content.compactMap { part -> String? in
      if case .text(let text) = part { return text }
      return nil
    }.joined(separator: "\n")
    var values: [String: String] = [:]
    switch facts {
    case .activity(let captures, _)?, .join(_, let captures)?:
      let reading = LocalReading(captures.map(\.capture))
      values["caption"] = reading.caption(chinese: chinese)
      values["title"] = reading.title(chinese: chinese)
    case .thread(let thread, let captures)?:
      let reading = LocalReading(captures.map(\.capture))
      if reading.isEmpty {
        let fallback = thread.captions.last.map { LocalText.firstClause($0) } ?? ""
        values["name"] = thread.name.isEmpty ? fallback : thread.name
        values["description"] = thread.summary.isEmpty ? (thread.captions.last ?? "") : thread.summary
      } else {
        // A thread keeps the name it was given when it began: the thread choice matches later activities by that
        // name, so renaming it after whatever app took most of its time would split it from them, and would
        // collide with a thread already named after that app.
        values["name"] = thread.name.isEmpty ? reading.threadName(chinese: chinese) : thread.name
        values["description"] = reading.threadDescription(chinese: chinese)
      }
    default:
      if purpose == "day-story" || keys == ["headline"] {
        values["headline"] = LocalText.headline(text.replacingOccurrences(of: Questions.dayStory, with: ""), chinese: chinese)
      } else if keys.contains("title") {
        let caption = text.replacingOccurrences(of: Questions.title, with: "")
        values["title"] = LocalText.firstClause(caption)
      }
    }
    for key in keys where values[key] == nil { values[key] = "" }
    return TextResult(values: values.filter { keys.contains($0.key) }, usage: UnderstandingModels.localUsage)
  }
}

// MARK: - Judgements

enum LocalJudge {
  /// A capture that leaves no mark (a glance at a blank tab, the app's own window) unless it stays this long.
  static let neutralStay: Double = 180
  /// A different place seen for less than this, followed by yet another, is a glance on the way somewhere.
  static let glance: Double = 60
  /// How far back the activity's recent places are read.
  static let recentSeconds: Double = 900

  /// Moving from page to page in one browser, each reached less than this after the one before, is one stretch of
  /// looking things up, whatever the sites.
  static let hop: Double = 180

  /// p(new activity) for the gap before `window[right]`. The activity goes on while the person stays at the places
  /// they were just at (the last three they worked in), passes through a glance, makes a short detour and comes
  /// back within the next captures, or keeps hopping between pages in one browser. It ends when they settle
  /// somewhere new: the captures after this one stay there, or come back to it.
  static func boundary(window: [Capture], left: Int, right: Int) -> Double {
    guard window.indices.contains(right), right > 0 else { return 0.5 }
    let places = window.map { LocalPlace($0.context) }
    let r = places[right]
    let stay = right + 1 < window.count ? window[right + 1].at - window[right].at : nil
    if r.isNeutral, (stay ?? 0) <= neutralStay { return 0.1 }
    let recent = Array(
      stride(from: min(left, right - 1), through: 0, by: -1)
        .filter { !places[$0].isNeutral && window[right].at - window[$0].at <= recentSeconds }
        .prefix(3))
    guard !recent.isEmpty else { return 0.3 }
    if recent.contains(where: { places[$0].continues(r) }) { return 0.1 }
    if isHopping(places: places, window: window, recent: recent[0], right: right) { return 0.3 }
    // The last capture before the person left (the window ends only where its segment does) is a glance on the way
    // out, such as a settings pane or a message checked before locking the screen.
    if right == window.count - 1 { return 0.3 }
    let next = (right + 1 < window.count ? Array((right + 1)..<window.count) : []).filter { !places[$0].isNeutral }
    guard let following = next.first else { return 0.8 }
    if recent.contains(where: { places[$0].continues(places[following]) }) { return 0.2 }
    if next.contains(where: { places[$0].continues(r) }) { return 0.85 }
    return (stay ?? .infinity) < glance ? 0.3 : 0.8
  }

  /// Whether `window[right]` is one more page in a run of quick moves between pages of the browser the person was
  /// just in: the page before it (`last`, the latest place worked in) was reached less than `hop` earlier.
  static func isHopping(places: [LocalPlace], window: [Capture], recent last: Int, right: Int) -> Bool {
    let r = places[right]
    guard r.isPage, places[last].isPage, places[last].bundle == r.bundle else { return false }
    // When the person reached the page before: walk back while the captures stay at it.
    var arrived = last
    while arrived > 0, places[arrived - 1].isNeutral || places[arrived - 1].continues(places[last]) { arrived -= 1 }
    return window[right].at - window[arrived].at < hop
  }

  /// p(the activity after a boundary continues the one before): its places are among the ones the activity before
  /// ended at.
  static func join(before: [Capture], after: [Capture]) -> Double {
    if isPreamble(before) { return 0.7 }
    let a = before.map { LocalPlace($0.context) }.filter { !$0.isNeutral }.suffix(4)
    let b = after.map { LocalPlace($0.context) }.filter { !$0.isNeutral }
    guard !b.isEmpty else { return 0.8 }
    guard !a.isEmpty else { return 0.6 }
    let continuing = b.filter { place in a.contains { $0.continues(place) } }.count
    return continuing * 2 > b.count ? 0.7 : 0.1
  }

  /// A short start in only settings panes and the app's own windows, such as a permission granted after Screencap
  /// started: it belongs to the work that follows, not a row of its own.
  static let preambleSeconds: Double = 120

  static func isPreamble(_ captures: [Capture]) -> Bool {
    guard let first = captures.first, let last = captures.last, last.at - first.at < preambleSeconds else { return false }
    return captures.allSatisfy { capture in
      let place = LocalPlace(capture.context)
      return place.isNeutral || place.kind == .settings
    }
  }

  /// The thread an activity belongs to: structured `placeKeys` first (surviving LLM-rewritten semantic names),
  /// then a cut-short project hint, then exact normalized name, then CJK (>=2) or Latin substring/prefix match.
  static func thread(for captures: [Capture], among threads: [ActivityThread]) -> Int64? {
    let reading = LocalReading(captures)
    guard !reading.isEmpty, !threads.isEmpty else { return nil }
    let names = Set([reading.threadName(chinese: true), reading.threadName(chinese: false), reading.displayName].map(normalized))
    let display = normalized(reading.displayName)
    let mainKey = reading.place.isNeutral ? "" : reading.mainKey
    let specificKey = !mainKey.isEmpty && LocalPlace.isSpecificThreadKey(mainKey)
    let hint = reading.projectHint.map(normalized)
    var best: (score: Int, thread: ActivityThread)?
    for thread in threads {
      guard let id = thread.id, id >= 0 else { continue }
      let name = normalized(thread.name)
      var score = 0
      if specificKey, thread.placeKeys.contains(mainKey) {
        if mainKey.hasPrefix("project:") || mainKey.hasPrefix("doc:") {
          score = 6
        } else if mainKey.hasPrefix("site:") {
          score = 5
        } else {
          score = 4
        }
      }
      if let hint, hint.count >= 3 {
        let keyHit = thread.placeKeys.contains {
          $0.hasPrefix("project:") && normalized(String($0.dropFirst(8))).hasPrefix(hint)
        }
        if keyHit || (!name.isEmpty && name.hasPrefix(hint)) {
          // The project a cut-short title names says more than the app it was cut in.
          score = max(score, 5)
        }
      }
      if !name.isEmpty {
        if names.contains(name) {
          score = max(score, 3)
        } else if nameMatches(display: display, threadName: name) {
          score = max(score, 2)
        }
      }
      guard score > 0 else { continue }
      if best == nil || score > best!.score || (score == best!.score && thread.lastSeenAt > best!.thread.lastSeenAt) {
        best = (score, thread)
      }
    }
    return best?.thread.id
  }

  /// Whether `display` matches `threadName` after normalization: CJK names need >=2 chars (so 微信/钉钉/飞书
  /// match semantic names), Latin names need >=4 chars for substring or >=2 chars at a script boundary prefix
  /// (so `qq` matches `qq日常沟通` without matching inside unrelated ASCII words).
  static func nameMatches(display: String, threadName: String) -> Bool {
    guard !display.isEmpty, !threadName.isEmpty else { return false }
    if containsCJK(display) {
      return display.count >= 2 && threadName.count >= 2 && (threadName.contains(display) || display.contains(threadName))
    }
    if display.count >= 4, threadName.count >= 4, threadName.contains(display) || display.contains(threadName) {
      return true
    }
    if display.count >= 2, threadName.hasPrefix(display) {
      guard let next = threadName.dropFirst(display.count).first else { return true }
      return !next.isASCII || !next.isLetter
    }
    return false
  }

  static func shouldMerge(_ a: ActivityThread, _ b: ActivityThread) -> Bool {
    if sameThreadName(a.name, b.name) { return true }
    let keysA = Set(a.placeKeys.filter(LocalPlace.isHighConfidenceTaskKey))
    if !keysA.isEmpty, b.placeKeys.contains(where: { keysA.contains($0) }) { return true }
    return false
  }

  static func sameThreadName(_ a: String, _ b: String) -> Bool {
    let (x, y) = (normalized(a), normalized(b))
    return !x.isEmpty && x == y
  }

  static func normalized(_ text: String) -> String {
    let ignored = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
    return String(text.lowercased().unicodeScalars.filter { !ignored.contains($0) })
  }

  static func containsCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains { scalar in
      switch scalar.value {
      case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2A6DF: true
      default: false
      }
    }
  }
}

/// What a stretch of captures was about: the place it spent most time at, what was open there, and the other apps
/// it passed through.
///
/// A place counts by the time spent at it, weighed by what the person did there: time typing or clicking counts more
/// than time a window merely stayed in front, and a window that names nothing (a utility's bare window) counts less,
/// so an app left open, or one passed through, does not name a stretch of work done elsewhere. A stretch that no
/// place holds (several places, none with most of the weight) is read as switching between them, and named by them.
struct LocalReading {
  struct Item {
    var capture: Capture
    var place: LocalPlace
    var seconds: Double
    /// `seconds` weighed by interaction and by how much the window says.
    var weight: Double
  }

  let items: [Item]
  /// The items at the main place.
  let main: [Item]
  let mainKey: String
  /// The places the stretch's worked weight went to, heaviest first, with their share of it.
  let shares: [(key: String, share: Double)]
  /// A cut-short project name no capture completed (`scr` of `scr...`), for matching thread names.
  let projectHint: String?
  let seconds: Double

  var isEmpty: Bool { items.isEmpty }

  /// The weight of a capture's time: typing and the screen settling after a click or scroll mean the person was
  /// working there; a timer capture may show a window left in front.
  static func interactionFactor(_ trigger: CaptureTrigger) -> Double {
    switch trigger {
    case .typing: 1.5
    case .settle, .manual: 1.25
    case .view, .contextSwitch, .timer, .replay: 1
    }
  }

  /// A window with no title, project, site or topic (a utility's bare window) says little about the work.
  static func informationFactor(_ place: LocalPlace) -> Double {
    if place.project != nil { return 1.2 }
    if place.kind == .other, place.topic == nil, place.site == nil { return 0.6 }
    // Settings are mostly a stop on the way: a permission granted, a switch turned on.
    if place.kind == .settings { return 0.7 }
    return 1
  }

  /// Below this share of the worked weight the main place does not hold the stretch on its own.
  static let heldShare = 0.45
  /// A place that takes part in a switching stretch: at least this share and `minimumSeconds` of time.
  static let partShare = 0.12
  static let minimumSeconds: Double = 30

  init(_ captures: [Capture]) {
    let sorted = captures.sorted { $0.at < $1.at }
    var places = sorted.map { LocalPlace($0.context) }
    var hints = [String?](repeating: nil, count: places.count)
    // A project name the title cut short is completed from a capture that shows it whole.
    let whole = places.compactMap { $0.projectIsPrefix ? nil : $0.project }
    for i in places.indices where places[i].projectIsPrefix {
      let prefix = places[i].project!.lowercased()
      if let match = whole.first(where: { $0.lowercased().hasPrefix(prefix) }) {
        places[i].project = match
      } else {
        hints[i] = places[i].project
        places[i].project = nil
      }
      places[i].projectIsPrefix = false
    }
    // An app's windows that name no project belong to the one project it shows in this stretch.
    let projectsByApp = Dictionary(grouping: places.filter { $0.project != nil && ($0.kind == .editor || $0.kind == .terminal) }, by: \.bundle)
      .mapValues { Set($0.compactMap { $0.project?.lowercased() }) }
    for i in places.indices where places[i].project == nil && (places[i].kind == .editor || places[i].kind == .terminal) {
      if let projects = projectsByApp[places[i].bundle], projects.count == 1,
        let project = places.first(where: { $0.bundle == places[i].bundle && $0.project != nil })?.project
      {
        places[i].project = project
      }
    }
    // A gap far longer than the stretch's usual spacing says capture stopped (the app restarted, a password field
    // had focus), not that the person stayed: each capture counts for at most a little over that spacing.
    let gaps = zip(sorted.dropFirst(), sorted).map { $0.at - $1.at }.sorted()
    let longest = gaps.isEmpty ? 90 : max(30, min(90, gaps[gaps.count / 2] * 2.5))
    var items: [Item] = []
    for (i, capture) in sorted.enumerated() {
      let gap = i + 1 < sorted.count ? sorted[i + 1].at - capture.at : 30
      let seconds = max(5, min(gap, longest))
      let weight = seconds * Self.interactionFactor(capture.trigger) * Self.informationFactor(places[i])
      items.append(Item(capture: capture, place: places[i], seconds: seconds, weight: weight))
    }
    self.items = items
    seconds = items.isEmpty ? 0 : max(60, (sorted.last!.at - sorted.first!.at) + 30)
    let worked = items.filter { !$0.place.isNeutral }
    let pool = worked.isEmpty ? items : worked
    var weights: [String: Double] = [:]
    var order: [String] = []
    for item in pool {
      let key = item.place.threadKey
      if weights[key] == nil { order.append(key) }
      weights[key, default: 0] += item.weight
    }
    let total = max(weights.values.reduce(0, +), 1)
    // Ties go to the place seen first.
    let ranked = order.enumerated().sorted { a, b in
      let (wa, wb) = (weights[a.element] ?? 0, weights[b.element] ?? 0)
      return wa != wb ? wa > wb : a.offset < b.offset
    }.map(\.element)
    shares = ranked.map { ($0, (weights[$0] ?? 0) / total) }
    let key = ranked.first ?? ""
    mainKey = key
    main = pool.filter { $0.place.threadKey == key }
    // Only a cut-short name shown at the main place says which project the stretch was about.
    let mainIDs = Set(main.map(\.capture.id))
    projectHint = zip(sorted, hints).first { mainIDs.contains($0.0.id) && $0.1 != nil }?.1
  }

  /// The place that stands for the main one: the most specific capture in the app it spent longest in.
  var place: LocalPlace {
    Self.representative(main) ?? items.first?.place ?? LocalPlace(ForegroundContext())
  }

  /// The place that stands for some items: the most specific capture in the app they weigh most in.
  static func representative(_ items: [Item]) -> LocalPlace? {
    var weights: [String: Double] = [:]
    for item in items { weights[item.place.bundle, default: 0] += item.weight }
    let app = items.first { item in weights.allSatisfy { $0.value <= weights[item.place.bundle]! } }?.place.bundle
    return items.filter { $0.place.bundle == app }.max { a, b in specificity(a.place) < specificity(b.place) }?.place
  }

  static func specificity(_ place: LocalPlace) -> Int {
    (place.project != nil ? 4 : 0) + (place.siteName != nil ? 2 : 0) + (place.topic != nil ? 1 : 0)
  }

  /// A place's name in a list of places: its project, site, document or app.
  static func name(of place: LocalPlace) -> String {
    if let project = place.project { return project }
    switch place.kind {
    case .browser, .media: return place.siteName ?? place.site ?? place.app
    case .ai: return place.siteName ?? place.app
    case .document: return place.topic ?? place.app
    default: return place.app
    }
  }

  /// The places a stretch switched between, heaviest first, when no one place held it: two or three names, each
  /// with a real share of the time. Empty for a stretch one place held.
  var switchedPlaces: [String] {
    guard let first = shares.first, first.share < Self.heldShare else { return [] }
    var names: [String] = []
    for (key, share) in shares where share >= Self.partShare {
      let at = items.filter { !$0.place.isNeutral && $0.place.threadKey == key }
      guard at.reduce(0, { $0 + $1.seconds }) >= Self.minimumSeconds, let place = Self.representative(at) else { continue }
      let name = key == mainKey ? displayName : Self.name(of: place)
      if !names.contains(where: { $0.lowercased() == name.lowercased() }) { names.append(name) }
      if names.count == 3 { break }
    }
    return names.count >= 2 ? names.map { LocalText.shorten($0, to: 24) } : []
  }

  /// The main place's name: the project, site, document or app.
  var displayName: String {
    let place = place
    if let project = place.project { return project }
    switch place.kind {
    case .browser, .media: if let name = place.siteName ?? place.site { return name }
    case .ai: if place.site != nil, let name = place.siteName { return name }
    case .document: if let topic = place.topic { return topic }
    default: break
    }
    return place.app
  }

  /// The main place's most shown page, file or conversation, when it says more than the place's name.
  var topic: String? {
    var weights: [String: Double] = [:]
    var order: [String] = []
    for item in main {
      guard let topic = item.place.topic else { continue }
      if weights[topic] == nil { order.append(topic) }
      weights[topic, default: 0] += item.weight
    }
    guard let best = order.max(by: { (weights[$0] ?? 0) < (weights[$1] ?? 0) }) else { return nil }
    let total = main.reduce(0) { $0 + $1.weight }
    // A chat app's title names a conversation only now and then; one seen briefly does not name the activity. Nor
    // does one page of many: a long stretch on a site is not about the page it happened to show most.
    if place.kind == .chat, (weights[best] ?? 0) < total * 0.4 { return nil }
    if (weights[best] ?? 0) < total * 0.3 { return nil }
    let name = displayName.lowercased()
    if best.lowercased() == name || place.kind == .document { return nil }
    if place.project != nil, place.kind == .browser { return nil }
    return best
  }

  /// Other apps and sites the stretch passed through for at least half a minute, longest first.
  var others: [String] {
    let mainNames = Set([place.app.lowercased(), displayName.lowercased()])
    var seconds: [String: Double] = [:]
    var weights: [String: Double] = [:]
    var order: [String] = []
    for item in items where !item.place.isNeutral && item.place.threadKey != mainKey {
      let name = item.place.kind == .browser || item.place.kind == .media
        ? (item.place.siteName ?? item.place.app) : item.place.app
      guard !mainNames.contains(name.lowercased()) else { continue }
      if weights[name] == nil { order.append(name) }
      weights[name, default: 0] += item.weight
      seconds[name, default: 0] += item.seconds
    }
    return order.filter { (seconds[$0] ?? 0) >= Self.minimumSeconds }.sorted { (weights[$0] ?? 0) > (weights[$1] ?? 0) }
      .prefix(2).map { $0 }
  }

  var category: ActivityCategory { place.category }

  var minutes: Int { max(1, Int((seconds / 60).rounded())) }

  // MARK: Writing

  func title(chinese: Bool) -> String {
    let switched = switchedPlaces
    if !switched.isEmpty { return LocalText.list(switched, chinese: chinese) }
    let place = place
    let display = displayName
    let topic = topic.map { LocalText.shorten($0, to: 28) }
    let base: String
    switch place.kind {
    case .chat where place.project == nil:
      base = chinese ? LocalText.zh(place.app, "聊天") : "\(place.app) chat"
    case .settings where topic == nil:
      base = place.app
    default:
      base = LocalText.shorten(display, to: 30)
    }
    guard let topic, topic.lowercased() != base.lowercased() else { return base }
    return "\(base) · \(topic)"
  }

  func caption(chinese: Bool) -> String {
    let switched = switchedPlaces
    if !switched.isEmpty {
      if chinese { return LocalText.zh("在", LocalText.list(switched, chinese: true), "之间切换，约 \(minutes) 分钟。") }
      return "Switched between \(LocalText.list(switched, chinese: false))"
        + (minutes == 1 ? " for about a minute." : " for about \(minutes) minutes.")
    }
    let place = place
    let display = displayName
    let topic = topic.map { LocalText.shorten($0, to: 40) }
    let app = place.app
    let others = others
    var sentence: String
    if chinese {
      let detail = topic.map { "（\($0)）" } ?? ""
      switch place.kind {
      case _ where place.project != nil && place.kind == .browser:
        sentence = LocalText.zh("在", app, "上查看", display, "项目的页面")
      case _ where place.project != nil:
        sentence = LocalText.zh("在", app, "中处理", display, "项目" + detail)
      case .editor, .terminal: sentence = LocalText.zh("在", app, "中工作" + detail)
      case .browser: sentence = LocalText.zh("在", app, "上浏览", (display == app ? "网页" : display) + detail)
      case .media where place.site != nil: sentence = LocalText.zh("在", app, "上浏览", display + detail)
      case .ai: sentence = topic.map { LocalText.zh("与", display, "讨论「\($0)」") } ?? LocalText.zh("与", display, "对话")
      case .chat: sentence = LocalText.zh("在", app, "上聊天" + detail)
      case .mail: sentence = LocalText.zh("在", app, "中处理邮件" + detail)
      case .settings: sentence = topic.map { LocalText.zh("在", app, "中调整「\($0)」") } ?? LocalText.zh("调整", app)
      case .document: sentence = LocalText.zh("在", app, "中编辑「\(display)」")
      case .media: sentence = LocalText.zh("在", app, "中播放" + (topic.map { "「\($0)」" } ?? "内容"))
      default: sentence = LocalText.zh("使用", app + detail)
      }
      sentence += "，约 \(minutes) 分钟"
      if !others.isEmpty { sentence += LocalText.zh("，期间还用到", others.joined(separator: "、")) }
      return sentence + "。"
    }
    let detail = topic.map { " (\($0))" } ?? ""
    switch place.kind {
    case _ where place.project != nil && place.kind == .browser:
      sentence = "Looked at the \(display) project's pages in \(app)"
    case _ where place.project != nil:
      sentence = "Worked on the \(display) project in \(app)\(detail)"
    case .editor, .terminal: sentence = "Worked in \(app)\(detail)"
    case .browser: sentence = "Browsed \(display == app ? "the web" : display) in \(app)\(detail)"
    case .media where place.site != nil: sentence = "Browsed \(display) in \(app)\(detail)"
    case .ai: sentence = topic.map { "Discussed “\($0)” with \(display)" } ?? "Chatted with \(display)"
    case .chat: sentence = "Chatted in \(app)\(detail)"
    case .mail: sentence = "Handled email in \(app)\(detail)"
    case .settings: sentence = topic.map { "Adjusted \($0) in \(app)" } ?? "Adjusted \(app)"
    case .document: sentence = "Edited “\(display)” in \(app)"
    case .media: sentence = "Played \(topic.map { "“\($0)”" } ?? "media") in \(app)"
    default: sentence = "Used \(app)\(detail)"
    }
    sentence += minutes == 1 ? " for about a minute" : " for about \(minutes) minutes"
    if !others.isEmpty { sentence += ", also using " + LocalText.list(others, chinese: false) }
    return sentence + "."
  }

  func threadName(chinese: Bool) -> String {
    let place = place
    if place.project != nil || place.kind == .browser || place.kind == .media || place.kind == .document {
      return LocalText.shorten(displayName, to: 40)
    }
    switch place.kind {
    case .chat: return chinese ? LocalText.zh(place.app, "聊天") : "\(place.app) chats"
    case .ai where place.site == nil: return chinese ? LocalText.zh(place.app, "对话") : "\(place.app) chats"
    default: return LocalText.shorten(displayName, to: 40)
    }
  }

  func threadDescription(chinese: Bool) -> String {
    let place = place
    let display = displayName
    var apps: [String] = []
    for item in main where !apps.contains(item.place.app) { apps.append(item.place.app) }
    let appList = LocalText.list(Array(apps.prefix(3)), chinese: chinese)
    if chinese {
      if place.project != nil { return LocalText.zh("在", appList, "中处理", display, "项目。") }
      switch place.kind {
      case .browser, .media: return LocalText.zh("在", appList, "上访问", display + "。")
      case .chat: return LocalText.zh("在", place.app, "上的聊天。")
      case .ai: return LocalText.zh("与", display, "的对话。")
      case .document: return LocalText.zh("在", place.app, "中编辑「\(display)」。")
      case .settings: return LocalText.zh("调整", place.app + "。")
      default: return LocalText.zh("使用", place.app, "的时间。")
      }
    }
    if place.project != nil { return "Work on the \(display) project in \(appList)." }
    switch place.kind {
    case .browser, .media: return "Visits to \(display) in \(appList)."
    case .chat: return "Conversations in \(place.app)."
    case .ai: return "Conversations with \(display)."
    case .document: return "Editing “\(display)” in \(place.app)."
    case .settings: return "Adjusting \(place.app)."
    default: return "Time spent in \(place.app)."
    }
  }
}

enum LocalText {
  /// Chinese text from parts, with a space only where Chinese meets a Latin letter or digit (`在 QQ 上聊天`,
  /// `在系统设置中`).
  static func zh(_ parts: String...) -> String {
    var text = ""
    for part in parts where !part.isEmpty {
      if let last = text.last, let first = part.first, needsSpace(last, first) { text.append(" ") }
      text += part
    }
    return text
  }

  static func needsSpace(_ a: Character, _ b: Character) -> Bool {
    if a.isWhitespace || b.isWhitespace || isPunctuation(a) || isPunctuation(b) { return false }
    return !(isWide(a) && isWide(b))
  }

  /// A CJK character or full-width punctuation.
  static func isWide(_ character: Character) -> Bool {
    (character.unicodeScalars.first?.value ?? 0) >= 0x2E80
  }

  static func isPunctuation(_ character: Character) -> Bool {
    character.isPunctuation || "「」『』（）()".contains(character)
  }

  static func shorten(_ text: String, to limit: Int) -> String {
    text.count <= limit ? text : String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
  }

  static func list(_ items: [String], chinese: Bool) -> String {
    if chinese { return items.joined(separator: "、") }
    switch items.count {
    case 0: return ""
    case 1: return items[0]
    default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
    }
  }

  /// A caption's first clause, as a title when only the caption is known.
  static func firstClause(_ caption: String) -> String {
    let trimmed = caption.trimmingCharacters(in: .whitespacesAndNewlines)
    let cut = trimmed.firstIndex { "，,。.;；(（".contains($0) } ?? trimmed.endIndex
    return shorten(String(trimmed[..<cut]), to: 40)
  }

  /// The day's headline: its one to three threads with the most minutes. Reads the day-story lines,
  /// `09:00–09:40 · 40 min · Thread name: caption`.
  static func headline(_ text: String, chinese: Bool) -> String {
    var minutes: [String: Int] = [:]
    var order: [String] = []
    for line in text.split(separator: "\n") {
      let parts = line.components(separatedBy: " · ")
      guard parts.count >= 3, let count = Int(parts[1].split(separator: " ").first ?? "") else { continue }
      let rest = parts[2...].joined(separator: " · ")
      let name = (rest.range(of: ": ").map { String(rest[..<$0.lowerBound]) } ?? rest).trimmingCharacters(in: .whitespaces)
      guard !name.isEmpty, name != "No thread yet" else { continue }
      if minutes[name] == nil { order.append(name) }
      minutes[name, default: 0] += count
    }
    let top = order.sorted { (minutes[$0] ?? 0) > (minutes[$1] ?? 0) }.prefix(3)
    return list(Array(top), chinese: chinese)
  }
}
