import CoreGraphics
import Foundation

/// One element of an app's accessibility tree, as `AXTextReader` reads it: only what turning it into text needs.
public struct AXNode: Sendable, Hashable {
  public var role: String
  public var subrole: String?
  public var title: String?
  /// The element's value when it is text (a number or a checkbox state is left out).
  public var value: String?
  public var description: String?
  /// In global screen points with a top-left origin, as `AXPosition` and `AXSize` give it; nil when unknown.
  public var frame: CGRect?
  public var children: [AXNode]

  public init(
    role: String, subrole: String? = nil, title: String? = nil, value: String? = nil, description: String? = nil,
    frame: CGRect? = nil, children: [AXNode] = []
  ) {
    self.role = role
    self.subrole = subrole
    self.title = title
    self.value = value
    self.description = description
    self.frame = frame
    self.children = children
  }
}

/// What one accessibility read of the focused window gave: its text lines, and what the read cost.
public struct AXCapture: Sendable, Hashable {
  public var lines: [String]
  /// Elements visited.
  public var nodes: Int
  public var milliseconds: Int
  /// The read stopped at its element or time budget, so the window may hold more text.
  public var isTruncated: Bool

  public init(lines: [String], nodes: Int = 0, milliseconds: Int = 0, isTruncated: Bool = false) {
    self.lines = lines
    self.nodes = nodes
    self.milliseconds = milliseconds
    self.isTruncated = isTruncated
  }

  /// Text worth keeping: more than a few words. A window whose tree is bare (an Electron app without its tree, a
  /// canvas) gives a handful of labels that OCR reads anyway.
  public var isUseful: Bool { lines.reduce(0) { $0 + $1.count } >= 20 }
}

/// Turns the focused window's accessibility tree into the lines a person reads, the way Codex's history pruned its
/// trees: window chrome (menus, toolbars, scroll bars, buttons) is skipped, password fields are never read, text
/// runs that sit side by side (a sentence split by a link) are joined into one line, repeats are dropped, and
/// elements outside the visible part of the window are left out.
///
/// Accessibility text is exact where OCR guesses (CJK, identifiers, addresses) but sees only what apps expose; OCR
/// still reads every frame for canvases, images, video and remote screens (`CaptureText.merged`).
public enum AXText {
  /// Elements that are chrome, not content, and whose subtrees are not read.
  public static let skippedRoles: Set<String> = [
    "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem", "AXToolbar", "AXScrollBar", "AXSplitter", "AXValueIndicator",
    "AXGrowArea", "AXImage", "AXBusyIndicator", "AXProgressIndicator", "AXRuler", "AXRulerMarker", "AXHandle",
    "AXColorWell", "AXSlider", "AXIncrementor", "AXDisclosureTriangle", "AXButton", "AXRadioButton", "AXCheckBox",
    "AXPopUpButton", "AXMenuButton", "AXDateField", "AXTimeField", "AXLevelIndicator", "AXRelevanceIndicator",
    "AXDockItem", "AXMatte", "AXSystemWide",
  ]
  /// Elements whose own text is content.
  static let textRoles: Set<String> = ["AXStaticText", "AXTextField", "AXTextArea", "AXComboBox", "AXHeading", "AXLink", "AXCell"]
  /// Text that flows inside a line: a sentence split by a link or by styling is one line.
  static let inlineRoles: Set<String> = ["AXStaticText", "AXLink"]
  static let secureMarkers = ["password", "passcode", "passwd", "pin code", "密码", "口令", "验证码", "密碼"]

  /// The most text kept per window, and per line.
  public static let maxCharacters = 12_000
  public static let maxLineCharacters = 1_000

