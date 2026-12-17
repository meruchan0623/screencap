import CryptoKit
import Foundation

/// Stable hashes for plans, digests and reference sets: the same input gives the same hex on every Mac and launch,
/// which Swift's `Hasher` does not.
enum HistoryHash {
  static func hex(_ text: String, bytes: Int = 32) -> String {
    SHA256.hash(data: Data(text.utf8)).prefix(bytes).map { String(format: "%02x", $0) }.joined()
  }

  /// FNV-1a, 64 bits, in hex: for the reference sets, which hash every word of an hour, where SHA-256's setup cost
  /// dominates. The salt keeps equal words of different hours from sharing a key.
  static func fnv(_ parts: String...) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for (index, part) in parts.enumerated() {
      if index > 0 {
        hash ^= 0x1F
        hash = hash &* 0x0000_0100_0000_01B3
      }
      for byte in part.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01B3
      }
    }
    let hex = String(hash, radix: 16)
    return String(repeating: "0", count: 16 - hex.count) + hex
  }
}

/// Text helpers shared by the planner, the renderer and the validator.
enum HistoryText {
  /// CJK ideographs, kana, Hangul and full-width forms: two columns wide, and about 1.2 characters per token.
  static func isWideScalar(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA960...0xA97F,
      0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x2FFFD,
      0x30000...0x3FFFD:
      true
    default: false
    }
  }

  static func isWide(_ character: Character) -> Bool {
    character.unicodeScalars.first.map(isWideScalar) ?? false
  }

  /// Display width: a wide character counts 2, anything else 1.
  static func width(_ text: String) -> Int {
    text.reduce(0) { $0 + (isWide($1) ? 2 : 1) }
  }

  /// Letters and digits only, lower case: "Foo-Bar.rs" and "foobar rs" compare equal.
  static func compact(_ text: String) -> String {
    String(String.UnicodeScalarView(text.lowercased().unicodeScalars.filter {
      CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
    }))
  }

  /// One line, whitespace runs collapsed.
  static func oneLine(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace || $0 == "\u{FFFC}" }).joined(separator: " ")
  }

  // MARK: Addresses

  /// `https://user:pw@Docs.Example.com:8443/a?token=…` and the like, with or without a scheme.
  nonisolated(unsafe) static let schemeURL =
    /(?i)\b(?:https?|ftp|wss?|file):\/\/(?:[^\s\/?#@"'<>]*@)?([^\s\/?#:"'<>]*)(?::\d+)?[^\s"'<>）」』】]*/
  /// A scheme-less address: any dotted host whose last label is letters (`shop.example.nl`, `wiki.corp.internal`), an
  /// IPv4 address or `localhost`, then an optional port, then a path, query or fragment. Group 1 is what came before
  /// (start, space, punctuation), group 2 the host. A host in the middle of a path (`Sources/App.bundle/Contents`)
  /// is left alone, as is Swift's optional chaining (`self.view?.frame`, `a.b ?? c`).
  nonisolated(unsafe) static let bareURL =
    /(?i)(^|[^\w\/\\.@-])((?:[a-z0-9-]+\.)+[a-z][a-z0-9-]*[a-z]|(?:\d{1,3}\.){3}\d{1,3}|localhost)(?::\d+)?(?:[\/#]|\?(?![.?!:\s)\]]|$))[^\s"'<>）」』】]*/
  /// A bare host with a well-known top-level domain and no path (`docs.example.com`), as the next-step check reads it.
  nonisolated(unsafe) static let knownHost =
    /(?i)\b(?:[a-z0-9-]+\.)+(?:com|org|net|io|dev|ai|app|cn|jp|kr|co|me|xyz|info|gov|edu|tech|cloud|so|gg|tv|ly|us|uk|de|fr|ru|hk|tw|sg|in|nl|ca|au|ch|es|it|se|br|eu|pl|be|at|dk|no|fi|nz|internal|local|lan|corp|test|example|site|page|online|live|top)\b/

  /// Whether `text` holds an address: a scheme form, a host with a path or query, or a well-known bare host.
  static func containsAddress(_ text: String) -> Bool {
    text.contains(schemeURL) || text.contains(bareURL) || text.contains(knownHost)
  }

  nonisolated(unsafe) static let markdownLink = /\[([^\]\n]{0,200})\]\([^)\n]{0,2000}\)/

  /// Every address in `text` reduced to its host, so a full address with `?token=` never leaves the Mac.
  static func hostsOnly(_ text: String) -> String {
    guard text.contains("/") || text.contains("?") || text.contains("#") else { return text }
    var result = text
    result.replace(markdownLink) { String($0.output.1) }
    result.replace(schemeURL) { $0.output.1.lowercased() }
    result.replace(bareURL) { $0.output.1 + $0.output.2.lowercased() }
    return result
  }
}

/// The stem of a window title that names the same work across edits (plan §6.2): `stableTitle` without
/// modification marks (`•`, `●`, `*`, `— Edited`) and without the app's own name at the end.
public enum TitleStem {
  nonisolated(unsafe) static let edited = /(?i)\s*[—–-]\s*(?:edited|modified|已编辑|已修改|編集済み)\s*$/
  nonisolated(unsafe) static let leadingMark = /^\s*(?:[•●◉*]\s*)+/
  nonisolated(unsafe) static let trailingMark = /(?:\s*[•●◉*])+\s*$/

  public static func stem(_ title: String?, appName: String?) -> String {
    var text = HistoryText.oneLine(ForegroundContext.stableTitle(title))
    text = text.replacing(leadingMark, with: "")
    for _ in 0..<2 {
      text = text.replacing(edited, with: "")
      text = text.replacing(trailingMark, with: "")
      if let app = appName?.trimmingCharacters(in: .whitespaces), !app.isEmpty {
        for separator in [" — ", " – ", " - ", " | "] {
          let suffix = separator + app
          if text.lowercased().hasSuffix(suffix.lowercased()) { text = String(text.dropLast(suffix.count)) }
        }
      }
    }
    // An unsaved mark next to a file name: `*main.rs`, `main.rs*`, `main.rs •`.
    let words = text.split(separator: " ", omittingEmptySubsequences: false).map { word -> Substring in
      var word = word
      while word.count > 1, word.last == "*" { word = word.dropLast() }
      while word.count > 1, word.first == "*" { word = word.dropFirst() }
      return word
    }
    return words.joined(separator: " ").trimmingCharacters(in: .whitespaces)
  }
}

/// Words for novelty: Latin words of three or more characters, and every pair of adjacent CJK characters, since a
/// run of Chinese has no spaces and `CaptureText.tokens` would read a whole sentence as one word.
public enum NoveltyTokens {
  public static func tokens(_ line: String) -> Set<String> {
    var result: Set<String> = []
    var word = ""
    var previousWide: Character?
    func flush() {
      if word.count >= 3 { result.insert(word) }
      word = ""
    }
    for character in line.lowercased() {
      if HistoryText.isWide(character), character.isLetter || character.isNumber {
        flush()
        if let previous = previousWide { result.insert(String([previous, character])) }
        previousWide = character
      } else if character.isLetter || character.isNumber || character == "_" {
        previousWide = nil
        word.append(character)
      } else {
        previousWide = nil
        flush()
      }
    }
    flush()
    return result
  }
}
