import ScreencapCore
import SwiftUI

/// Settings for understanding: text-only mode, and the person's own model service for period summaries (plan §13.2).
/// Off by default: nothing goes to a model until it is turned on, and without one Screencap sorts the day on this
/// Mac with on-device rules. The key lives in the Keychain and is never shown back; the host shown is the host
/// requests go to, since the app ignores `SCREENCAP_ANALYSIS_*`.
struct ModelsSection: View {
  let model: AppModel
  @Binding var analysis: AnalysisSettings
  @Binding var textOnly: Bool
  let language: AppLanguage
  @State private var keyText = ""
  @State private var hasKey = AnalysisEndpoint.storedKey() != nil
  @State private var keyMessage: String?
  @State private var testing = false
  @State private var report: ProbeReport?
  @State private var today: SpendTotals?
  @State private var month: SpendTotals?
  @State private var status: DigestStatus?
  @State private var summaryCount = 0
  @State private var backfillDays = 3
  @State private var backfillEstimate: (calls: Int, input: Int, output: Int)?
  @State private var estimating = false
  @State private var confirmBackfill = false
  @State private var confirmDeleteAll = false
  @State private var confirmTurnOff = false
  @State private var previewing = false
  @State private var previewText: String?
  @State private var previewMessage: String?

  private let environmentIgnored = AnalysisEndpoint.environmentOverrides(ProcessInfo.processInfo.environment)

  var body: some View {
    Section(L10n.text("Understanding", language: language)) {
      Toggle(L10n.text("Text-only mode: keep no screenshots, only screen text", language: language), isOn: $textOnly)
      caption(
        "Each screenshot is deleted from this Mac once its text is read, and no screenshot goes to any model. Window titles, sites and screen text go to your model service only while period analysis is on, with keys and card numbers masked.")
      if let problem = model.understanding?.lastError {
        Text(L10n.format("Last problem: %@", problem, language: language)).font(.caption).foregroundStyle(.red)
      }
    }
    Section(L10n.text("Period analysis", language: language)) {
      Toggle(L10n.text("Summarize my hours and days with my own model service", language: language), isOn: enabledBinding)
      if !analysis.enabled || !isConfigured {
        caption("Without a model service, Screencap sorts the day on this Mac with on-device rules: capture, search and the day's threads work as before.")
      }
      if environmentIgnored {
        Text(L10n.text("SCREENCAP_ANALYSIS_* environment variables are set. The app ignores them; only the command line reads them.", language: language))
          .font(.caption).foregroundStyle(.orange)
      }
      if analysis.enabled { service }
    }
    .confirmationDialog(L10n.text("Turn off period analysis?", language: language), isPresented: $confirmTurnOff) {
      Button(L10n.text("Turn Off and Delete Summaries", language: language), role: .destructive) {
        analysis.enabled = false
        deleteAll()
      }
      Button(L10n.text("Turn Off, Keep Summaries", language: language)) { analysis.enabled = false }
    } message: {
      Text(L10n.format("%ld summaries are on this Mac. Nothing more goes to the model service either way.", summaryCount, language: language))
    }
    if analysis.enabled {
      summaries
      upkeep
    }
  }

  // MARK: The service