  /// A password field, or a field labelled as one, whose value is never read.
  public static func isSecure(role: String, subrole: String?, title: String? = nil, description: String? = nil) -> Bool {
    if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return true }
    guard role == "AXTextField" || role == "AXComboBox" else { return false }
    let label = [title, description].compactMap { $0?.lowercased() }.joined(separator: " ")
    return secureMarkers.contains { label.contains($0) }
  }

  /// Whether a subtree is not read at all.
  public static func isSkipped(role: String, subrole: String?) -> Bool {
    skippedRoles.contains(role) || isSecure(role: role, subrole: subrole)
  }

  /// An element with a known size that lies outside the visible rectangle. Zero-size containers are kept: web
  /// groups often report no size while their children have one.
  public static func isOffscreen(_ frame: CGRect?, visible: CGRect?) -> Bool {
    guard let frame, let visible, frame.width > 0, frame.height > 0 else { return false }
    return !frame.intersects(visible)
  }

  /// Whether the reader should fetch this element's text value (static text, fields and text areas).
  public static func readsValue(role: String) -> Bool {
    ["AXStaticText", "AXTextField", "AXTextArea", "AXComboBox", "AXCell", "AXHeading"].contains(role)
  }

  /// Whether the reader should descend into the element: leaves of text have no children worth the call.
  public static func readsChildren(role: String) -> Bool {
    role != "AXStaticText" && role != "AXTextField" && role != "AXTextArea" && role != "AXComboBox"
  }

  /// The window's text in reading order, without chrome, repeats or anything outside `visible`.
  public static func lines(from root: AXNode, visible: CGRect? = nil) -> [String] {
    var output: [String] = []
    var seen = Set<String>()
    var total = 0
    func emit(_ line: String) {
      let clean = normalize(line)
      guard !clean.isEmpty, total < maxCharacters else { return }
      let clipped = String(clean.prefix(maxLineCharacters))
      guard seen.insert(clipped.lowercased()).inserted else { return }
      output.append(clipped)
      total += clipped.count
    }
    // The window's title is the capture's own; its title bar's copy of it is not window text.
    if let title = root.title.map(normalize), !title.isEmpty { seen.insert(title.lowercased()) }
    for line in render(root, visible: visible, isRoot: true).lines { emit(line) }
    return output
  }

  /// A rendered subtree: its finished lines, or one inline fragment that joins its neighbours, with where the
  /// fragment sits when known.
  struct Rendered {
    var lines: [String] = []
    var inline: String?
    var frame: CGRect?
  }

  /// A frame with a size; zero-size frames say nothing about where text is.
  static func sized(_ frame: CGRect?) -> CGRect? {
    guard let frame, frame.width > 0, frame.height > 0 else { return nil }
    return frame
  }

  /// Two text runs on one visual line: their vertical extents overlap. A run unplaced is taken to continue the line.
  static func sameLine(_ a: CGRect?, _ b: CGRect?) -> Bool {
    guard let a, let b else { return true }
    return min(a.maxY, b.maxY) - max(a.minY, b.minY) > 0
  }

  static func render(_ node: AXNode, visible: CGRect?, isRoot: Bool = false) -> Rendered {
    if isSkipped(role: node.role, subrole: node.subrole) || isOffscreen(node.frame, visible: visible) { return Rendered() }
    if isSecure(role: node.role, subrole: node.subrole, title: node.title, description: node.description) { return Rendered() }
    let own = isRoot ? nil : ownText(node)
    let isInline = inlineRoles.contains(node.role)
    if node.children.isEmpty {
      guard let own else { return Rendered() }
      return isInline ? Rendered(inline: own, frame: sized(node.frame)) : Rendered(lines: [own])
    }
    var lines: [String] = []
    var buffer = ""
    var bufferFrame: CGRect?
    func flush() {
      if !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines.append(buffer) }
      buffer = ""
      bufferFrame = nil
    }
    for child in node.children {
      let rendered = render(child, visible: visible)
      if let fragment = rendered.inline {
        // Labels stacked one under another (a form, a sidebar) are lines of their own; runs of one sentence share
        // a line, or wrap onto the next from the line they end on.
        if !buffer.isEmpty, !sameLine(bufferFrame, rendered.frame) { flush() }
        buffer = join(buffer, fragment)
        bufferFrame = rendered.frame ?? bufferFrame
      } else if !rendered.lines.isEmpty {
        flush()
        lines += rendered.lines
      }
    }
    // A link or text run whose children are text is itself one fragment of its parent's line.
    if isInline, lines.isEmpty {
      let text = buffer.isEmpty ? (own ?? "") : buffer
      return text.isEmpty ? Rendered() : Rendered(inline: text, frame: sized(node.frame) ?? bufferFrame)
    }
    flush()
    // A field or heading with children (a web text box) still has its own value; it goes first.
    if let own, textRoles.contains(node.role), !lines.contains(where: { $0.contains(own) }) { lines.insert(own, at: 0) }
    return Rendered(lines: lines)
  }

  /// The element's own text: the value of text, or the title (description for links and headings without one).
  static func ownText(_ node: AXNode) -> String? {
    func nonEmpty(_ text: String?) -> String? {
      guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
      return text
    }
    switch node.role {
    case "AXStaticText", "AXTextField", "AXTextArea", "AXComboBox":
      return nonEmpty(node.value) ?? (node.role == "AXStaticText" ? nonEmpty(node.title) ?? nonEmpty(node.description) : nil)
    case "AXHeading", "AXLink", "AXCell":
      return nonEmpty(node.title) ?? nonEmpty(node.value) ?? nonEmpty(node.description)
    default:
      return nil
    }
  }

  /// Joins two text runs: with nothing between when either side already has a space or the boundary is CJK, with
  /// one space otherwise.
  static func join(_ a: String, _ b: String) -> String {
    guard let last = a.last, let first = b.first else { return a + b }
    if last.isWhitespace || first.isWhitespace || isCJK(last) || isCJK(first) || ".,;:!?)]}，。；：！？、）】」』".contains(first) {
      return a + b
    }
    return a + " " + b
  }

  static func isCJK(_ character: Character) -> Bool {
    character.unicodeScalars.contains { scalar in
      switch scalar.value {
      case 0x2E80...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x2FA1F: true
      default: false
      }
    }
  }

  /// One line: whitespace runs (newlines included) become one space.
  static func normalize(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace || $0 == "\u{FFFC}" }).joined(separator: " ")
  }
}

