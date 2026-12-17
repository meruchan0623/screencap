import CryptoKit
import Foundation

/// Builds an hour call's input locally, at no token cost (plan §7): a byte-stable system prompt, a trusted header,
/// the roster and the observed data quoted as untrusted, with screen text cut to what is new and filtered for
/// privacy at render time (current exclusions, addresses reduced to hosts, secrets masked again, chat policy,
/// notification banners).
public enum HourInput {
  /// Bumped when a filter below changes what is sent, so `inputDigest` marks stored hours stale.
  public static let filterVersion = 1
  /// Segments shorter than this without typing fold into one "glances" line per leaf (plan §7.2).
  static let glanceSeconds: Double = 20
  /// Activity lines shown at most.
  static let maxActivityLines = 40
  /// Lines this wide or narrower carry nothing (a CJK character counts 2).
  static let minLineWidth = 6
  /// A floor of new text for any segment held a minute or longer (plan §7.4).
  static let segmentFloorTokens = 40
  static let segmentShareCap = 0.4

  // MARK: - Lines

  static func normalizedLine(_ text: String) -> String {
    HistoryText.oneLine(text).lowercased()
  }

  /// A line as it may be sent: one line, addresses reduced to hosts, secrets masked; nil when it carries nothing
  /// (narrow, digits and punctuation only, or the window title again).
  static func cleaned(_ text: String, title: String) -> String? {
    var line = HistoryText.oneLine(text)
    guard !line.isEmpty else { return nil }
    line = HistoryText.hostsOnly(line)
    line = SecretScrubber.scrub(line).text
    guard HistoryText.width(line) > minLineWidth else { return nil }
    guard line.contains(where: \.isLetter) else { return nil }
    if !title.isEmpty, normalizedLine(line) == normalizedLine(title) { return nil }
    return line
  }

  /// Window titles, thread names, captions: one line, hosts only, secrets masked, cut at `limit` characters.
  static func cleanedLabel(_ text: String?, limit: Int) -> String {
    guard let text else { return "" }
    let line = SecretScrubber.scrub(HistoryText.hostsOnly(HistoryText.oneLine(text))).text
    return UnderstandingEngine.written(line, limit: limit) ?? ""
  }

  nonisolated(unsafe) static let identifier =
    /(?i)(?:[\w.\-]+\/)+[\w.\-]+|\b[\w\-]+\.(?:swift|rs|py|ts|tsx|js|jsx|go|rb|java|kt|c|cc|cpp|h|hpp|m|mm|cs|php|md|json|ya?ml|toml|sql|sh|css|html|vue|lock|txt|csv|pdf|docx?|xlsx?|pptx?)(?::\d+)?\b|#\d+\b|\b[a-z]+[A-Z][A-Za-z0-9]*\b|\b[A-Za-z]+_[A-Za-z0-9_]+\b|\b\w+\(|\b(?:error|failed|failure|exception|panic|fatal|warning|traceback)\b|错误|失败|异常|报错|エラー|오류/

  static func isIdentifierLine(_ line: String) -> Bool { line.contains(identifier) }

  // MARK: - Chat policy

  enum ChatKind { case none, personal, work }

  static let personalChatHosts = [
    "web.whatsapp.com", "web.telegram.org", "wx.qq.com", "wx2.qq.com", "web.wechat.com", "filehelper.weixin.qq.com",
    "messenger.com", "discord.com", "web.skype.com", "messages.google.com", "chat.line.me",
  ]
  static let workChatHosts = [
    "slack.com", "teams.microsoft.com", "teams.live.com", "feishu.cn", "larksuite.com", "im.dingtalk.com",
    "work.weixin.qq.com", "chat.google.com", "zoom.us",
  ]

