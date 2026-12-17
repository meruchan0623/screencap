import ScreencapCore
import SwiftUI

/// The selected activity: its screenshots, caption, thread, apps and sites, screen text and corrections.
struct InspectorView: View {
  @Bindable var model: AppModel
  let activity: Activity
  @State private var confirmDelete = false
  @State private var ocrExcerpt = ""
  @State private var ocrDocument: OCRDocument?
  @State private var textShown: Capture?

  var captures: [Capture] { model.captures(of: activity) }

  var selectedCapture: Capture? {
    let all = captures
    return all.first { $0.id == model.selectedCaptureID } ?? (all.isEmpty ? nil : all[all.count / 2])
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 0) {
        ExpandableScreenshot(model: model, capture: selectedCapture)
        filmstrip.padding(.top, 8)
        if let capture = selectedCapture { PlaceLink(model: model, capture: capture).padding(.top, 10) }
        Text(activity.captionText).font(.ui(15, .medium)).foregroundStyle(Theme.ink).padding(.top, 16)
          .fixedSize(horizontal: false, vertical: true)
        Text("\(clockText(activity.startAt))–\(clockText(activity.endAt)) · " + L10n.format("%ld captures", captures.count))
          .font(.ui(12.5)).foregroundStyle(Theme.ink5).monospacedDigit().padding(.top, 4)
        threadSection.padding(.top, 18)
        PeriodSection(model: model, at: selectedCapture?.at ?? activity.startAt).padding(.top, 18)
        appsSection.padding(.top, 18)
        textSection.padding(.top, 18)
        actions.padding(.top, 18)
      }
      .padding(.init(top: 20, leading: 24, bottom: 24, trailing: 24))
    }
    .confirmationDialog(L10n.text("Delete this activity?"), isPresented: $confirmDelete) {
      Button(L10n.format("Delete %ld captures", captures.count), role: .destructive) {
        let id = activity.id!
        model.selectedActivityID = nil
        model.perform { try $0.delete(activityID: id) }
      }
    } message: {
      Text(L10n.text("Its screenshots and text are removed from this Mac and from the backup."))
    }
    .sheet(item: $textShown) { capture in OCRTextModal(database: model.database, capture: capture) }
  }

  var filmstrip: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 6) {
      ForEach(captures.filter { !$0.isDuplicate }, id: \.id) { capture in
        Group {
          if let thumb = model.thumbURL(capture) {
            Screenshot(url: thumb, maxPixels: 200, cornerRadius: 7)
          } else {
            RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.wash)
              .overlay(Text(clockText(capture.at)).font(.mono(10)).foregroundStyle(Theme.ink4))
          }
        }
        .frame(width: 54, height: 34)
        .opacity(capture.id == selectedCapture?.id ? 1 : 0.55)
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(capture.id == selectedCapture?.id ? Theme.ink : .clear, lineWidth: 1.5))
        .onTapGesture { model.selectedCaptureID = capture.id }
      }
      }
    }
  }

  var threadSection: some View {
    VStack(alignment: .leading, spacing: 6) {
      SectionLabel(L10n.text("Thread"))
      HStack(spacing: 6) {
        ThreadChip(threadID: activity.threadID, title: model.threadName(of: activity))
        Menu {
          ForEach(model.threads.values.sorted { $0.lastSeenAt > $1.lastSeenAt }.prefix(30), id: \.id) { thread in
            Button(thread.name) { move(to: thread.id) }
          }
          Divider()
          Button(L10n.text("New thread")) { move(to: nil) }
        } label: {
          Text(L10n.text("Move…"))
        }
        .menuStyle(.button).buttonStyle(OutlinePillStyle()).fixedSize()
        .disabled(activity.caption == nil)
        .help(L10n.text(activity.caption == nil ? "Available once the activity is described" : "Move to another thread"))
        if activity.isThreadProvisional {
          Text(L10n.text("provisional")).font(.ui(11.5)).foregroundStyle(Theme.ink6)
        }
      }
    }
  }

  func move(to threadID: Int64?) {
    let id = activity.id!
    model.perform { try await $0.move(activityID: id, to: threadID) }
  }

  /// Where the activity happened, most time first; a site opens the page last seen there, an app opens the app.
  var appsSection: some View {
    let groups = Dictionary(grouping: captures) { $0.context.urlHost ?? $0.context.bundleID ?? $0.context.appName ?? "?" }
    let places = groups.map { key, items in (key: key, last: items.max { $0.at < $1.at }!, minutes: Double(items.count) * (model.settings.current.captureInterval / 60)) }
      .sorted { $0.minutes > $1.minutes }
      .prefix(5)
    return VStack(alignment: .leading, spacing: 2) {
      SectionLabel(L10n.text("Apps and sites"))
      ForEach(Array(places), id: \.key) { place in
        PlaceRow(model: model, capture: place.last, minutes: place.minutes)
      }
    }
  }

  /// The selected screenshot's text: a few lines under a picture (a text-only capture already shows them in its
  /// card), where it stands when there is none yet, and the whole text in a sheet, selectable and searchable.
  var textSection: some View {
    let capture = selectedCapture
    let hasFrame = capture.flatMap(model.frameURL) != nil
    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        SectionLabel(L10n.text("Text on screen"))
        Spacer()
        if let capture {
          Button(L10n.text("Show all text")) { textShown = capture }
            .buttonStyle(OutlinePillStyle())
            .help(L10n.text("Show the screen's text"))
        }
      }
      if hasFrame, !ocrExcerpt.isEmpty {
        Text(ocrExcerpt).font(.ui(12.5)).foregroundStyle(Theme.ink3).lineSpacing(2).textSelection(.enabled)
          .padding(.horizontal, 12).padding(.vertical, 10)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.wash))
      } else if let status = statusText {
        Text(status).font(.ui(12)).foregroundStyle(Theme.ink5)
      }
    }
    .task(id: capture?.id) {
      guard let id = capture?.id else {
        ocrExcerpt = ""
        ocrDocument = nil
        return
      }
      // A screenshot still being read gets its text when the helper is done.
      for _ in 0..<60 {
        let document = await CaptureOCRLoader.loadDocument(database: model.database, captureID: id)
        guard !Task.isCancelled else { return }
        ocrDocument = document
        let excerpt = document.lines.joined(separator: " · ")
        ocrExcerpt = excerpt.count > 700 ? String(excerpt.prefix(700)) + "…" : excerpt
        guard document.status == .pending else { return }
        try? await Task.sleep(for: .seconds(3))
      }
    }
  }

  private var statusText: String? {
    guard let document = ocrDocument else { return nil }
    switch document.status {
    case .pending: return L10n.text("Reading the screen's text…")
    case .failed: return L10n.text("The screen's text could not be read.")
    case .skipped where document.lines.isEmpty:
      return L10n.text("This screen's text wasn't read: it barely changed from the screen before.")
    case .text where document.lines.isEmpty: return L10n.text("No screen text captured.")
    default: return nil
    }
  }

  var actions: some View {
    HStack(spacing: 6) {
      Button(L10n.text("Split here")) {
        guard let id = activity.id, let capture = selectedCapture?.id else { return }
        model.perform { try $0.split(activityID: id, before: capture) }
      }
      .buttonStyle(PillStyle())
      .disabled(selectedCapture?.id == nil || selectedCapture?.id == activity.firstCaptureID)
      .help(L10n.text("End the activity before the selected screenshot"))
      Button(L10n.text("Not this thread")) {
        let id = activity.id!
        model.perform { try await $0.notThisThread(activityID: id) }
      }
      .buttonStyle(PillStyle())
      .disabled(activity.threadID == nil || activity.caption == nil)
      Spacer()
      Button(L10n.text("Delete")) { confirmDelete = true }.buttonStyle(PillStyle(destructive: true))
    }
  }
}

