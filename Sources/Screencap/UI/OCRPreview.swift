import AppKit
import ScreencapCore
import SwiftUI

extension Notification.Name {
  /// Posted with a capture id as the object: read that failed capture's stored frame again (`CaptureEngine`).
  static let ocrRetryRequested = Notification.Name("ScreencapOCRRetryRequested")
}

/// What a capture's screen text looks like right now, for the text views below.
struct OCRDocument: Equatable, Sendable {
  enum Status: Equatable, Sendable {
    /// Text was read (it may be empty: a screen with no words).
    case text
    /// Waiting for the OCR helper.
    case pending
    /// The helper could not read it; `canRetry` when the frame is still stored.
    case failed(canRetry: Bool)
    /// Kept as evidence without reading its text; `lines` may hold the last read text on that display instead.
    case skipped
    /// No such capture (deleted).
    case missing
  }

  var status: Status
  /// The screen's lines: the app's own accessibility text first (`exactCount` lines), then what OCR read beyond it.
  var lines: [String] = []
  /// How many of `lines` came from the app's accessibility text rather than OCR.
  var exactCount = 0
  /// The capture whose text this is: the capture itself, the frame it duplicates, or for a skipped capture the last
  /// one read on its display.
  var sourceID: String?
  /// When the text was read from another capture than the one shown (a skipped capture), that capture's time.
  var borrowedFrom: Double?

  var fullText: String { lines.joined(separator: "\n") }
}

/// Loads OCR text for a capture off the main thread and formats it with `CaptureText`.
enum CaptureOCRLoader {
  static func loadExcerpt(database: AppDatabase, captureID: String, limit: Int) async -> String {
    await Task.detached(priority: .userInitiated) {
      let text = (try? database.screenText(captureID: captureID)) ?? (ocr: [], ax: [])
      return CaptureText.excerpt(ocr: text.ocr, ax: text.ax, limit: limit)
    }.value
  }

  static func loadFullText(database: AppDatabase, captureID: String, limit: Int? = 6000) async -> String {
    let document = await loadDocument(database: database, captureID: captureID)
    let joined = document.fullText
    guard let limit, joined.count > limit else { return joined }
    return String(joined.prefix(limit)) + "…"
  }

  /// The capture's text and where it stands: read, waiting, failed, or never read. Duplicates use the text of the
  /// frame they repeat.
  static func loadDocument(database: AppDatabase, captureID: String) async -> OCRDocument {
    await Task.detached(priority: .userInitiated) { document(database: database, captureID: captureID) }.value
  }

  static func document(database: AppDatabase, captureID: String) -> OCRDocument {
    guard let source = try? database.ocrSource(captureID: captureID) else { return OCRDocument(status: .missing) }
    /// The app's text (exact) and OCR's lines beyond it, without repeats (`CaptureText.merged`).
    func text(of id: String) -> (lines: [String], exact: Int) {
      let text = (try? database.screenText(captureID: id)) ?? (ocr: [], ax: [])
      return (CaptureText.merged(ocr: text.ocr, ax: text.ax), text.ax.count)
    }
    let own = text(of: source.id)
    switch source.ocrState {
    case .done:
      return OCRDocument(status: .text, lines: own.lines, exactCount: own.exact, sourceID: source.id)
    case .pending:
      // The app's text is there at once; OCR adds to it when the helper is done.
      return OCRDocument(status: .pending, lines: own.lines, exactCount: own.exact, sourceID: source.id)
    case .failed:
      let canRetry = source.framePath != nil
      // Lost for good: show what the same window showed nearest in time, marked as borrowed.
      if own.lines.isEmpty, !canRetry, let read = try? database.nearestReadCapture(sameWindowAs: source) {
        let borrowed = text(of: read.id)
        if !borrowed.lines.isEmpty {
          return OCRDocument(
            status: .failed(canRetry: false), lines: borrowed.lines, exactCount: borrowed.exact, sourceID: read.id,
            borrowedFrom: read.at)
        }
      }
      return OCRDocument(status: .failed(canRetry: canRetry), lines: own.lines, exactCount: own.exact, sourceID: source.id)
    case .notNeeded:
      // A duplicate whose original is gone: whatever text is stored under it.
      return OCRDocument(status: own.lines.isEmpty ? .skipped : .text, lines: own.lines, exactCount: own.exact, sourceID: source.id)
    case .skipped:
      // OCR skipped a screen that barely changed, but the app's text was read with it.
      if !own.lines.isEmpty { return OCRDocument(status: .text, lines: own.lines, exactCount: own.exact, sourceID: source.id) }
      guard let read = try? database.lastReadCapture(displayID: source.displayID, atOrBefore: source.at) else {
        return OCRDocument(status: .skipped, sourceID: source.id)
      }
      let borrowed = text(of: read.id)
      return OCRDocument(status: .skipped, lines: borrowed.lines, exactCount: borrowed.exact, sourceID: read.id, borrowedFrom: read.at)
    }
  }
}