extension CaptureText {
  /// A capture's text for a person: the app's own text (exact) first, then the lines OCR read that the app's text
  /// does not cover (a canvas, an image, another window, the menu bar). Without accessibility text it is
  /// `screenLines`.
  public static func merged(ocr: [OCRLine], ax: [String]) -> [String] {
    let screen = screenLines(ocr)
    guard !ax.isEmpty else { return screen }
    return ax + ocrOnly(screen, coveredBy: ax)
  }

  /// `merged` for the models and agents: as `readingOrder`, without the menu bar and one- and two-character lines.
  public static func mergedReadingOrder(ocr: [OCRLine], ax: [String]) -> [String] {
    let ordered = readingOrder(ocr)
    let exact = ax.filter { $0.trimmingCharacters(in: .whitespaces).count > 2 }
    guard !exact.isEmpty else { return ordered }
    return exact + ocrOnly(ordered, coveredBy: exact)
  }

  /// The first `limit` characters of the merged text in reading order.
  public static func excerpt(ocr: [OCRLine], ax: [String], limit: Int) -> String {
    String(mergedReadingOrder(ocr: ocr, ax: ax).joined(separator: " · ").prefix(limit))
  }

  /// The full-text index's body: every word once from either source.
  public static func searchBody(ocr: [OCRLine], ax: [String]) -> String {
    let lines = ocr.map(\.text)
    guard !ax.isEmpty else { return lines.joined(separator: " ") }
    return (ax + ocrOnly(lines, coveredBy: ax)).joined(separator: " ")
  }

  /// OCR lines whose text the accessibility lines do not already hold. OCR misreads a character here and there, so a
  /// line counts as covered when most of its character pairs occur in the accessibility text.
  static func ocrOnly(_ lines: [String], coveredBy ax: [String]) -> [String] {
    let corpus = ax.map(compact).joined(separator: "\n")
    let pairs = Set(bigrams(corpus))
    return lines.filter { line in
      let key = compact(line)
      guard !key.isEmpty else { return false }
      if key.count <= 3 { return !corpus.contains(key) }
      let own = bigrams(key)
      let hits = own.filter(pairs.contains).count
      return Double(hits) / Double(max(own.count, 1)) < 0.7
    }
  }

  /// Lower case without spaces or punctuation, so "Foo bar," and "foobar" compare equal.
  static func compact(_ text: String) -> String {
    String(text.lowercased().filter { $0.isLetter || $0.isNumber })
  }

  static func bigrams(_ text: String) -> [String] {
    let characters = Array(text)
    guard characters.count >= 2 else { return characters.isEmpty ? [] : [String(characters)] }
    return (0..<(characters.count - 1)).map { String(characters[$0...($0 + 1)]) }
  }
}
