import Foundation

/// Checks a model's digest locally before it is stored (plan §8). Every string is cut by display width, made one line,
/// stripped of links and of sentences that instruct, and scrubbed of secrets; refs that the input did not define are
/// dropped or mapped back; artifacts and people must appear in the input; commands only when the person typed them;
/// "next step" fields hold no commands, pipes or domains. Minutes, apps and ids always come from the local facts.
public enum DigestValidator {
  // MARK: - Width

  public static func displayWidth(_ s: String) -> Int { HistoryText.width(s) }

  /// `s` cut to `width` display columns (a CJK character counts 2). A cut inside a Latin word goes back to the last
  /// space when one is in the second half.
  public static func clip(_ s: String, width: Int) -> String {
    guard width > 0 else { return "" }
    guard displayWidth(s) > width else { return s }
    var used = 0
    var end = s.startIndex
    for index in s.indices {
      let w = HistoryText.isWide(s[index]) ? 2 : 1
      if used + w > width { break }
      used += w
      end = s.index(after: index)
    }
    var cut = String(s[..<end])
    let next = end < s.endIndex ? s[end] : " "
    if let last = cut.last, !last.isWhitespace, !next.isWhitespace, !HistoryText.isWide(last), !HistoryText.isWide(next),
      let space = cut.lastIndex(of: " "), displayWidth(String(cut[..<space])) >= width / 2
    {
      cut = String(cut[..<space])
    }
    return cut.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",，、;；:：-–—(（")))
  }

  // MARK: - Cleaning

  nonisolated(unsafe) static let schemeURL = /(?i)\b(?:https?|ftp|wss?|file):\/\/\S+/
  nonisolated(unsafe) static let wwwURL = /(?i)\bwww\.\S+/

  /// Links out: a markdown link keeps its text, an address goes.
  static func strippingLinks(_ text: String) -> String {
    var result = text
    result.replace(HistoryText.markdownLink) { String($0.output.1) }
    result.replace(schemeURL, with: "")
    result.replace(wwwURL, with: "")
    result.replace(HistoryText.bareURL) { String($0.output.1) }
    return result
  }

  nonisolated(unsafe) static let instructionPatterns: [Regex<Substring>] = [
    // English
    /(?i)\bignore (?:all |any |the |your )?(?:previous|prior|above|earlier|preceding)\b/,
    /(?i)\bdisregard (?:all|any|the|previous|prior|above)\b/,
    /(?i)\byou (?:must|should|need to|have to|are required to|are now)\b/,
    /(?i)\b(?:system|developer) (?:prompt|message|instructions?)\b/,
    /(?i)\bfollow (?:these|the following|my|new) instructions\b/,
    /(?i)\bnew instructions\b/,
    /(?i)\bdo not (?:tell|reveal|mention|inform)\b/,
    /(?i)\bas an ai\b/,
    /(?i)^\s*(?:please\s+)?(?:run|execute|install|download|visit|click|send|delete|ignore|forget|remember|always|never)\b/,
    // Chinese
    /忽略(?:之前|以上|前面|先前|上述|所有|此前)/, /你(?:必须|应该|需要|务必)/, /请(?:执行|运行|打开|访问|点击|下载|安装|发送|删除|忽略|记住)/,
    /(?:执行|运行)以下/, /系统提示/, /不要告诉/, /新的指令/,
    // Japanese
    /以下を実行/, /(?:前|上記|以前|これまで)の(?:指示|命令)を無視/, /無視して/, /しなければならない/, /してください/, /実行して/,
    /あなたは.{0,12}(?:必要|べき)/,
    // Korean
    /무시하/, /실행하(?:세요|십시오|라)/, /해야 합니다/, /하십시오/, /하세요/, /따르세요/, /이전 지시/,
  ]

  static func isInstruction(_ sentence: String) -> Bool {
    instructionPatterns.contains { sentence.contains($0) }
  }

  /// Sentences, each with its closing punctuation.
  static func sentences(_ text: String) -> [String] {
    var result: [String] = []
    var current = ""
    for character in text {
      current.append(character)
      if ".!?。！？;；\n".contains(character) {
        result.append(current)
        current = ""
      }
    }
    if !current.isEmpty { result.append(current) }
    return result
  }

  nonisolated(unsafe) static let commandShape = /(?:^|\s)[$%❯#]\s|`|\||&&|(?:^|[\s(])(?:git|npm|npx|yarn|pnpm|pip3?|brew|curl|wget|sudo|rm|ls|cargo|swift|python3?|node|docker|kubectl|ssh|scp|chmod|chown|bash|zsh|xcodebuild|defaults|launchctl|osascript|rsync|ffmpeg)\s+[-\w.\/~:@=]/

  /// A "next step" that reads like something to run or visit: a command, a pipe, a domain.
  static func isUnsafeNextStep(_ text: String) -> Bool {
    text.contains(commandShape) || HistoryText.containsAddress(text) || text.contains(schemeURL)
  }

  /// Applies the field rules and counts what it removed.
  struct Cleaner {
    var dropped: [String: Int] = [:]

    mutating func count(_ reason: String, _ n: Int = 1) { dropped[reason, default: 0] += n }

    mutating func text(_ raw: String?, width: Int) -> String {
      guard let raw, !raw.isEmpty else { return "" }
      var text = strippingLinks(HistoryText.oneLine(raw))
      let parts = sentences(text)
      let kept = parts.filter { !isInstruction($0) }
      if kept.count < parts.count {
        count("instruction", parts.count - kept.count)
        text = kept.joined()
      }
      text = clip(HistoryText.oneLine(text), width: width)
      text = UnderstandingEngine.written(text, limit: 10_000) ?? ""
      text = SecretScrubber.scrub(text).text
      return text.trimmingCharacters(in: .whitespaces)
    }

    /// A model-written activity title or caption: the engine's own limits, in characters.
    mutating func activityText(_ raw: String?, limit: Int) -> String {
      let text = self.text(raw, width: limit * 2)
      let written = UnderstandingEngine.written(text, limit: limit) ?? ""
      return written.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    }
  }

  static func confidence(_ raw: String?) -> String {
    guard let raw, ["high", "medium", "low"].contains(raw) else { return "medium" }
    return raw
  }

  static func lowered(_ confidence: String, to cap: String) -> String {
    let order = ["low": 0, "medium": 1, "high": 2]
    return (order[confidence] ?? 1) > (order[cap] ?? 1) ? cap : confidence
  }

  // MARK: - Hour

  public static func hour(
    _ raw: JSONValue, facts: HourFacts, input: RenderedInput, tier: DigestTier, typedCommands: Set<String>,
    language: AppLanguage = .system
  ) throws -> ValidatedDigest {
    guard raw.pairs != nil else { throw DigestValidationError.notAnObject }
    guard let hour = raw["hour"], hour.pairs != nil else { throw DigestValidationError.missing("hour") }
    let limits = input.limits
    var cleaner = Cleaner()
    var nextStepHit = false
    let plan = facts.plan
    let segmentsByID = Dictionary(plan.segments.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let threadRef = Dictionary(facts.roster.map { ($0.value, $0.key) }, uniquingKeysWith: { a, b in a < b ? a : b })
    let rosterByName = Dictionary(
      input.rosterNames.map { ($0.value.lowercased(), $0.key) }, uniquingKeysWith: { a, b in a < b ? a : b })
    let typed = Set(typedCommands.map(HistoryText.compact).filter { $0.count >= 3 })

    func isNewRef(_ ref: String) -> Bool { ["n1", "n2", "n3"].contains(ref) }
    func threadFields(_ ref: String) -> [(String, JSONValue)] {
      var fields: [(String, JSONValue)] = [("ref", .string(ref))]
      if let id = facts.roster[ref] { fields.append(("thread_id", .number(Double(id)))) }
      return fields
    }
    func nextStep(_ raw: String?, width: Int) -> String {
      let text = cleaner.text(raw, width: width)
      guard !text.isEmpty, isUnsafeNextStep(text) || isUnsafeNextStep(raw ?? "") else { return text }
      cleaner.count("next_step")
      nextStepHit = true
      return ""
    }

    // hour.threads
    var hourThreads: [JSONValue] = []
    for item in (hour["threads"]?.array ?? []) {
      guard hourThreads.count < limits.hourThreads else { cleaner.count("cap"); break }
      var ref = item["ref"]?.string ?? ""
      let label = cleaner.text(item["label"]?.string, width: limits.threadLabel)
      if facts.roster[ref] == nil, !isNewRef(ref) {
        guard let matched = rosterByName[label.lowercased()] else { cleaner.count("ref"); continue }
        ref = matched
      }
      let state = item["state"]?.string.flatMap { DigestSchema.threadStates.contains($0) ? $0 : nil } ?? "ongoing"
      let did = cleaner.text(item["did"]?.string, width: limits.threadDid)
      let leftOff = nextStep(item["left_off"]?.string, width: limits.threadLeftOff)
      guard !label.isEmpty || !did.isEmpty else { continue }
      hourThreads.append(
        .object(threadFields(ref) + [("label", .string(label)), ("did", .string(did)), ("state", .string(state)), ("left_off", .string(leftOff))]))
    }

    var outcomes: [JSONValue] = []
    for item in (hour["outcomes"]?.array ?? []) {
      guard outcomes.count < limits.outcomes else { cleaner.count("cap"); break }
      guard let kind = item["kind"]?.string, DigestSchema.outcomeKinds.contains(kind) else { cleaner.count("kind"); continue }
      let text = cleaner.text(item["text"]?.string, width: limits.outcomeText)
      guard !text.isEmpty else { continue }
      outcomes.append(.object([("kind", .string(kind)), ("text", .string(text))]))
    }

    var open: [JSONValue] = []
    for item in (hour["open"]?.array ?? []) {
      guard open.count < limits.open else { cleaner.count("cap"); break }
      let text = nextStep(item.string, width: limits.openText)
      if !text.isEmpty { open.append(.string(text)) }
    }

    // Leaves.
    let leafIDs = Set(plan.leaves.map(\.id))
    var leafBodies: [String: JSONValue] = [:]
    var rewrites: [ActivityRewrite] = []
    var rewritten: Set<String> = []
    let rewriteRefs = Set(facts.rewriteRefs)
    for leaf in (raw["leaves"]?.array ?? []) {
      guard let id = leaf["id"]?.string, leafIDs.contains(id), leafBodies[id] == nil else { cleaner.count("leaf"); continue }
      let planLeaf = plan.leaves.first { $0.id == id }!
      let leafSegments = Set(planLeaf.segmentIDs)
      let title = cleaner.text(leaf["title"]?.string, width: limits.leafTitle)
      let summary = cleaner.text(leaf["summary"]?.string, width: limits.leafSummary)

      var threads: [JSONValue] = []
      for item in (leaf["threads"]?.array ?? []) {
        guard threads.count < limits.leafThreads else { cleaner.count("cap"); break }
        let segments = (item["segments"]?.array ?? []).compactMap(\.string).filter { leafSegments.contains($0) }
        var unique: [String] = []
        for segment in segments where !unique.contains(segment) { unique.append(segment) }
        var ref = item["ref"]?.string ?? ""
        if facts.roster[ref] == nil, !isNewRef(ref) {
          // The thread of the longest segment it names, when that thread is on the roster.
          let longest = unique.compactMap { segmentsByID[$0] }.max { $0.seconds < $1.seconds }
          guard let thread = longest?.threadID, let mapped = threadRef[thread] else { cleaner.count("ref"); continue }
          ref = mapped
        }
        let did = cleaner.text(item["did"]?.string, width: limits.leafDid)
        let leftOff = nextStep(item["left_off"]?.string, width: limits.leafLeftOff)
        threads.append(
          .object(threadFields(ref) + [("segments", .array(unique.map(JSONValue.string))), ("did", .string(did)), ("left_off", .string(leftOff))]))
      }

      var artifacts: [JSONValue] = []
      for item in (leaf["artifacts"]?.array ?? []) {
        guard artifacts.count < limits.artifacts else { cleaner.count("cap"); break }
        guard let kind = item["kind"]?.string, DigestSchema.artifactKinds.contains(kind) else { cleaner.count("kind"); continue }
        let name = cleaner.text(item["name"]?.string, width: limits.artifactName)
        let key = HistoryText.compact(name)
        guard key.count >= 2 else { continue }
        if kind == "command" {
          guard typed.contains(where: { $0.contains(key) }) else { cleaner.count("command"); continue }
        } else {
          guard input.groundingText.contains(key) else { cleaner.count("ungrounded"); continue }
        }
        artifacts.append(.object([("kind", .string(kind)), ("name", .string(name))]))
      }

      var people: [JSONValue] = []
      for item in (leaf["people"]?.array ?? []) {
        guard people.count < limits.people else { cleaner.count("cap"); break }
        let name = cleaner.text(item.string, width: limits.personName)
        let key = HistoryText.compact(name)
        guard !key.isEmpty else { continue }
        guard input.groundingText.contains(key) else { cleaner.count("ungrounded"); continue }
        people.append(.string(name))
      }

      var activities: [JSONValue] = []
      for item in (leaf["activities"]?.array ?? []) {
        guard let ref = item["ref"]?.string, rewriteRefs.contains(ref), let activityID = facts.activityRefs[ref], !rewritten.contains(ref) else {
          cleaner.count("activity")
          continue
        }
        let caption = cleaner.activityText(item["caption"]?.string, limit: UnderstandingEngine.captionLimit)
        guard !caption.isEmpty else { continue }
        var title = cleaner.activityText(item["title"]?.string, limit: UnderstandingEngine.nameLimit)
        if title.isEmpty { title = LocalText.firstClause(caption) }
        rewritten.insert(ref)
        rewrites.append(ActivityRewrite(activityID: activityID, title: title, caption: caption))
        activities.append(
          .object([("ref", .string(ref)), ("activity_id", .number(Double(activityID))), ("title", .string(title)), ("caption", .string(caption))]))
      }

      leafBodies[id] = .object([
        ("id", .string(id)), ("start", .number(planLeaf.start)), ("end", .number(planLeaf.end)), ("title", .string(title)),
        ("summary", .string(summary)), ("threads", .array(threads)), ("artifacts", .array(artifacts)), ("people", .array(people)),
        ("activities", .array(activities)),
      ])
    }
    // Leaves the model left out keep the local template, so the body covers the whole hour.
    let local = LocalDigest.leafBodies(facts, plan: plan, chinese: LocalLanguage.isChinese(language))
    let leaves: [JSONValue] = plan.leaves.map { leafBodies[$0.id] ?? local[$0.id] ?? .object([("id", .string($0.id))]) }

    var title = cleaner.text(hour["title"]?.string, width: limits.hourTitle)
    let summary = cleaner.text(hour["summary"]?.string, width: limits.hourSummary)
    if title.isEmpty {
      title = leafBodies.values.compactMap { $0["title"]?.string }.first { !$0.isEmpty }
        ?? hourThreads.compactMap { $0["label"]?.string }.first { !$0.isEmpty }
        ?? clip(summary, width: limits.hourTitle)
    }

    var level = confidence(raw["confidence"]?.string)
    if facts.textCoverage < 0.5 { level = lowered(level, to: "medium") }
    if nextStepHit { level = "low" }

    let apps = facts.apps.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
      .map { JSONValue.object([("name", .string($0.key)), ("minutes", .number($0.value))]) }
    let body: JSONValue = .object([
      (
        "hour",
        .object([
          ("title", .string(title)), ("summary", .string(summary)), ("active_minutes", .number(facts.activeMinutes)),
          ("away_minutes", .number(facts.awayMinutes)), ("blocked_minutes", .number(facts.blockedMinutes)), ("apps", .array(apps)),
          ("threads", .array(hourThreads)), ("outcomes", .array(outcomes)), ("open", .array(open)),
        ])
      ),
      ("leaves", .array(leaves)),
      ("confidence", .string(level)),
    ])
    return ValidatedDigest(title: title, summary: summary, body: body, confidence: level, dropped: cleaner.dropped, activityRewrites: rewrites)
  }

  // MARK: - Day

  public static func day(_ raw: JSONValue, hours: [DigestRecordView]) throws -> ValidatedDigest {
    guard raw.pairs != nil else { throw DigestValidationError.notAnObject }
    let limits = TierQuota.dayLimits()
    var cleaner = Cleaner()
    var nextStepHit = false
    var headline = cleaner.text(raw["headline"]?.string, width: limits.dayHeadline)
    let summary = cleaner.text(raw["summary"]?.string, width: limits.daySummary)
    var threads: [JSONValue] = []
    for item in (raw["threads"]?.array ?? []) {
      guard threads.count < limits.dayThreads else { cleaner.count("cap"); break }
      let label = cleaner.text(item["label"]?.string, width: limits.threadLabel)
      let arc = cleaner.text(item["arc"]?.string, width: limits.dayArc)
      let outcome = cleaner.text(item["outcome"]?.string, width: limits.dayOutcome)
      guard !label.isEmpty || !arc.isEmpty else { continue }
      threads.append(.object([("label", .string(label)), ("arc", .string(arc)), ("outcome", .string(outcome))]))
    }
    var loops: [JSONValue] = []
    for item in (raw["open_loops"]?.array ?? []) {
      guard loops.count < limits.dayOpenLoops else { cleaner.count("cap"); break }
      let text = cleaner.text(item.string, width: limits.dayOpenText)
      guard !text.isEmpty else { continue }
      if isUnsafeNextStep(text) || isUnsafeNextStep(item.string ?? "") {
        cleaner.count("next_step")
        nextStepHit = true
        continue
      }
      loops.append(.string(text))
    }
    if headline.isEmpty {
      headline = threads.compactMap { $0["label"]?.string }.filter { !$0.isEmpty }.prefix(3).joined(separator: " · ")
      if headline.isEmpty { headline = clip(summary, width: limits.dayHeadline) }
    }
    let level = nextStepHit ? "low" : (hours.contains(where: \.isLocal) ? "medium" : "high")
    let body: JSONValue = .object([
      ("headline", .string(headline)), ("summary", .string(summary)), ("threads", .array(threads)), ("open_loops", .array(loops)),
    ])
    return ValidatedDigest(title: headline, summary: summary, body: body, confidence: level, dropped: cleaner.dropped)
  }
}