/// Compact 1–2 line OCR text preview shown below capture metadata when a screenshot is present.
struct OCRPreviewText: View {
  let database: AppDatabase
  let captureID: String?
  var limit: Int = 160
  var lineLimit: Int = 2
  var font: Font = .ui(11.5)
  var color: Color = Theme.ink4
  @State private var text = ""

  var body: some View {
    Group {
      if !text.isEmpty {
        Text(text)
          .font(font)
          .foregroundStyle(color)
          .lineLimit(lineLimit)
          .multilineTextAlignment(.leading)
      }
    }
    .task(id: captureID) {
      guard let captureID else {
        text = ""
        return
      }
      text = await CaptureOCRLoader.loadExcerpt(database: database, captureID: captureID, limit: limit)
    }
  }
}

/// Readable OCR text card rendered inside the frame area when `frameURL == nil` (text-only mode).
struct OCRTextCard: View {
  let database: AppDatabase
  let capture: Capture?
  var limit: Int = 420
  var cornerRadius: CGFloat = 10
  var compact: Bool = false
  @State private var text = ""
  @State private var document: OCRDocument?
  @State private var loadedID: String?

  var body: some View {
    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
      .fill(Theme.wash)
      .overlay(alignment: .topLeading) {
        if !text.isEmpty {
          VStack(alignment: .leading, spacing: compact ? 3 : 6) {
            if !compact {
              HStack(spacing: 5) {
                Image(systemName: "text.alignleft")
                  .font(.system(size: 10, weight: .medium))
                Text(L10n.text("Text only"))
                  .font(.ui(10.5, .medium))
              }
              .foregroundStyle(Theme.ink5)
            }
            Text(text)
              .font(.ui(compact ? 11 : 12))
              .foregroundStyle(Theme.ink3)
              .lineSpacing(compact ? 1.5 : 2.5)
              .multilineTextAlignment(.leading)
              .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
          }
          .padding(compact ? 9 : 12)
        } else if loadedID == capture?.id {
          VStack(spacing: 4) {
            Image(systemName: statusSymbol)
              .font(.system(size: compact ? 13 : 16, weight: .regular))
            if !compact {
              Text(statusLine)
                .font(.ui(11.5))
                .lineLimit(2)
                .multilineTextAlignment(.center)
            }
          }
          .foregroundStyle(Theme.ink5)
          .padding(10)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
      .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Theme.hairline))
      .task(id: capture?.id) {
        guard let id = capture?.id else {
          text = ""
          document = nil
          loadedID = nil
          return
        }
        // A capture still being read gets its text when the helper is done.
        for _ in 0..<60 {
          let loaded = await CaptureOCRLoader.loadDocument(database: database, captureID: id)
          guard !Task.isCancelled else { return }
          document = loaded
          let excerpt = loaded.lines.joined(separator: " · ")
          text = excerpt.count > limit ? String(excerpt.prefix(limit)) + "…" : excerpt
          loadedID = id
          guard loaded.status == .pending else { return }
          try? await Task.sleep(for: .seconds(3))
        }
      }
  }

  private var statusSymbol: String {
    switch document?.status {
    case .pending: "hourglass"
    case .failed: "exclamationmark.triangle"
    default: "text.alignleft"
    }
  }

  private var statusLine: String {
    switch document?.status {
    case .pending: return L10n.text("Reading the screen's text…")
    case .failed: return L10n.text("The screen's text could not be read.")
    default: return capture?.context.windowTitle ?? capture?.context.appName ?? L10n.text("No screen text")
    }
  }
}