  static func chatKind(bundleID: String?, host: String?) -> ChatKind {
    let bundle = (bundleID ?? "").lowercased()
    if !bundle.isEmpty {
      if LocalPlace.workChatBundles.contains(where: { bundle.contains($0) }) { return .work }
      if LocalPlace.chatBundles.contains(where: { bundle.contains($0) }) { return .personal }
    }
    if let host = host?.lowercased(), !host.isEmpty {
      func under(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
      if workChatHosts.contains(where: under) { return .work }
      if personalChatHosts.contains(where: under) { return .personal }
    }
    return .none
  }

  /// Where macOS shows notification banners: the top right of the screen.
  static func isBanner(_ line: OCRLine) -> Bool {
    line.width > 0 && line.x >= 0.62 && line.y <= 0.2 && line.width <= 0.38
  }

  nonisolated(unsafe) static let senderLine = /^\s*([^:：]{1,24}?)\s*(?::\s+|：\s*)(.+)$/
  static let notSenders: Set<String> = [
    "error", "warning", "note", "todo", "fixme", "info", "debug", "fatal", "hint", "usage", "example", "step", "tip",
    "question", "answer", "re", "fw", "fwd", "subject", "from", "to", "cc", "date", "time", "status", "result", "summary",
    "title", "name", "type", "path", "file", "line", "total", "price", "注意", "错误", "警告", "提示", "原因", "结果", "步骤",
    "问题", "答案", "备注", "说明", "标题", "时间", "日期", "状态", "主题",
  ]

  /// `Alice: see you at 6`: a notification or chat line, with its sender and message.
  static func senderAndMessage(_ line: String) -> (sender: String, message: String)? {
    guard let match = line.wholeMatch(of: senderLine) else { return nil }
    let sender = match.output.1.trimmingCharacters(in: .whitespaces)
    let message = String(match.output.2)
    guard !sender.isEmpty, message.count >= 2, !notSenders.contains(sender.lowercased()) else { return nil }
    guard !sender.contains(where: { $0.isNumber || "/\\._()[]{}<>=#@$%&*+|`~\"'".contains($0) }) else { return nil }
    guard sender.split(separator: " ").count <= 3 else { return nil }
    return (sender, message)
  }

  static let remoteDesktopBundles = [
    "com.microsoft.rdc", "com.teamviewer", "com.anydesk", "com.apple.screensharing", "com.parsec", "com.carriez.rustdesk",
    "com.realvnc", "com.citrix", "com.p5sys.jump", "com.splashtop", "com.youqu.todesk", "com.oray.sunlogin",
  ]

  // MARK: - Novelty

  struct NovelLine {
    var segment: Int
    var capture: Int
    var text: String
    var tokens: Int
    var identifier: Bool
    var typedNew: Bool
    var weight: Double
    var order: Int
  }

  /// Lines of each plan segment whose words were mostly unseen before in this hour or at the same place in the
  /// previous hour, without window chrome (plan §7.3). `lines` gives each capture's lines as raw and sendable text.
  static func novelty(
    _ source: HourSource, plan: HourPlan, frozen: FrozenReferences, threshold: Double, dwell: [Double],
    include: (Int) -> Bool, lines: (String, Segment) -> [(raw: String, text: String)]
  ) -> [[NovelLine]] {
    let index = Dictionary(source.captures.enumerated().map { ($0.element.capture.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
    var seen: Set<String> = []
    var result = Array(repeating: [NovelLine](), count: plan.segments.count)
    var order = 0
    for (segmentIndex, segment) in plan.segments.enumerated() {
      let keep = include(segmentIndex)
      for id in segment.captureIDs {
        guard let captureIndex = index[id] else { continue }
        let item = source.captures[captureIndex]
        let place = PeriodPlanner.placeKey(item.capture.context)
        let typing = source.typingCaptureIDs.contains(id)
        for (raw, text) in lines(id, segment) {
          if !frozen.chrome.isEmpty, frozen.chrome.contains(FrozenReferences.key(salt: frozen.salt, place: place, token: normalizedLine(raw))) {
            continue
          }
          let tokens = NoveltyTokens.tokens(text)
          guard !tokens.isEmpty else { continue }
          var known = 0
          for token in tokens {
            if seen.contains(token) {
              known += 1
            } else if !frozen.previousHour.isEmpty,
              frozen.previousHour.contains(FrozenReferences.key(salt: frozen.salt, place: place, token: token))
            {
              known += 1
            }
          }
          seen.formUnion(tokens)
          guard keep, Double(known) / Double(tokens.count) < threshold else { continue }
          result[segmentIndex].append(
            NovelLine(
              segment: segmentIndex, capture: captureIndex, text: text, tokens: TokenEstimate.estimate(text) + 1,
              identifier: isIdentifierLine(text), typedNew: typing, weight: dwell[captureIndex], order: order))
          order += 1
        }
      }
    }
    return result
  }

  /// Estimated tokens of new text at the standard threshold, without render-time filters: the low-information test.
  static func novelTokenCount(
    _ source: HourSource, plan: HourPlan, frozen: FrozenReferences, prepared: [String: [PreparedLine]]? = nil
  ) -> Int {
    let prepared = prepared ?? prepare(source, plan: plan)
    let dwell = PeriodPlanner.dwells(source.captures, window: source.window, breaks: PeriodPlanner.breakTimes(source))
    let novel = novelty(
      source, plan: plan, frozen: frozen, threshold: TierQuota.noveltyThreshold(.standard), dwell: dwell, include: { _ in true }
    ) { id, _ in
      (prepared[id] ?? []).map { ($0.raw, $0.text) }
    }
    return novel.joined().reduce(0) { $0 + $1.tokens }
  }

  /// A line cleaned once per render: scrubbing is the costly step, and novelty, the end state and the low-information
  /// test all read the same lines.
  struct PreparedLine {
    var raw: String
    var text: String
    var banner: Bool
    var message: String??
  }

  /// The cleaned lines of every capture in the plan, by capture id.
  static func prepare(_ source: HourSource, plan: HourPlan) -> [String: [PreparedLine]] {
    let wanted = Set(plan.segments.flatMap(\.captureIDs))
    var result: [String: [PreparedLine]] = [:]
    for item in source.captures where wanted.contains(item.capture.id) {
      let title = HistoryText.oneLine(ForegroundContext.stableTitle(item.capture.context.windowTitle))
      result[item.capture.id] = item.lines.compactMap { line in
        guard let text = cleaned(line.text, title: title) else { return nil }
        let message: String?? = senderAndMessage(text).map { cleaned($0.message, title: title) }
        return PreparedLine(raw: line.text, text: text, banner: isBanner(line), message: message)
      }
    }
    return result
  }

  /// Commands the person typed in a terminal or an editor: the only commands an artifact may name (plan §8).
  public static func typedCommands(_ source: HourSource) -> Set<String> {
    var result: Set<String> = []
    for item in source.captures where source.typingCaptureIDs.contains(item.capture.id) {
      let context = item.capture.context
      let kind = LocalPlace.kind(bundle: (context.bundleID ?? context.appName ?? "").lowercased())
      guard kind == .terminal || kind == .editor else { continue }
      for line in item.lines {
        var text = HistoryText.oneLine(line.text)
        if let prompt = text.firstRange(of: /^[^%$#❯›>]{0,60}[%$#❯›>]\s+/) { text.removeSubrange(prompt) }
        text = SecretScrubber.scrub(text).text
        if text.count >= 3 { result.insert(text) }
      }
    }
    return result
  }

  // MARK: - Render

  public static func render(
    _ source: HourSource, tier: DigestTier, language: AppLanguage, endpointIsLocal: Bool, chatPolicy: ChatPolicy,
    sendsImages: Bool, textOnly: Bool, readsImages: Bool, images: (String) -> Data?
  ) -> RenderedInput {
    let plan = PeriodPlanner.plan(source)
    let frozen = source.frozen ?? PeriodPlanner.frozenReferences(source, plan: plan)
    let analysis = PeriodPlanner.Analysis(source, plan: plan)
    let prepared = prepare(source, plan: plan)
    var facts = analysis.facts(plan: plan, frozen: frozen, novelTokens: novelTokenCount(source, plan: plan, frozen: frozen, prepared: prepared))
    let dwell = analysis.dwell
    let window = source.window
    let clock = TimeFormatter(timeZone: window.timeZone)
    let cloud = !endpointIsLocal
    let filtersChat = cloud && chatPolicy == .recommended

    // Segments the current exclusions keep out entirely.
    let excludedBundles = source.excludedBundleIDs.union(Settings.alwaysExcludedBundleIDs)
    let excluded: [Bool] = plan.segments.map { segment in
      if let bundle = segment.bundleID, excludedBundles.contains(bundle) { return true }
      return CaptureGate.isExcludedSite(host: segment.host, domains: source.excludedDomains)
    }
    // Activities seen this hour only in excluded apps or sites: their title and caption describe excluded content,
    // so they are neither shown nor offered for rewriting.
    let hiddenActivityIDs = Self.hiddenActivityIDs(plan: plan, excluded: excluded)
    if !hiddenActivityIDs.isEmpty {
      facts.rewriteRefs.removeAll { facts.activityRefs[$0].map(hiddenActivityIDs.contains) ?? false }
    }
    let limits = TierQuota.limits(tier, leafCount: plan.leaves.count, rewriteCount: facts.rewriteRefs.count)

    // Roster and refs.
    let roster = PeriodPlanner.roster(source, plan: plan)
    var rosterNames: [String: String] = [:]
    var threadRef: [Int64: String] = [:]
    for (index, thread) in roster.enumerated() {
      let ref = "t\(index + 1)"
      rosterNames[ref] = cleanedLabel(thread.name, limit: UnderstandingEngine.nameLimit)
      if let id = thread.id { threadRef[id] = ref }
    }
    let activityRef = Dictionary(facts.activityRefs.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })

    // New text.
    let threshold = TierQuota.noveltyThreshold(tier)
    let novel = novelty(
      source, plan: plan, frozen: frozen, threshold: threshold, dwell: dwell, include: { !excluded[$0] }
    ) { item, segment in
      sendableLines(prepared[item] ?? [], cloud: cloud, chat: filtersChat ? chatKind(bundleID: segment.bundleID, host: segment.host) : ChatKind.none)
    }
    let budget = TierQuota.newTextTokens(tier)
    let (endState, chosen) = allocate(
      novel: novel, plan: plan, source: source, excluded: excluded, budget: budget, tier: tier, threshold: threshold,
      lines: { item, segment in
        sendableLines(prepared[item] ?? [], cloud: cloud, chat: filtersChat ? chatKind(bundleID: segment.bundleID, host: segment.host) : ChatKind.none)
      })

    // Segment lines, folding glances and trimming to the metadata budget.
    var shown = plan.segments.indices.filter { !excluded[$0] }
    var folded: Set<Int> = Set(shown.filter { plan.segments[$0].seconds < glanceSeconds && !plan.segments[$0].typed })
    var activities = source.activities
      .filter { $0.id.map { activityRef[$0] != nil && !hiddenActivityIDs.contains($0) } ?? false }
      .sorted { (activityRef[$0.id!].flatMap { Int($0.dropFirst()) } ?? 0) < (activityRef[$1.id!].flatMap { Int($0.dropFirst()) } ?? 0) }
    if activities.count > maxActivityLines {
      activities = Array(activities.sorted { $0.minutes > $1.minutes }.prefix(maxActivityLines)).sorted { $0.startAt < $1.startAt }
    }
    func segmentLine(_ index: Int) -> String {
      let segment = plan.segments[index]
      var parts = ["\(segment.id) \(segment.leafID) \(clock.hourMinute(segment.from))–\(clock.hourMinute(segment.to))", minutes(segment.seconds)]
      if let id = segment.activityID, let ref = activityRef[id] { parts.append(ref) }
      if let id = segment.threadID, let ref = threadRef[id] { parts.append(ref) }
      parts.append(cleanedLabel(segment.appName ?? segment.bundleID ?? "?", limit: 40))
      let title = cleanedLabel(segment.title, limit: 100)
      if !title.isEmpty { parts.append(title) }
      if let host = segment.host, !host.isEmpty, !title.contains(host) { parts.append(host.lowercased()) }
      if segment.typed { parts.append("typing") }
      return parts.joined(separator: " · ")
    }
    func activityLine(_ activity: Activity) -> String {
      let from = max(activity.startAt, window.start)
      let to = min(max(activity.endAt, activity.startAt), window.end)
      var parts = ["\(activityRef[activity.id!]!) \(clock.hourMinute(activity.startAt))–\(clock.hourMinute(max(activity.endAt, activity.startAt)))", minutes(max(0, to - from))]
      if let thread = activity.threadID, let ref = threadRef[thread] { parts.append(ref) }
      let title = cleanedLabel(activity.title, limit: UnderstandingEngine.nameLimit)
      let caption = cleanedLabel(activity.caption, limit: UnderstandingEngine.captionLimit)
      let text = [title, caption].filter { !$0.isEmpty }.joined(separator: ": ")
      if !text.isEmpty { parts.append(text) }
      return parts.joined(separator: " · ")
    }
    func metadataTokens() -> Int {
      shown.filter { !folded.contains($0) }.reduce(0) { $0 + TokenEstimate.estimate(segmentLine($1)) + 1 }
        + activities.reduce(0) { $0 + TokenEstimate.estimate(activityLine($1)) + 1 }
    }
    let metadataBudget = TierQuota.metadataTokens(tier)
    if metadataTokens() > metadataBudget {
      for index in shown.filter({ !folded.contains($0) }).sorted(by: { plan.segments[$0].seconds < plan.segments[$1].seconds }) {
        folded.insert(index)
        if metadataTokens() <= metadataBudget { break }
      }
      while metadataTokens() > metadataBudget, let shortest = activities.indices.min(by: { activities[$0].minutes < activities[$1].minutes }) {
        activities.remove(at: shortest)
      }
    }
    shown.sort()

    // Observed data, quoted.
    var observed: [String] = ["Threads (names only):"]
    observed += roster.indices.map { "t\($0 + 1) \(rosterNames["t\($0 + 1)"] ?? "")" }
    if roster.isEmpty { observed.append("(none)") }
    let before = source.previousHourThreadNames.map { cleanedLabel($0, limit: UnderstandingEngine.nameLimit) }.filter { !$0.isEmpty }
    if !before.isEmpty {
      observed.append("Before (\(clock.hourMinute(window.start - 3600))–\(clock.hourMinute(window.start))): " + before.prefix(8).joined(separator: "; "))
    }
    observed.append("Activities:")
    observed += activities.map(activityLine)
    if activities.isEmpty { observed.append("(none)") }
    observed.append("Segments:")
    for leaf in plan.leaves {
      var glances: [String] = []
      for index in shown where plan.segments[index].leafID == leaf.id {
        if folded.contains(index) {
          let app = cleanedLabel(plan.segments[index].appName ?? plan.segments[index].bundleID ?? "?", limit: 40)
          glances.append(app)
        } else {
          observed.append(segmentLine(index))
        }
      }
      if !glances.isEmpty {
        var unique: [String] = []
        for app in glances where !unique.contains(app) { unique.append(app) }
        observed.append("+\(glances.count) glances (\(leaf.id)): " + unique.joined(separator: ", "))
      }
    }
    if plan.segments.isEmpty { observed.append("(none)") }
    observed.append("New text:")
    var anyText = false
    for index in shown {
      let segment = plan.segments[index]
      let lines = chosen[index]
      let tail = endState[index]
      guard !lines.isEmpty || !tail.isEmpty else { continue }
      anyText = true
      let app = cleanedLabel(segment.appName ?? segment.bundleID ?? "?", limit: 40)
      if !lines.isEmpty {
        observed.append("[\(segment.id) \(app)]")
        observed += lines
      }
      if !tail.isEmpty {
        observed.append("[\(segment.id) end state]")
        observed += tail
      }
    }
    if !anyText { observed.append("(none)") }
    let observedText = observed.joined(separator: "\n")

    // Trusted header.
    let rewriteRefs = facts.rewriteRefs
    var header: [String] = [
      "Period: \(window.day) \(clock.hourMinute(window.start))–\(clock.hourMinute(window.end)) local time (UTC\(offset(window.tzOffset)))",
      "Write in: \(DigestPrompts.languageName(language)). Keep identifiers (file names, symbols, commands, errors, product names) as written.",
      "Active \(minutes(facts.activeMinutes * 60)) · away \(minutes(facts.awayMinutes * 60)) · blocked \(minutes(facts.blockedMinutes * 60)) · text coverage \(Int((facts.textCoverage * 100).rounded()))%",
      "Leaves: " + (plan.leaves.isEmpty ? "(none)" : plan.leaves.map { "\($0.id) \(clock.hourMinute($0.start))–\(clock.hourMinute($0.end))" }.joined(separator: ", ")),
      limitsLine(limits, tier: tier),
    ]
    header.append(
      rewriteRefs.isEmpty
        ? "Activities to rewrite: none (return an empty activities array in every leaf)."
        : "Activities to rewrite: \(rewriteRefs.joined(separator: ", ")) (title at most \(UnderstandingEngine.nameLimit) characters, caption at most \(UnderstandingEngine.captionLimit) characters, one line each, in the leaf where the activity ends)."
    )
    header.append("Total output: at most \(limits.visibleTokens) tokens.")

    var parts: [LLMPart] = [.text(header.joined(separator: "\n") + "\n\n" + Questions.quoted(observedText))]

    // Screenshots (plan §7.6): detailed tier only, never in text-only mode, at most one per leaf.
    var imageIDs: [String] = []
    if tier == .detailed, sendsImages, !textOnly, readsImages {
      let index = Dictionary(source.captures.enumerated().map { ($0.element.capture.id, $0.offset) }, uniquingKeysWith: { a, _ in a })
      for leaf in plan.leaves {
        let candidates = shown.filter { plan.segments[$0].leafID == leaf.id && isImageWorthy(plan.segments[$0], source: source, index: index) }
          .sorted { plan.segments[$0].seconds > plan.segments[$1].seconds }
        search: for segmentIndex in candidates {
          let segment = plan.segments[segmentIndex]
          let frames = segment.captureIDs.compactMap { index[$0] }.map { source.captures[$0] }
            .filter { $0.capture.ocrState == .done && !$0.capture.isDuplicate }
          for frame in frames {
            guard let data = images(frame.capture.id) else { continue }
            parts.append(.text("Screenshot of \(segment.id) (\(leaf.id), \(clock.hourMinute(frame.capture.at))):"))
            parts.append(.image(data))
            imageIDs.append(frame.capture.id)
            break search
          }
        }
      }
    }

    let system = DigestPrompts.hourSystem(language: language)
    let userText = parts.compactMap { part -> String? in
      if case .text(let text) = part { return text }
      return nil
    }.joined(separator: "\n")
    return RenderedInput(
      system: system, parts: parts,
      estimatedTokens: TokenEstimate.estimate(system) + TokenEstimate.estimate(userText) + imageIDs.count * TokenEstimate.imageTokens,
      inputDigest: inputDigest(source, plan: plan, frozen: frozen), facts: facts, limits: limits,
      schema: DigestSchema.hour(tier: tier), cacheKey: "screencap-hour-p\(DigestPrompts.version)",
      rosterNames: rosterNames, imageCaptureIDs: imageIDs, groundingText: HistoryText.compact(observedText))
  }

  /// Activities that spent most of this hour in excluded apps or sites (all of it, or all but a glance at the
  /// edges): their title and caption were written from what the exclusions now keep out.
  static func hiddenActivityIDs(plan: HourPlan, excluded: [Bool]) -> Set<Int64> {
    var kept: [Int64: Double] = [:]
    var out: [Int64: Double] = [:]
    for (index, segment) in plan.segments.enumerated() {
      guard let id = segment.activityID else { continue }
      if excluded[index] { out[id, default: 0] += segment.seconds } else { kept[id, default: 0] += segment.seconds }
    }
    return Set(out.filter { $0.value > 0 && $0.value >= (kept[$0.key] ?? 0) }.keys)
  }

  /// A capture's lines as they may be sent, with the raw text the chrome set is keyed by: cloud endpoints lose banner
  /// lines and notification-shaped lines; a personal chat sends nothing but its title, a work chat its messages
  /// without senders.
  static func sendableLines(_ lines: [PreparedLine], cloud: Bool, chat: ChatKind) -> [(raw: String, text: String)] {
    if chat == .personal { return [] }
    guard cloud else { return lines.map { ($0.raw, $0.text) } }
    var result: [(raw: String, text: String)] = []
    for line in lines where !line.banner {
      switch line.message {
      case .none: result.append((line.raw, line.text))
      case .some(let message):
        guard chat == .work, let message else { continue }
        result.append((line.raw, message))
      }
    }
    return result
  }

  static func isImageWorthy(_ segment: Segment, source: HourSource, index: [String: Int]) -> Bool {
    guard segment.seconds >= 120 else { return false }
    let bundle = (segment.bundleID ?? "").lowercased()
    if remoteDesktopBundles.contains(where: { bundle.hasPrefix($0) }) { return false }
    let frames = segment.captureIDs.compactMap { index[$0] }.map { source.captures[$0] }
    guard !frames.isEmpty else { return false }
    let characters = frames.reduce(0) { $0 + $1.lines.reduce(0) { $0 + $1.text.count } }
    return characters / frames.count <= 40
  }

  /// Shares the new-text budget (plan §7.4): first the end state of the two longest segments, then the rest by
  /// √dwell, typing × 1.5, at most 40% per segment, with a floor for segments held a minute.
  static func allocate(
    novel: [[NovelLine]], plan: HourPlan, source: HourSource, excluded: [Bool], budget: Int, tier: DigestTier,
    threshold: Double, lines: (String, Segment) -> [(raw: String, text: String)]
  ) -> (endState: [[String]], chosen: [[String]]) {
    let count = plan.segments.count
    var endState = Array(repeating: [String](), count: count)
    var chosen = Array(repeating: [String](), count: count)
    guard budget > 0, count > 0 else { return (endState, chosen) }
    let index = Dictionary(source.captures.enumerated().map { ($0.element.capture.id, $0.offset) }, uniquingKeysWith: { a, _ in a })

    // End state.
    let reserve = Int(Double(budget) * TierQuota.endStateReserve(tier))
    var used = 0
    var taken = Array(repeating: Set<String>(), count: count)
    let longest = (0..<count).filter { !excluded[$0] }.sorted {
      plan.segments[$0].seconds == plan.segments[$1].seconds ? $0 < $1 : plan.segments[$0].seconds > plan.segments[$1].seconds
    }.prefix(2)
    for segmentIndex in longest where reserve > 0 {
      let segment = plan.segments[segmentIndex]
      let frames = segment.captureIDs.compactMap { index[$0] }
      guard let lastIndex = frames.last(where: { !lines(source.captures[$0].capture.id, segment).isEmpty }) else { continue }
      var earlier: Set<String> = []
      for frame in frames where frame != lastIndex {
        if source.captures[frame].capture.at > source.captures[lastIndex].capture.at { continue }
        for line in lines(source.captures[frame].capture.id, segment) { earlier.formUnion(NoveltyTokens.tokens(line.text)) }
      }
      let fresh = lines(source.captures[lastIndex].capture.id, segment).map(\.text).filter { text in
        let tokens = NoveltyTokens.tokens(text)
        guard !tokens.isEmpty else { return false }
        return Double(tokens.filter(earlier.contains).count) / Double(tokens.count) < threshold
      }
      let ordered = fresh.enumerated().sorted { a, b in
        let ia = isIdentifierLine(a.element)
        let ib = isIdentifierLine(b.element)
        return ia == ib ? a.offset < b.offset : ia
      }
      let cap = reserve / 2
      var spent = 0
      var picked: Set<Int> = []
      for (offset, text) in ordered {
        let cost = TokenEstimate.estimate(text) + 1
        guard spent + cost <= cap else { continue }
        spent += cost
        picked.insert(offset)
      }
      endState[segmentIndex] = fresh.enumerated().filter { picked.contains($0.offset) }.map(\.element)
      taken[segmentIndex] = Set(endState[segmentIndex])
      used += spent
    }

    // The rest by segment.
    let remaining = max(0, budget - used)
    let candidates = (0..<count).filter { !excluded[$0] && !novel[$0].isEmpty }
    guard remaining > 0, !candidates.isEmpty else { return (endState, chosen) }
    let weights = Dictionary(uniqueKeysWithValues: candidates.map { i in
      (i, plan.segments[i].seconds.squareRoot() * (plan.segments[i].typed ? 1.5 : 1))
    })
    let total = weights.values.reduce(0, +)
    var floors = Set(candidates.filter { plan.segments[$0].seconds >= 60 })
    for i in floors.sorted(by: { plan.segments[$0].seconds < plan.segments[$1].seconds })
    where floors.count * segmentFloorTokens > remaining {
      floors.remove(i)
    }
    var allowance: [Int: Int] = [:]
    for i in candidates {
      let share = total > 0 ? Double(remaining) * (weights[i] ?? 0) / total : 0
      var tokens = Int(min(share, Double(remaining) * segmentShareCap))
      if floors.contains(i) { tokens = max(tokens, segmentFloorTokens) }
      allowance[i] = tokens
    }

    func ranked(_ i: Int) -> [NovelLine] {
      novel[i].filter { !taken[i].contains($0.text) }.sorted { a, b in
        func rank(_ line: NovelLine) -> Int { line.identifier ? 0 : line.typedNew ? 1 : 2 }
        if rank(a) != rank(b) { return rank(a) < rank(b) }
        if a.weight != b.weight { return a.weight > b.weight }
        return a.order < b.order
      }
    }
    var picked = Array(repeating: [NovelLine](), count: count)
    var spentTotal = 0
    var leftovers: [Int: [NovelLine]] = [:]
    for i in candidates {
      var spent = 0
      var rest: [NovelLine] = []
      for line in ranked(i) {
        if spent + line.tokens <= allowance[i] ?? 0, spentTotal + line.tokens <= remaining {
          spent += line.tokens
          spentTotal += line.tokens
          picked[i].append(line)
        } else {
          rest.append(line)
        }
      }
      leftovers[i] = rest
    }
    // What segments left unused goes to the others, heaviest first.
    for i in candidates.sorted(by: { (weights[$0] ?? 0) > (weights[$1] ?? 0) }) {
      for line in leftovers[i] ?? [] where spentTotal + line.tokens <= remaining {
        spentTotal += line.tokens
        picked[i].append(line)
      }
    }
    for i in candidates { chosen[i] = picked[i].sorted { $0.order < $1.order }.map(\.text) }
    return (endState, chosen)
  }

  static func minutes(_ seconds: Double) -> String {
    let value = Int((seconds / 60).rounded())
    return value < 1 && seconds > 0 ? "<1 min" : "\(value) min"
  }

  static func offset(_ seconds: Int) -> String {
    let sign = seconds < 0 ? "-" : "+"
    let value = abs(seconds)
    return String(format: "%@%02d:%02d", sign, value / 3600, (value % 3600) / 60)
  }

  static func limitsLine(_ l: OutputLimits, tier: DigestTier) -> String {
    var text =
      "Limits (display width; a CJK character counts 2): hour.title \(l.hourTitle), hour.summary \(l.hourSummary), "
      + "hour.threads ≤\(l.hourThreads) (label \(l.threadLabel), did \(l.threadDid), left_off \(l.threadLeftOff)), "
      + "outcomes ≤\(l.outcomes) (text \(l.outcomeText)), open ≤\(l.open) (\(l.openText) each); "
      + "per leaf: title \(l.leafTitle), summary \(l.leafSummary)"
    if l.leafThreads + l.artifacts + l.people == 0 {
      text += "; leaf threads, artifacts and people: always empty arrays."
    } else {
      text +=
        ", threads ≤\(l.leafThreads) (did \(l.leafDid), left_off \(l.leafLeftOff)), artifacts ≤\(l.artifacts) "
        + "(name \(l.artifactName)), people ≤\(l.people) (\(l.personName) each)."
    }
    return text
  }

  // MARK: - Digest

  /// Hash of the hour's own input (plan §12.2): capture ids and their text, the plan's cut, the frozen reference sets,
  /// the exclusions and the filter versions. Not the tier, the prompt version, activity or thread ids, captions, the
  /// roster or the "before" line: those are hints, and a change to them never rewrites an hour.
  public static func inputDigest(_ source: HourSource, plan: HourPlan, frozen: FrozenReferences) -> String {
    var hasher = SHA256()
    func feed(_ text: String) {
      hasher.update(data: Data(text.utf8))
      hasher.update(data: Data([0x1E]))
    }
    feed("history-input|filters:\(filterVersion)")
    feed(source.excludedBundleIDs.union(Settings.alwaysExcludedBundleIDs).sorted().joined(separator: ","))
    feed(source.excludedDomains.compactMap(CaptureGate.normalizedDomain).sorted().joined(separator: ","))
    for item in source.captures {
      let c = item.capture
      feed([c.id, String(c.at), c.context.bundleID ?? "", c.context.appName ?? "", ForegroundContext.stableTitle(c.context.windowTitle),
            c.context.urlHost ?? "", c.ocrState.rawValue, source.typingCaptureIDs.contains(c.id) ? "typed" : ""].joined(separator: "\u{1F}"))
      for line in item.lines {
        feed(line.text + "\u{1F}" + (isBanner(line) ? "b" : ""))
      }
    }
    for marker in source.markers where marker.kind.breaksActivity || marker.kind == .excluded {
      feed("marker|\(marker.at)|\(marker.kind.rawValue)")
    }
    for leaf in plan.leaves { feed("leaf|\(leaf.id)|\(leaf.start)|\(leaf.end)|\(leaf.segmentIDs.joined(separator: ","))") }
    for segment in plan.segments {
      feed("segment|\(segment.id)|\(segment.leafID)|\(segment.from)|\(segment.to)|\(segment.captureIDs.joined(separator: ","))")
    }
    feed("salt|\(frozen.salt)")
    feed(frozen.previousHour.sorted().joined(separator: ","))
    feed(frozen.chrome.sorted().joined(separator: ","))
    return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
  }
}