/// "This period": the summary of the hour holding the selected moment and of its stretch (leaf), where it was left
/// and the files and pages it touched, with a deeper rewrite (after an estimate) and deleting the summary.
struct PeriodSection: View {
  let model: AppModel
  let at: Double
  @State private var hour: PeriodDigestRow?
  @State private var estimate: (calls: Int, input: Int, output: Int)?
  @State private var estimating = false
  @State private var confirmRewrite = false
  @State private var confirmDelete = false

  var body: some View {
    Group {
      if let hour, hour.hasText {
        content(hour)
      } else if model.hasDigestModel {
        VStack(alignment: .leading, spacing: 6) {
          SectionLabel(L10n.text("This period"))
          Text(L10n.text(hour?.state == .running ? "This hour is being summarized…" : "This hour has no summary yet."))
            .font(.ui(12)).foregroundStyle(Theme.ink5)
        }
      }
    }
    .task(id: "\(at)-\(model.lastRefresh.timeIntervalSince1970)") {
      hour = (try? model.database.digests(level: .hour, from: at, to: at + 0.001))?.first
    }
  }

  func content(_ hour: PeriodDigestRow) -> some View {
    let body = hour.bodyObject
    let hourBody = body?["hour"] as? [String: Any]
    let leaf = (body?["leaves"] as? [[String: Any]])?.first { leaf in
      guard let start = leaf["start"] as? Double, let end = leaf["end"] as? Double else { return false }
      return start <= at && at < end
    }
    let leafTitle = (leaf?["title"] as? String).flatMap { $0.isEmpty || $0 == hour.title ? nil : $0 }
    let leafSummary = (leaf?["summary"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let leftOff = Self.leftOff(leaf: leaf, hour: hourBody)
    let artifacts = ((leaf?["artifacts"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }.filter { !$0.isEmpty }
    return VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 6) {
        SectionLabel(L10n.text("This period"))
        Spacer()
        Text("\(clockText(hour.startAt))–\(clockText(hour.endAt))").font(.mono(11)).foregroundStyle(Theme.ink5)
      }
      Text(hour.title ?? "").font(.ui(13.5, .medium)).foregroundStyle(Theme.ink2).fixedSize(horizontal: false, vertical: true)
      if let summary = hour.summary, !summary.isEmpty {
        Text(summary).font(.ui(12.5)).foregroundStyle(Theme.ink3).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
      }
      if leafTitle != nil || leafSummary != nil {
        VStack(alignment: .leading, spacing: 3) {
          if let leafTitle { Text(leafTitle).font(.ui(12.5, .medium)).foregroundStyle(Theme.ink2) }
          if let leafSummary { Text(leafSummary).font(.ui(12)).foregroundStyle(Theme.ink3).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.wash))
      }
      if !leftOff.isEmpty {
        Text(L10n.format("Left off: %@", leftOff.joined(separator: "; "))).font(.ui(12)).foregroundStyle(Theme.ink4)
          .fixedSize(horizontal: false, vertical: true)
      }
      if !artifacts.isEmpty {
        FlowLayout(spacing: 5) {
          ForEach(Array(artifacts.prefix(8).enumerated()), id: \.offset) { _, name in
            Text(name).font(.mono(11)).foregroundStyle(Theme.ink3).lineLimit(1).truncationMode(.middle)
              .padding(.horizontal, 8).frame(height: 22).background(Capsule().fill(Theme.wash))
          }
        }
      }
      Text(hour.isLocal ? L10n.text("Written on this Mac") : L10n.format("Written by %@", hour.model))
        .font(.ui(11.5)).foregroundStyle(Theme.ink6)
      HStack(spacing: 6) {
        Button(L10n.text(estimating ? "Estimating…" : "Rewrite with Detailed tier")) { askToRewrite(hour) }
          .buttonStyle(PillStyle())
          .disabled(!model.hasDigestModel || model.digests == nil || estimating || hour.state == .running)
          .help(L10n.text(model.hasDigestModel ? "Write this hour again with more of its text, after an estimate" : "Needs a model service, set up in Settings"))
        if hour.isLocal, model.hasDigestModel, model.digests != nil {
          Button(L10n.text("Analyse Again")) { model.digests?.reanalyze(hourStart: hour.startAt) }
            .buttonStyle(PillStyle())
            .disabled(hour.state == .running)
            .help(L10n.text("Ask the model service to write this hour's summary from what is left"))
        }
        Spacer()
        Button(L10n.text("Delete Summary")) { confirmDelete = true }.buttonStyle(PillStyle(destructive: true))
      }
      .padding(.top, 4)
    }
    .confirmationDialog(L10n.text("Rewrite this hour with the Detailed tier?"), isPresented: $confirmRewrite) {
      Button(L10n.text("Rewrite")) { model.digests?.deepen(hourStart: hour.startAt) }
    } message: {
      Text(estimateText)
    }
    .confirmationDialog(L10n.text("Delete this period's summary?"), isPresented: $confirmDelete) {
      Button(L10n.text("Delete Summary"), role: .destructive) {
        model.deleteDigests(from: hour.startAt, to: hour.endAt)
        self.hour = nil
      }
    } message: {
      Text(L10n.text("This hour's summary and the summary of its day are removed from this Mac and from the backup. The screenshots and the activity stay."))
    }
  }

  /// Where each thread of the stretch was left, else the hour's.
  static func leftOff(leaf: [String: Any]?, hour: [String: Any]?) -> [String] {
    func notes(_ threads: Any?) -> [String] {
      ((threads as? [[String: Any]]) ?? []).compactMap { $0["left_off"] as? String }.filter { !$0.isEmpty }
    }
    let own = notes(leaf?["threads"])
    return Array((own.isEmpty ? notes(hour?["threads"]) : own).prefix(3))
  }

  func askToRewrite(_ hour: PeriodDigestRow) {
    guard let digests = model.digests else { return }
    estimating = true
    Task {
      defer { estimating = false }
      if let found = try? await digests.digester.estimate(from: hour.startAt, to: hour.endAt, tier: .detailed) {
        estimate = (found.calls, found.inputTokens, found.outputTokens)
      } else {
        estimate = nil
      }
      confirmRewrite = true
    }
  }

  var estimateText: String {
    guard let estimate else { return L10n.text("The size of the call could not be estimated.") }
    let analysis = model.settings.current.analysis
    var text = L10n.format(
      "About %1$@ tokens in and %2$@ out, counted against the backfill budget, not today's.",
      tokenText(estimate.input), tokenText(estimate.output))
    if let cost = Pricing.costUSD(
      LLMUsage(uncached: estimate.input, output: estimate.output), inputPerMTok: analysis.inputPricePerMTok,
      outputPerMTok: analysis.outputPricePerMTok)
    {
      text += " " + L10n.format("About %@.", usdText(cost))
    }
    return text
  }
}

/// A token count as people read it: 950, 12k, 1.2M.
func tokenText(_ tokens: Int) -> String {
  switch tokens {
  case ..<1000: return "\(tokens)"
  case ..<1_000_000: return String(format: "%.1fk", Double(tokens) / 1000).replacingOccurrences(of: ".0k", with: "k")
  default: return String(format: "%.1fM", Double(tokens) / 1_000_000).replacingOccurrences(of: ".0M", with: "M")
  }
}

/// Dollars with as many places as a small amount needs: $0.004, $0.12, $3.40.
func usdText(_ amount: Double) -> String {
  if amount > 0, amount < 0.01 { return String(format: "$%.3f", amount) }
  return String(format: "$%.2f", amount)
}

/// The inspector's screenshot. Clicking it (or Space) shows it over the whole window; under the pointer a corner
/// button says so.
struct ExpandableScreenshot: View {
  let model: AppModel
  let capture: Capture?
  @State private var hovering = false
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    if let url = capture.flatMap(model.frameURL) {
      Screenshot(url: url, maxPixels: 1400, cornerRadius: 14)
        .aspectRatio(16.0 / 10.0, contentMode: .fit)
        .overlay(alignment: .topTrailing) {
          Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(Circle().fill(.black.opacity(0.55)))
            .padding(8)
            .opacity(hovering ? 1 : 0)
        }
        .animation(Theme.hover, value: hovering)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { withAnimation(reduceMotion ? nil : Theme.easeOut) { model.expand(capture) } }
        .help(L10n.text("Expand  Space"))
    } else if let capture {
      OCRTextCard(database: model.database, capture: capture, limit: 700, cornerRadius: 14, compact: false)
        .frame(minHeight: 120, maxHeight: 220)
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(reduceMotion ? nil : Theme.easeOut) { model.expand(capture) } }
        .help(L10n.text("Expand  Space"))
    }
  }
}