/// The screen text of one capture, whole: every line in reading order, selectable, with a filter that keeps the
/// lines containing a phrase, Copy, and what to do when there is no text yet (reading, failed: Retry).
struct OCRTextViewer: View {
  let database: AppDatabase
  let captureID: String?
  var fontSize: CGFloat = 12.5
  /// Whether the filter field shows (it needs room).
  var showsFilter = true
  @State private var document: OCRDocument?
  @State private var loadedID: String?
  @State private var filter = ""
  @State private var copied = false
  @State private var reload = 0

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      if showsFilter, !(document?.lines.isEmpty ?? true) { filterBar }
      ScrollView {
        content
          .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
    .task(id: "\(captureID ?? "")#\(reload)") { await load() }
    .onChange(of: captureID) {
      filter = ""
      copied = false
    }
  }

  /// The copy button, for a header beside a title.
  var copyButton: some View {
    Button(copied ? L10n.text("Copied") : L10n.text("Copy")) {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(document?.fullText ?? "", forType: .string)
      copied = true
    }
    .buttonStyle(OutlinePillStyle())
    .disabled(document?.lines.isEmpty ?? true)
  }

  private var filterBar: some View {
    HStack(spacing: 6) {
      Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.ink5)
      TextField(L10n.text("Find in text"), text: $filter)
        .textFieldStyle(.plain)
        .font(.ui(12.5))
      if !filter.isEmpty {
        Text(L10n.format("%ld of %ld lines", matchingLines.count, document?.lines.count ?? 0))
          .font(.ui(11.5)).foregroundStyle(Theme.ink5).monospacedDigit()
        Button {
          filter = ""
        } label: {
          Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(Theme.ink5)
        }
        .buttonStyle(.plain)
      }
      copyButton
    }
    .padding(.leading, 10)
    .frame(height: 30)
    .background(Capsule().fill(Theme.wash))
  }

  private var query: String { filter.trimmingCharacters(in: .whitespaces) }

  private var matchingLines: [String] {
    guard let lines = document?.lines else { return [] }
    guard !query.isEmpty else { return lines }
    return lines.filter { $0.localizedCaseInsensitiveContains(query) }
  }

  /// The shown lines as one selectable text, the phrase marked where it occurs.
  private var attributedText: AttributedString {
    let lines = matchingLines
    var result = AttributedString(lines.joined(separator: "\n"))
    guard !query.isEmpty else { return result }
    var searchStart = result.startIndex
    while searchStart < result.endIndex,
      let range = result[searchStart...].range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
    {
      result[range].backgroundColor = Color.yellow.opacity(0.45)
      result[range].foregroundColor = Theme.ink
      searchStart = range.upperBound
    }
    return result
  }

  @ViewBuilder private var content: some View {
    if let document, loadedID == captureID {
      VStack(alignment: .leading, spacing: 10) {
        if let note = note(document) {
          Text(note).font(.ui(11.5)).foregroundStyle(Theme.ink5)
        }
        if !document.lines.isEmpty {
          if matchingLines.isEmpty {
            Text(L10n.text("No line contains this text."))
              .font(.ui(fontSize)).foregroundStyle(Theme.ink5).padding(.top, 8)
          } else {
            Text(attributedText)
              .font(.ui(fontSize))
              .foregroundStyle(Theme.ink2)
              .lineSpacing(3.5)
              .textSelection(.enabled)
              .fixedSize(horizontal: false, vertical: true)
          }
        } else {
          emptyState(document)
        }
      }
      .padding(.vertical, 2)
    } else {
      ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 24)
    }
  }

  private func note(_ document: OCRDocument) -> String? {
    if document.status == .skipped, let at = document.borrowedFrom, !document.lines.isEmpty {
      return L10n.format("This screen's text wasn't read because it barely changed; showing the text read at %@.", clockText(at))
    }
    if case .failed = document.status, let at = document.borrowedFrom, !document.lines.isEmpty {
      return L10n.format("This screen's text could not be read; showing the same window's text read at %@.", clockText(at))
    }
    guard document.exactCount > 0 else { return nil }
    let extra = document.lines.count - document.exactCount
    if document.status == .pending { return L10n.text("Text from the app itself. The screenshot's text is still being read.") }
    return extra > 0
      ? L10n.format("Text from the app itself, then %ld more lines read from the screenshot.", extra)
      : L10n.text("Text from the app itself.")
  }

  @ViewBuilder private func emptyState(_ document: OCRDocument) -> some View {
    VStack(spacing: 10) {
      switch document.status {
      case .pending:
        ProgressView().controlSize(.small)
        Text(L10n.text("Reading the screen's text…"))
      case .failed(let canRetry):
        Image(systemName: "exclamationmark.triangle").font(.system(size: 15))
        Text(
          canRetry
            ? L10n.text("The screen's text could not be read.")
            : L10n.text("The screen's text could not be read, and no screenshot was kept to read it again."))
          .multilineTextAlignment(.center)
        if canRetry, let id = document.sourceID {
          Button(L10n.text("Try again")) {
            NotificationCenter.default.post(name: .ocrRetryRequested, object: id)
            self.document?.status = .pending
            Task {
              try? await Task.sleep(for: .milliseconds(300))
              reload += 1
            }
          }
          .buttonStyle(PillStyle())
        }
      case .skipped:
        Text(L10n.text("This screen's text wasn't read: it barely changed from the screen before."))
          .multilineTextAlignment(.center)
      case .missing:
        Text(L10n.text("This capture is no longer stored."))
      case .text:
        Text(L10n.text("No screen text captured."))
      }
    }
    .font(.ui(fontSize))
    .foregroundStyle(Theme.ink5)
    .frame(maxWidth: .infinity)
    .padding(.vertical, 28)
  }

  private func load() async {
    copied = false
    guard let captureID else {
      document = nil
      loadedID = nil
      return
    }
    // Poll while the helper still has the frame queued, for up to about five minutes.
    for _ in 0..<100 {
      let loaded = await CaptureOCRLoader.loadDocument(database: database, captureID: captureID)
      guard !Task.isCancelled else { return }
      document = loaded
      loadedID = captureID
      guard loaded.status == .pending else { return }
      try? await Task.sleep(for: .seconds(3))
      guard !Task.isCancelled else { return }
    }
  }
}

