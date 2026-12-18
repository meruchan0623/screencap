import ScreencapCore
import SwiftUI

/// Settings' Storage pane: text-only mode, and how long screenshots, screen text and summaries stay on this Mac.
/// The hourly pass (`CaptureRetention`) reads these values again each time, so a change applies within the hour.
struct RetentionSection: View {
  @Binding var retention: RetentionSettings
  @Binding var analysis: AnalysisSettings
  @Binding var textOnly: Bool
  let language: AppLanguage
  /// The store whose screenshots are measured; without one the pane shows no size.
  let location: StoreLocation?
  /// What screenshots were just lowered to because screen text was set shorter, so the pane can say why.
  @State private var loweredTo: Int?
  @State private var screenshotBytes: Int64?

  static let screenshotChoices = [1, 3, 7, 14, 30, 60, 90]
  static let textChoices = [7, 14, 30, 60, 90, 180, 365]
  static let hourSummaryChoices = [30, 90, 180, 365]
  static let daySummaryChoices = [90, 365, 730]

  init(
    retention: Binding<RetentionSettings>, analysis: Binding<AnalysisSettings>, textOnly: Binding<Bool>, language: AppLanguage,
    location: StoreLocation? = nil
  ) {
    _retention = retention
    _analysis = analysis
    _textOnly = textOnly
    self.language = language
    self.location = location
  }

  var body: some View {
    Section(L10n.text("Text-only mode", language: language)) {
      Toggle(L10n.text("Keep no screenshots", language: language), isOn: $textOnly)
      caption(
        L10n.text(
          "Each screenshot is deleted as soon as its text is read, and none is sent to a model. Search still finds what was on screen by its text.",
          language: language))
    }
    Section(L10n.text("How long to keep", language: language)) {
      Picker(L10n.text("Screenshots", language: language), selection: screenshotDays) {
        ForEach(Self.options(screenshotLimit, with: retention.effectiveScreenshotDays), id: \.self) { Text(daysText($0)).tag($0) }
      }
      .disabled(textOnly)
      caption(screenshotNote)
      Picker(L10n.text("Screen text", language: language), selection: textDays) {
        ForEach(Self.options(Self.textChoices, with: retention.effectiveTextDays), id: \.self) { Text(daysText($0)).tag($0) }
      }
      caption(
        L10n.text(
          "Older captures are deleted for good: their screen text, screenshot and search entry. Activities and threads are always kept.",
          language: language))
      Picker(L10n.text("Hour summaries", language: language), selection: $analysis.hourRetentionDays) {
        ForEach(Self.options(Self.hourSummaryChoices, with: analysis.hourRetentionDays), id: \.self) { Text(daysText($0)).tag($0) }
      }
      Picker(L10n.text("Day summaries", language: language), selection: $analysis.dayRetentionDays) {
        ForEach(Self.options(Self.daySummaryChoices, with: analysis.dayRetentionDays), id: \.self) { Text(daysText($0)).tag($0) }
      }
      caption(
        L10n.text(
          "Older summaries are deleted. Deleting screenshots or screen text never deletes a summary.", language: language))
      if location != nil {
        LabeledContent(
          L10n.text("Screenshots take up", language: language),
          value: screenshotBytes.map(Self.size)
            ?? L10n.text("Counting…", language: language))
      }
      caption(
        L10n.text(
          "Screencap deletes about once an hour. Your backup's history follows within a week, but screenshots already uploaded stay in your storage.", language: language))
    }
    .task(id: location) { await measure() }
  }

  // MARK: Rules

  /// Screenshot choices up to the screen-text days: a picture cannot be kept longer than its capture.
  private var screenshotLimit: [Int] {
    Self.screenshotChoices.filter { $0 <= retention.effectiveTextDays }
  }

  private var screenshotDays: Binding<Int> {
    Binding(
      get: { retention.effectiveScreenshotDays },
      set: { days in
        retention.screenshotDays = days
        loweredTo = nil
      })
  }

  /// Setting screen text shorter takes screenshots down with it, and the note under screenshots says so.
  private var textDays: Binding<Int> {
    Binding(
      get: { retention.effectiveTextDays },
      set: { days in
        retention.textDays = days
        if retention.screenshotDays > days {
          retention.screenshotDays = days
          loweredTo = days
        } else {
          loweredTo = nil
        }
      })
  }

  private var screenshotNote: String {
    if textOnly {
      return L10n.format(
        "Text-only mode is on, so new screenshots are not kept. Ones saved earlier are deleted after %@.",
        daysText(retention.effectiveScreenshotDays), language: language)
    }
    if let loweredTo {
      return L10n.format(
        "Changed to %@ along with screen text: a screenshot can't be kept longer than its text.", daysText(loweredTo),
        language: language)
    }
    let base = L10n.text(
      "Older screenshots are deleted. Their screen text stays, so search still finds those moments; only the picture is gone.",
      language: language)
    guard retention.effectiveTextDays < (Self.screenshotChoices.last ?? 0) else { return base }
    // Chinese sentences run on without a space between them.
    return base + (L10n.isChinese(language) ? "" : " ")
      + L10n.text("To keep screenshots longer, keep screen text longer first.", language: language)
  }

  // MARK: Helpers

  private func measure() async {
    guard let location else { return }
    let bytes = await Task.detached(priority: .utility) { Retention.screenshotBytes(location: location) }.value
    screenshotBytes = bytes
  }

  /// "0 KB" rather than the formatter's English "Zero KB", which shows untranslated in Chinese.
  static func size(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowsNonnumericFormatting = false
    return formatter.string(fromByteCount: bytes)
  }

  private func caption(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
  }

  private func daysText(_ days: Int) -> String {
    if days == 1 { return L10n.text("1 day", language: language) }
    if days == 365 { return L10n.text("1 year", language: language) }
    if days % 365 == 0 { return L10n.format("%ld years", days / 365, language: language) }
    return L10n.format("%ld days", days, language: language)
  }

  /// The choices, with a value saved outside them (by hand, or by an older build) kept so the picker can show it.
  static func options(_ base: [Int], with current: Int) -> [Int] {
    base.contains(current) ? base : (base + [current]).sorted()
  }
}