/// Opens what a capture showed: the page at its address, or else its app.
@MainActor
enum PlaceOpener {
  static func url(of capture: Capture) -> URL? {
    guard let host = capture.context.urlHost, !host.isEmpty else { return nil }
    let scheme = PlaceIcons.isPublic(host) ? "https" : "http"
    return URL(string: "\(scheme)://\(host)\(capture.context.urlPath ?? "")")
  }

  static func open(_ capture: Capture) {
    if let url = url(of: capture) {
      NSWorkspace.shared.open(url)
    } else if let bundleID = capture.context.bundleID, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
      NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }
  }
}

/// The page or app of the screenshot shown, one click from opening it.
struct PlaceLink: View {
  let model: AppModel
  let capture: Capture
  @State private var hovering = false

  var body: some View {
    let url = PlaceOpener.url(of: capture)
    HStack(spacing: 8) {
      PlaceIcon(icons: model.icons, place: place, app: capture.context.bundleID, size: 16)
      Text(url.map { ($0.host() ?? "") + $0.path() } ?? capture.context.appName ?? "")
        .font(.ui(12.5)).foregroundStyle(hovering ? Theme.ink : Theme.ink3).lineLimit(1).truncationMode(.middle)
      Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.ink5)
    }
    .padding(.horizontal, 10).frame(height: 28)
    .background(Capsule().fill(hovering ? Theme.washHover : Theme.wash))
    .animation(Theme.hover, value: hovering)
    .contentShape(Capsule())
    .onHover { hovering = $0 }
    .onTapGesture { PlaceOpener.open(capture) }
    .help(url == nil ? L10n.format("Open %@", capture.context.appName ?? L10n.text("the app")) : L10n.text("Open this page"))
  }

  var place: Place? {
    if let host = capture.context.urlHost, !host.isEmpty { return .site(host) }
    return capture.context.bundleID.map { .app($0) }
  }
}

/// One place of an activity: its icon, name and time; clicking opens it.
struct PlaceRow: View {
  let model: AppModel
  let capture: Capture
  let minutes: Double
  @State private var hovering = false

  var body: some View {
    let host = capture.context.urlHost.flatMap { $0.isEmpty ? nil : $0 }
    HStack(spacing: 9) {
      PlaceIcon(icons: model.icons, place: host.map { .site($0) } ?? capture.context.bundleID.map { .app($0) }, app: capture.context.bundleID, size: 18)
        .frame(width: 18, height: 18)
      Text(host ?? capture.context.appName ?? "?").font(.ui(13)).foregroundStyle(Theme.ink2).lineLimit(1)
      if hovering { Image(systemName: "arrow.up.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.ink5) }
      Spacer()
      Text(durationText(minutes)).font(.mono(11.5)).foregroundStyle(Theme.ink5)
    }
    .padding(.horizontal, 8).padding(.vertical, 5)
    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(hovering ? Theme.wash : .clear))
    .animation(Theme.hover, value: hovering)
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
    .onTapGesture { PlaceOpener.open(capture) }
    .padding(.horizontal, -8)
  }
}