  @ViewBuilder private var service: some View {
    caption(consent)
    Picker(L10n.text("Service", language: language), selection: presetBinding) {
      ForEach(AnalysisPreset.allCases, id: \.self) { Text(Self.presetTitle($0, language: language)).tag($0) }
    }
    Picker(L10n.text("Protocol", language: language), selection: $analysis.protocolKind) {
      ForEach(LLMProtocol.allCases, id: \.self) { Text(Self.protocolTitle($0)).tag($0) }
    }
    TextField(L10n.text("Address", language: language), text: $analysis.baseURL, prompt: Text("https://llm.example.com/v1"))
      .autocorrectionDisabled()
    if let problem = addressProblem {
      Text(problem).font(.caption).foregroundStyle(.orange)
    }
    TextField(L10n.text("Model", language: language), text: $analysis.model, prompt: Text(L10n.text("As the service names it", language: language)))
      .autocorrectionDisabled()
    HStack {
      SecureField(L10n.text(hasKey ? "Key saved in the Keychain" : "API key", language: language), text: $keyText)
      Button(L10n.text("Save", language: language), action: saveKey).disabled(keyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
      if hasKey {
        Button(L10n.text("Remove", language: language), action: removeKey)
      }
    }
    caption(
      isLocalAddress
        ? "A service on this Mac may need no key."
        : "The key is kept in the Keychain and shown nowhere. A new key, or removing it, takes effect with the next call.")
    if let keyMessage { Text(keyMessage).font(.caption).foregroundStyle(.secondary) }
    HStack {
      Button(L10n.text(testing ? "Testing…" : "Test connection", language: language), action: testConnection)
        .disabled(testing || !isConfigured)
      Spacer()
      Text(readyLine).font(.caption).foregroundStyle(isConfigured ? Color.secondary : Color.orange).lineLimit(2)
    }
    HStack {
      Button(L10n.text(previewing ? "Preparing…" : "Preview what's sent", language: language), action: previewSent)
        .disabled(previewing || model.digests == nil || !isConfigured)
      if let previewMessage { Text(previewMessage).font(.caption).foregroundStyle(.secondary) }
    }
    .sheet(isPresented: Binding(get: { previewText != nil }, set: { if !$0 { previewText = nil } })) {
      VStack(alignment: .leading, spacing: 10) {
        Text(L10n.text("What the last hour's call would send", language: language)).font(.headline)
        ScrollView {
          Text(previewText ?? "").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        HStack {
          Spacer()
          Button(L10n.text("Close", language: language)) { previewText = nil }.keyboardShortcut(.defaultAction)
        }
      }
      .padding(16).frame(minWidth: 560, minHeight: 420)
    }
    if let report {
      VStack(alignment: .leading, spacing: 3) {
        ForEach(Array(report.steps.enumerated()), id: \.offset) { _, step in
          HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: step.passed ? "checkmark.circle.fill" : "xmark.circle").foregroundStyle(step.passed ? Color.green : Color.secondary)
            Text(step.name).font(.caption)
            if !step.note.isEmpty { Text(step.note).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
          }
        }
        Text(report.message).font(.caption).foregroundStyle(report.ok ? Color.secondary : Color.red)
      }
    }
  }

  /// What turning it on sends, and where (plan §13.2): per tier, to the resolved host, under that service's terms.
  private var consent: String {
    let host = resolvedHost ?? L10n.text("the service you enter", language: language)
    return L10n.format(
      "Once an hour, Screencap sends that hour's window titles, sites (the host only), the screen text it has not sent before and the commands you typed to %1$@, with keys and card numbers masked and excluded apps and sites left out; once a day it sends the hours' summaries. %2$@ %1$@'s own data-retention terms apply. Summaries stay on this Mac for %3$ld days (hours) and %4$ld days (days).",
      host, tierSends(analysis.tier), analysis.hourRetentionDays, analysis.dayRetentionDays, language: language)
  }

  private func tierSends(_ tier: DigestTier) -> String {
    let english =
      switch tier {
      case .local: "The Local tier sends nothing and writes summaries on this Mac."
      case .lean: "Lean sends up to about 1,500 tokens of new text an hour."
      case .standard: "Standard sends up to about 8,000 tokens of new text an hour."
      case .detailed: "Detailed sends up to about 16,000 tokens of new text an hour and, if you allow it, a few screenshots."
      }
    return L10n.text(english, language: language)
  }

  // MARK: Summaries: tier, budget, privacy, retention

  @ViewBuilder private var summaries: some View {
    Section(L10n.text("Summaries", language: language)) {
      Picker(L10n.text("Tier", language: language), selection: $analysis.tier) {
        ForEach(DigestTier.allCases, id: \.self) { Text(Self.tierTitle($0, language: language)).tag($0) }
      }
      .pickerStyle(.segmented)
      caption(estimateLine(analysis.tier))
      LabeledContent(L10n.text("Daily token limit", language: language)) {
        TextField("", value: $analysis.dailyTokenCap, format: .number).multilineTextAlignment(.trailing).frame(width: 120)
      }
      LabeledContent(L10n.text("Daily dollar limit", language: language)) {
        TextField("", value: $analysis.dailyUSDCap, format: .number, prompt: Text(L10n.text("None", language: language)))
          .multilineTextAlignment(.trailing).frame(width: 120)
      }
      LabeledContent(L10n.text("Price per million input tokens ($)", language: language)) {
        TextField("", value: $analysis.inputPricePerMTok, format: .number, prompt: Text("0.10")).multilineTextAlignment(.trailing).frame(width: 120)
      }
      LabeledContent(L10n.text("Price per million output tokens ($)", language: language)) {
        TextField("", value: $analysis.outputPricePerMTok, format: .number, prompt: Text("0.50")).multilineTextAlignment(.trailing).frame(width: 120)
      }
      caption(
        "At 80% of a limit the next hours use a lower tier, at 90% the lowest; at the limit hours are written on this Mac until midnight and sent the next day.")
      Toggle(L10n.text("Send a few screenshots (Detailed only)", language: language), isOn: $analysis.sendsImages)
        .disabled(analysis.tier != .detailed || textOnly)
      caption(
        textOnly
          ? "Off in text-only mode: no screenshot goes to any model."
          : "At most one per stretch and 20 a day, only screens whose text was read and holds little, and never one with a masked key or card number.")
      Picker(L10n.text("Chat apps", language: language), selection: $analysis.chatPolicy) {
        Text(L10n.text("Recommended", language: language)).tag(ChatPolicy.recommended)
        Text(L10n.text("Full text", language: language)).tag(ChatPolicy.fullText)
      }
      caption(
        analysis.chatPolicy == .recommended
          ? "Personal chats go by their name only, work chats by the text needed for their topic. A service on this Mac reads the full text."
          : "Chat apps' screen text goes to the service in full.")
      Picker(L10n.text("Keep hour summaries", language: language), selection: $analysis.hourRetentionDays) {
        ForEach(Self.options([30, 90, 180, 365], with: analysis.hourRetentionDays), id: \.self) { Text(daysText($0)).tag($0) }
      }
      Picker(L10n.text("Keep day summaries", language: language), selection: $analysis.dayRetentionDays) {
        ForEach(Self.options([90, 365, 730], with: analysis.dayRetentionDays), id: \.self) { Text(daysText($0)).tag($0) }
      }
      Toggle(L10n.text("Rewrite captions written on this Mac", language: language), isOn: $analysis.rewritesCaptions)
      caption("The hourly call also rewrites the titles and captions of that hour's activities that on-device rules wrote, at about 40 tokens each.")
      Toggle(L10n.text("Analyse again after Forget", language: language), isOn: $analysis.reanalyzeAfterForget)
      caption("Off: an hour whose summary is forgotten is written again on this Mac from what is left.")
    }
  }

  // MARK: Usage, status, backfill, deleting

  @ViewBuilder private var upkeep: some View {
    Section(L10n.text("Usage", language: language)) {
      LabeledContent(L10n.text("Today", language: language), value: today.map(spendText) ?? "–")
      LabeledContent(L10n.text("This month", language: language), value: month.map(spendText) ?? "–")
      if let line = statusLine {
        Text(line).font(.caption).foregroundStyle(.secondary)
      }
      if let error = model.digests?.lastError ?? status?.lastError {
        Text(L10n.format("Last problem: %@", error, language: language)).font(.caption).foregroundStyle(.red)
      }
      HStack {
        Stepper(L10n.format("Backfill the last %ld days", backfillDays, language: language), value: $backfillDays, in: 1...14)
        Spacer()
        Button(L10n.text(estimating ? "Estimating…" : "Backfill…", language: language), action: estimateBackfill)
          .disabled(estimating || model.digests == nil || !isConfigured)
      }
      caption("The last 24 hours are summarized when the service is first set up; earlier days only when you ask, after an estimate.")
      HStack {
        Spacer()
        Button(L10n.text("Delete All Summaries…", language: language)) { confirmDeleteAll = true }
          .disabled(summaryCount == 0)
      }
    }
    .task(id: "\(analysis.tier)-\(model.lastRefresh.timeIntervalSince1970)") { await loadUsage() }
    .confirmationDialog(L10n.text("Backfill these days?", language: language), isPresented: $confirmBackfill) {
      Button(L10n.text("Backfill", language: language)) { model.digests?.backfill(days: backfillDays) }
    } message: {
      Text(backfillText)
    }
    .confirmationDialog(L10n.text("Delete all summaries?", language: language), isPresented: $confirmDeleteAll) {
      Button(L10n.format("Delete %ld Summaries", summaryCount, language: language), role: .destructive, action: deleteAll)
    } message: {
      Text(L10n.text("Every hour and day summary is removed from this Mac and from the backup. Screenshots, activities and threads stay.", language: language))
    }
  }

  // MARK: Helpers

  private func caption(_ english: String) -> some View {
    Text(L10n.text(english, language: language)).font(.caption).foregroundStyle(.secondary)
  }

  private var enabledBinding: Binding<Bool> {
    Binding(
      get: { analysis.enabled },
      set: { on in
        if !on, summaryCount > 0 { confirmTurnOff = true } else { analysis.enabled = on }
      })
  }

  /// Picking a service fills in its protocol and address; Custom keeps what is there.
  private var presetBinding: Binding<AnalysisPreset> {
    Binding(
      get: { analysis.preset },
      set: { preset in
        analysis.preset = preset
        guard preset != .custom else { return }
        analysis.protocolKind = preset.defaultProtocol
        analysis.baseURL = preset.defaultBaseURL
      })
  }

  private var isConfigured: Bool { analysis.isConfigured(environment: nil, key: { hasKey ? AnalysisEndpoint.storedKey() : nil }) }

  private var normalizedBase: URL? { LLMEndpoint.normalizedBase(analysis.baseURL, kind: analysis.protocolKind) }

  private var resolvedHost: String? {
    guard let host = normalizedBase?.host(), !host.isEmpty else { return nil }
    return host
  }

  private var isLocalAddress: Bool {
    LLMEndpoint(kind: analysis.protocolKind, baseURL: analysis.baseURL, model: "m", apiKey: nil)?.isLocal ?? false
  }

  private var addressProblem: String? {
    let trimmed = analysis.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    guard LLMEndpoint(kind: analysis.protocolKind, baseURL: trimmed, model: "m", apiKey: nil) == nil else { return nil }
    return L10n.text("Use an https:// address. Plain http works only for a service on this Mac (localhost).", language: language)
  }

  /// Ready, or what is missing.
  private var readyLine: String {
    if isConfigured {
      return L10n.format("Sends to %1$@ · %2$@", resolvedHost ?? "", analysis.model, language: language)
    }
    let english =
      if analysis.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || addressProblem != nil { "Enter the service's address." }
      else if analysis.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { "Enter a model." }
      else { "Save the service's API key." }
    return L10n.text(english, language: language)
  }

  private var statusLine: String? {
    if model.digests?.isRunning == true { return L10n.text("Writing summaries…", language: language) }
    guard let status = model.digests?.status ?? status else { return nil }
    var parts: [String] = []
    if let through = status.summarizedThrough {
      parts.append(L10n.format("Summarized through %@", through.formattedClockDay(language), language: language))
    }
    switch status.state {
    case "behind": parts.append(L10n.text("catching up", language: language))
    case "failing": parts.append(L10n.text("the service is failing; hours wait and are retried", language: language))
    case "budget": parts.append(L10n.text("today's limit is reached; hours are written on this Mac until midnight", language: language))
    default: break
    }
    if status.stale > 0 { parts.append(L10n.format("%ld to update", status.stale, language: language)) }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  private func estimateLine(_ tier: DigestTier) -> String {
    // Plan §9.1: eight active hours and three day calls; ±50%, before any cache discount.
    let table: [DigestTier: (calls: Int, input: Int, output: Int)] = [
      .local: (0, 0, 0), .lean: (11, 50_000, 8_000), .standard: (11, 95_000, 20_000), .detailed: (11, 120_000, 32_000),
    ]
    let row = table[tier] ?? (0, 0, 0)
    guard row.calls > 0 else { return L10n.text("No calls: every summary is written on this Mac from a template.", language: language) }
    var line = L10n.format(
      "About %1$ld calls, %2$@ tokens in and %3$@ out on a day of eight active hours (±50%%).", row.calls, tokenText(row.input),
      tokenText(row.output), language: language)
    if let cost = Pricing.costUSD(
      LLMUsage(uncached: row.input, output: row.output), inputPerMTok: analysis.inputPricePerMTok, outputPerMTok: analysis.outputPricePerMTok)
    {
      line += " " + L10n.format("About %@ a day.", usdText(cost), language: language)
    }
    return line
  }

  private func spendText(_ totals: SpendTotals) -> String {
    var text = L10n.format(
      "%1$@ tokens in (%2$@ cached), %3$@ out · %4$ld calls", tokenText(totals.input + totals.cacheRead + totals.cacheWrite),
      tokenText(totals.cacheRead), tokenText(totals.output), totals.calls, language: language)
    if totals.costUSD > 0 { text += " · " + usdText(totals.costUSD) }
    if totals.unknownCalls > 0 { text += " · " + L10n.format("%ld interrupted", totals.unknownCalls, language: language) }
    return text
  }

  private var backfillText: String {
    guard let estimate = backfillEstimate else { return L10n.text("The size of the backfill could not be estimated.", language: language) }
    var text = L10n.format(
      "About %1$ld calls, %2$@ tokens in and %3$@ out, counted against the backfill budget, not today's.", estimate.calls,
      tokenText(estimate.input), tokenText(estimate.output), language: language)
    if let cost = Pricing.costUSD(
      LLMUsage(uncached: estimate.input, output: estimate.output), inputPerMTok: analysis.inputPricePerMTok,
      outputPerMTok: analysis.outputPricePerMTok)
    {
      text += " " + L10n.format("About %@.", usdText(cost), language: language)
    }
    return text
  }

  private func daysText(_ days: Int) -> String {
    days % 365 == 0 ? L10n.format("%ld years", days / 365, language: language) : L10n.format("%ld days", days, language: language)
  }

  static func options(_ base: [Int], with current: Int) -> [Int] {
    base.contains(current) ? base : (base + [current]).sorted()
  }

  static func presetTitle(_ preset: AnalysisPreset, language: AppLanguage) -> String {
    switch preset {
    case .openAI: "OpenAI"
    case .anthropic: "Anthropic"
    case .gemini: "Google Gemini"
    case .deepSeek: "DeepSeek"
    case .kimi: "Kimi (Moonshot)"
    case .zhipu: L10n.text("Zhipu GLM", language: language)
    case .ollama: "Ollama"
    case .lmStudio: "LM Studio"
    case .custom: L10n.text("Custom", language: language)
    }
  }

  static func protocolTitle(_ kind: LLMProtocol) -> String {
    switch kind {
    case .chatCompletions: "OpenAI Chat Completions"
    case .responses: "OpenAI Responses"
    case .anthropicMessages: "Anthropic Messages"
    case .gemini: "Google Gemini"
    }
  }

  static func tierTitle(_ tier: DigestTier, language: AppLanguage) -> String {
    let english =
      switch tier {
      case .local: "Local"
      case .lean: "Lean"
      case .standard: "Standard"
      case .detailed: "Detailed"
      }
    return L10n.text(english, language: language)
  }

  // MARK: Actions

  private func saveKey() {
    let key = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { return }
    keyText = ""
    guard Keychain.write(Data(key.utf8), for: .analysisKey) else {
      keyMessage = L10n.text("The Keychain refused the key; nothing was saved.", language: language)
      return
    }
    hasKey = true
    report = nil
    keyMessage = L10n.text("Saved in the Keychain.", language: language)
    model.digests?.poke()
  }

  private func removeKey() {
    _ = Keychain.delete(.analysisKey)
    hasKey = AnalysisEndpoint.storedKey() != nil
    report = nil
    keyMessage = L10n.text("Removed from the Keychain. Without a key, a remote service is not asked.", language: language)
    model.digests?.poke()
  }

  private func testConnection() {
    testing = true
    report = nil
    Task {
      defer { testing = false }
      if let digests = model.digests {
        report = await digests.testConnection()
      } else if let endpoint = AnalysisEndpoint.resolve(analysis, environment: nil, key: { AnalysisEndpoint.storedKey() }) {
        // No digester (a snapshot store): probe directly and keep what was learned.
        let found = await CapabilityProbe.run(endpoint: endpoint)
        if found.ok, let capabilities = found.capabilities { analysis.capabilities = capabilities }
        report = found
      }
    }
  }

  /// Builds the last ended hour's input in memory and shows it; nothing is written to disk or logged.
  private func previewSent() {
    guard let digests = model.digests else { return }
    previewing = true
    previewMessage = nil
    let database = model.database
    let now = Date().timeIntervalSince1970
    let currentHour = HourClock.hour(containing: now, tz: .current).start
    Task {
      defer { previewing = false }
      let last = await Task.detached(priority: .utility) {
        (try? database.focusedCaptures(from: currentHour - 7 * 86_400, to: currentHour))?.map(\.at).max()
      }.value
      guard let last else {
        previewMessage = L10n.text("No hour with captures to preview yet.", language: language)
        return
      }
      let start = HourClock.hour(containing: last, tz: .current).start
      do {
        let input = try await digests.digester.preview(hourStart: start)
        let user = input.parts.compactMap { part -> String? in
          if case .text(let text) = part { return text }
          return nil
        }.joined(separator: "\n\n")
        let images = input.parts.filter { if case .image = $0 { true } else { false } }.count
        previewText = [
          L10n.format("Images: %1$ld · about %2$ld tokens", images, input.estimatedTokens, language: language),
          "--- system ---", input.system, "--- input ---", user,
        ].joined(separator: "\n\n")
      } catch {
        previewMessage = L10n.text("The preview could not be built.", language: language)
      }
    }
  }

  private func estimateBackfill() {
    guard let digests = model.digests else { return }
    estimating = true
    let now = Date().timeIntervalSince1970
    let days = backfillDays
    let tier = analysis.tier == .local ? DigestTier.standard : analysis.tier
    Task {
      defer { estimating = false }
      if let found = try? await digests.digester.estimate(from: now - Double(days) * 86_400, to: now, tier: tier) {
        backfillEstimate = (found.calls, found.inputTokens, found.outputTokens)
      } else {
        backfillEstimate = nil
      }
      confirmBackfill = true
    }
  }

  private func deleteAll() {
    if let digests = model.digests {
      digests.deleteAllDigests()
    } else {
      _ = try? model.database.deleteAllDigests()
    }
    summaryCount = 0
    model.loadDigests()
  }

  private func loadUsage() async {
    let database = model.database
    let analysis = analysis
    let configured = isConfigured
    let now = Date().timeIntervalSince1970
    let found = await Task.detached(priority: .utility) { () -> (SpendTotals?, SpendTotals?, DigestStatus?, Int) in
      let clock = TimeFormatter()
      let todayKey = clock.day(now)
      let monthStart = Calendar.current.dateInterval(of: .month, for: Date(timeIntervalSince1970: now))?.start.timeIntervalSince1970 ?? now
      let today = try? database.spend(day: todayKey)
      let month = try? database.spend(fromDay: clock.day(monthStart), toDay: todayKey)
      let status = try? DigestStatusReader.status(database: database, analysis: analysis, configured: configured, now: now, tz: .current)
      let count = (try? database.digests(level: nil, from: 0, to: now + 86_400 * 2))?.count ?? 0
      return (today, month, status, count)
    }.value
    (today, month, status, summaryCount) = found
  }
}

extension Double {
  /// "14:30" today, else "Dec 16, 14:30".
  fileprivate func formattedClockDay(_ language: AppLanguage) -> String {
    let date = Date(timeIntervalSince1970: self)
    let locale = L10n.locale(for: language)
    if Calendar.current.isDateInToday(date) { return date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale)) }
    return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(locale))
  }
}