/// Full-size hero OCR text surface for Lightbox and CanvasViewer when `frameURL == nil`.
struct OCRTextHero: View {
  let database: AppDatabase
  let captureID: String?
  var title: String?
  var subtitle: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 8) {
        Image(systemName: "text.alignleft")
          .font(.system(size: 12, weight: .medium))
          .foregroundStyle(Theme.ink4)
        Text(L10n.text("Text only"))
          .font(.ui(12, .medium))
          .foregroundStyle(Theme.ink4)
        if let title, !title.isEmpty {
          Text("·").foregroundStyle(Theme.ink6)
          Text(title).font(.ui(12, .medium)).foregroundStyle(Theme.ink2).lineLimit(1)
        }
        if let subtitle, !subtitle.isEmpty {
          Text(subtitle).font(.ui(12)).foregroundStyle(Theme.ink5).lineLimit(1)
        }
        Spacer()
      }
      Divider().overlay(Theme.hairline)
      OCRTextViewer(database: database, captureID: captureID, fontSize: 13)
    }
    .padding(20)
    .frame(maxWidth: 760, maxHeight: .infinity)
    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.page))
    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline))
    .shadow(color: .black.opacity(0.08), radius: 16, y: 6)
    .padding(.vertical, 12)
  }
}

/// Side drawer showing OCR text alongside a screenshot in Lightbox and CanvasViewer.
struct OCRTextDrawer: View {
  let database: AppDatabase
  let captureID: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(L10n.text("Text on screen"))
        .font(.ui(12.5, .medium))
        .foregroundStyle(Theme.ink2)
      OCRTextViewer(database: database, captureID: captureID)
    }
    .padding(14)
    .frame(width: 340)
    .frame(maxHeight: .infinity, alignment: .topLeading)
    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.page))
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline))
  }
}

/// Compact, narrow-bordered modal showing full selectable OCR text for a capture.
struct OCRTextModal: View {
  let database: AppDatabase
  let capture: Capture
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Text(clockText(capture.at))
          .font(.mono(12))
          .foregroundStyle(Theme.ink4)
        if let app = capture.context.appName, !app.isEmpty {
          Text(app)
            .font(.ui(12, .medium))
            .foregroundStyle(Theme.ink2)
            .lineLimit(1)
        }
        if let title = capture.context.windowTitle, !title.isEmpty {
          Text(title)
            .font(.ui(12))
            .foregroundStyle(Theme.ink5)
            .lineLimit(1)
        }
        Spacer(minLength: 8)
        RoundIconButton(systemName: "xmark", size: 22) { dismiss() }
          .keyboardShortcut(.cancelAction)
          .help(L10n.text("Close  Esc"))
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 8)
      Divider().overlay(Theme.hairline)
      OCRTextViewer(database: database, captureID: capture.id)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
    .frame(minWidth: 480, idealWidth: 580, maxWidth: 760, minHeight: 300, idealHeight: 440, maxHeight: 640)
    .background(Theme.page)
  }
}
