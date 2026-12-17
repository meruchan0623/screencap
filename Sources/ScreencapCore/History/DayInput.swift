import Foundation

/// Builds the day call's input from its hour rows (plan §6.5): per hour only the title, the summary and the threads
/// cut short (label, state, where it left off), at most about 300 tokens an hour, quoted as untrusted, since hour
/// summaries were written from screen text.
public enum DayInput {
  static let hourTokens = 300

  public static func render(day: String, hours: [DigestRecordView], language: AppLanguage, timeZone: TimeZone = .current) -> RenderedInput {
    let clock = TimeFormatter(timeZone: timeZone)
    let limits = TierQuota.dayLimits()
    var observed: [String] = []
    for hour in hours.sorted(by: { $0.start < $1.start }) {
      observed.append(hourBlock(hour, clock: clock))
    }
    if observed.isEmpty { observed.append("(no hours)") }
    let observedText = observed.joined(separator: "\n")
    let localCount = hours.filter(\.isLocal).count
    let header = [
      "Day: \(day)",
      "Write in: \(DigestPrompts.languageName(language)). Keep identifiers (file names, symbols, commands, errors, product names) as written.",
      "Hours: \(hours.count), \(localCount) of them local templates.",
      "Limits (display width; a CJK character counts 2): headline \(limits.dayHeadline), summary \(limits.daySummary), "
        + "threads ≤\(limits.dayThreads) (label \(limits.threadLabel), arc \(limits.dayArc), outcome \(limits.dayOutcome)), "
        + "open_loops ≤\(limits.dayOpenLoops) (\(limits.dayOpenText) each).",
      "Total output: at most \(limits.visibleTokens) tokens.",
    ].joined(separator: "\n")
    let text = header + "\n\n" + Questions.quoted(observedText)
    let system = DigestPrompts.daySystem(language: language)
    var digest = "history-day|" + day
    for hour in hours.sorted(by: { $0.start < $1.start }) {
      digest += "|\(hour.start)|\(hour.isLocal)|\(hour.title)|\(hour.summary)|\(hour.body?.serialized() ?? "")"
    }
    return RenderedInput(
      system: system, parts: [.text(text)],
      estimatedTokens: TokenEstimate.estimate(system) + TokenEstimate.estimate(text),
      inputDigest: HistoryHash.hex(digest, bytes: 16), facts: .empty, limits: limits, schema: DigestSchema.day,
      cacheKey: "screencap-day-p\(DigestPrompts.version)", groundingText: HistoryText.compact(observedText))
  }

  /// The facts a day row stores: which hours it read, and the union of their Forget keys.
  public static func facts(day: String, hours: [DigestRecordView], hourFacts: [HourFacts] = []) -> DayFacts {
    DayFacts(
      day: day, hourStarts: hours.map(\.start).sorted(), localHours: hours.filter(\.isLocal).count,
      bundleIDs: Array(Set(hourFacts.flatMap(\.bundleIDs))).sorted(), hosts: Array(Set(hourFacts.flatMap(\.hosts))).sorted(),
      captureIDs: hourFacts.flatMap(\.captureIDs))
  }

  static func hourBlock(_ hour: DigestRecordView, clock: TimeFormatter) -> String {
    let span = "\(clock.hourMinute(hour.start))–\(clock.hourMinute(hour.end))" + (hour.isLocal ? " (local)" : "")
    let title = HourInput.cleanedLabel(hour.title, limit: 120)
    var lines = ["\(span): \(title)"]
    var summary = HourInput.cleanedLabel(hour.summary, limit: 800)
    var threads: [String] = []
    for thread in hour.body?["hour"]?["threads"]?.array ?? [] {
      let label = HourInput.cleanedLabel(thread["label"]?.string, limit: 60)
      guard !label.isEmpty else { continue }
      let state = thread["state"]?.string.map { " [\($0)]" } ?? ""
      let leftOff = HourInput.cleanedLabel(thread["left_off"]?.string, limit: 200)
      threads.append("- \(label)\(state)" + (leftOff.isEmpty ? "" : ": left off \(leftOff)"))
    }
    func cost() -> Int {
      TokenEstimate.estimate((lines + [summary] + threads).joined(separator: "\n"))
    }
    while cost() > hourTokens, !threads.isEmpty { threads.removeLast() }
    while cost() > hourTokens, HistoryText.width(summary) > 40 {
      summary = DigestValidator.clip(summary, width: HistoryText.width(summary) * 3 / 4)
    }
    if !summary.isEmpty { lines.append(summary) }
    return (lines + threads).joined(separator: "\n")
  }
}
