import Foundation

/// Hour and day digests written on the Mac from facts alone, in the style of `LocalWriter`: what the person had in
/// front and for how long. Used for the local tier, low-information hours, failures and over-budget hours, and in
/// the day call for hours not written by the model.
public enum LocalDigest {
  public static func hour(_ facts: HourFacts, plan: HourPlan, language: AppLanguage) -> ValidatedDigest {
    let chinese = LocalLanguage.isChinese(language)
    let apps = topApps(facts.apps)
    let title: String
    var summary: String
    if apps.isEmpty {
      title = chinese ? "离开" : "Away"
      summary = chinese ? "这个小时几乎没有使用电脑。" : "Hardly used the computer this hour."
    } else {
      let names = apps.prefix(3).map(\.name)
      title = DigestValidator.clip(LocalText.list(names, chinese: chinese), width: 80)
      let detail = apps.prefix(3).map { chinese ? "\($0.name)（\($0.minutes) 分钟）" : "\($0.name) (\($0.minutes) min)" }
      let active = Int(facts.activeMinutes.rounded())
      summary =
        chinese
        ? "活跃 \(active) 分钟，主要在 " + LocalText.list(detail, chinese: true) + "。"
        : "Active \(active) min, mostly in " + LocalText.list(detail, chinese: false) + "."
      let away = Int(facts.awayMinutes.rounded())
      if away >= 5 { summary += chinese ? "离开 \(away) 分钟。" : " Away \(away) min." }
    }
    let leaves = leafBodies(facts, plan: plan, chinese: chinese)
    let body: JSONValue = .object([
      (
        "hour",
        .object([
          ("title", .string(title)), ("summary", .string(summary)), ("active_minutes", .number(facts.activeMinutes)),
          ("away_minutes", .number(facts.awayMinutes)), ("blocked_minutes", .number(facts.blockedMinutes)),
          ("apps", .array(apps.map { .object([("name", .string($0.name)), ("minutes", .number(Double($0.minutes)))]) })),
          ("threads", .array([])), ("outcomes", .array([])), ("open", .array([])),
        ])
      ),
      ("leaves", .array(plan.leaves.compactMap { leaves[$0.id] })),
      ("confidence", .string("low")),
    ])
    return ValidatedDigest(title: title, summary: summary, body: body, confidence: "low")
  }

  public static func day(_ hours: [DigestRecordView], language: AppLanguage) -> ValidatedDigest {
    let chinese = LocalLanguage.isChinese(language)
    var titles: [String] = []
    for hour in hours.sorted(by: { $0.start < $1.start }) {
      let title = HourInput.cleanedLabel(hour.title, limit: 80)
      if !title.isEmpty, !titles.contains(title) { titles.append(title) }
    }
    let separator = chinese ? "；" : "; "
    let headline: String
    let summary: String
    if titles.isEmpty {
      headline = chinese ? "没有记录" : "Nothing recorded"
      summary = chinese ? "这一天没有记录到活动。" : "No activity was recorded this day."
    } else {
      headline = DigestValidator.clip(titles.prefix(3).joined(separator: separator), width: 120)
      summary = DigestValidator.clip(
        (chinese ? "记录了 \(hours.count) 个小时：" : "\(hours.count) hours recorded: ") + titles.joined(separator: separator)
          + (chinese ? "。" : "."), width: 800)
    }
    let body: JSONValue = .object([
      ("headline", .string(headline)), ("summary", .string(summary)), ("threads", .array([])), ("open_loops", .array([])),
    ])
    return ValidatedDigest(title: headline, summary: summary, body: body, confidence: "low")
  }

  /// Apps by minutes, those of a minute or more.
  static func topApps(_ apps: [String: Double]) -> [(name: String, minutes: Int)] {
    apps.map { (name: HourInput.cleanedLabel($0.key, limit: 40), minutes: Int($0.value.rounded())) }
      .filter { $0.minutes >= 1 && !$0.name.isEmpty }
      .sorted { $0.minutes == $1.minutes ? $0.name < $1.name : $0.minutes > $1.minutes }
  }

  /// A template body per leaf: its main app and window, and its apps with minutes.
  static func leafBodies(_ facts: HourFacts, plan: HourPlan, chinese: Bool) -> [String: JSONValue] {
    var result: [String: JSONValue] = [:]
    for leaf in plan.leaves {
      let segments = plan.segments.filter { $0.leafID == leaf.id }
      var seconds: [String: Double] = [:]
      for segment in segments { seconds[segment.appName ?? segment.bundleID ?? "?", default: 0] += segment.seconds }
      let main = segments.max { $0.seconds == $1.seconds ? $0.id > $1.id : $0.seconds < $1.seconds }
      let app = HourInput.cleanedLabel(main?.appName ?? main?.bundleID ?? "?", limit: 40)
      let stem = HourInput.cleanedLabel(TitleStem.stem(main?.title, appName: main?.appName), limit: 60)
      let title = DigestValidator.clip(stem.isEmpty || stem == app ? app : "\(app) · \(stem)", width: 60)
      let parts = topApps(seconds.mapValues { $0 / 60 }).prefix(3).map { chinese ? "\($0.name) \($0.minutes) 分钟" : "\($0.name) \($0.minutes) min" }
      let summary = parts.isEmpty ? title : LocalText.list(Array(parts), chinese: chinese)
      result[leaf.id] = .object([
        ("id", .string(leaf.id)), ("start", .number(leaf.start)), ("end", .number(leaf.end)), ("title", .string(title)),
        ("summary", .string(summary)), ("threads", .array([])), ("artifacts", .array([])), ("people", .array([])),
        ("activities", .array([])), ("local", .bool(true)),
      ])
    }
    return result
  }
}
