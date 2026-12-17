import Foundation
import GRDB

/// How text goes into the search index (`captureSearch`) and how queries are matched against it.
///
/// SQLite's `unicode61` tokenizer splits words at spaces and punctuation, which Chinese and Japanese do not use: a
/// run of ideographs would be one long word, so 周四 could not be found inside 张三周四开会. Each CJK character is
/// therefore stored as a word of its own, set apart by zero-width spaces (`separator`), and a query's CJK text is
/// matched as a phrase of consecutive characters: any substring matches, from one character up. Latin text is
/// stored and matched as before, as whole words by prefix, so English search and ranking do not change.
///
/// Compared with FTS5's `trigram` tokenizer, this finds one- and two-character queries (most Chinese words) through
/// the index instead of a scan, and the index is smaller (measured on 20,000 synthetic captures of mixed text:
/// 136 MB against 234 MB for trigram, 138 MB for plain `unicode61`, whose CJK runs each made a word of their own).
/// The cost: characters separated by a space or punctuation on screen still count as consecutive.
public enum SearchText {
  /// Set between CJK characters in indexed text. Unicode61 treats it as a separator; it is invisible, and removed
  /// from whatever the index gives back (`displayed`).
  static let separator: Unicode.Scalar = "\u{200B}"

  /// `text` as it is stored in the index: every CJK character a word of its own.
  public static func indexed(_ text: String) -> String {
    var out = String.UnicodeScalarView()
    out.reserveCapacity(text.unicodeScalars.count)
    var previous: Unicode.Scalar?
    for scalar in text.unicodeScalars where scalar != separator {
      if let previous, isCJK(scalar) || isCJK(previous), !isSpace(previous), !isSpace(scalar), !isMark(scalar) {
        out.append(separator)
      }
      out.append(scalar)
      previous = scalar
    }
    return String(out)
  }

  /// Text from the index (a snippet) as it was on screen.
  public static func displayed(_ text: String) -> String {
    guard text.unicodeScalars.contains(separator) else { return text }
    var out = String.UnicodeScalarView()
    out.append(contentsOf: text.unicodeScalars.lazy.filter { $0 != separator })
    return String(out)
  }

  /// The FTS5 pattern for a search box query: every whitespace-separated word must match. A Latin word matches the
  /// start of a word, as before; a word with CJK in it matches its characters in a row, anywhere in the text (with
  /// a trailing Latin part matched as a prefix, so `周四meet` finds 周四meeting). Nil when there is nothing to search.
  public static func pattern(_ query: String) -> FTS5Pattern? {
    guard containsCJK(query) else { return FTS5Pattern(matchingAllPrefixesIn: query) }
    var terms: [String] = []
    for word in query.split(whereSeparator: \.isWhitespace) {
      let word = String(word)
      guard word.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
      if containsCJK(word) {
        // Only letters and digits stay, so the phrase needs no escaping.
        let tokens = indexed(word).split { !($0.isLetter || $0.isNumber) }.map(String.init)
        guard let last = tokens.last?.unicodeScalars.last else { continue }
        terms.append("\"" + tokens.joined(separator: " ") + "\"" + (isCJK(last) ? "" : "*"))
      } else if let pattern = FTS5Pattern(matchingAllPrefixesIn: word) {
        terms.append(pattern.rawPattern)
      }
    }
    guard !terms.isEmpty else { return nil }
    return try? FTS5Pattern(rawPattern: terms.joined(separator: " "))
  }

  /// `indexed` as an SQL function, for building the index from stored rows in one statement.
  static let sqlFunction = DatabaseFunction("screencap_search_text", argumentCount: 1, pure: true) { values in
    String.fromDatabaseValue(values[0]).map(indexed)
  }

  /// Whether `text` has a character of a script `isCJK` covers.
  public static func containsCJK(_ text: String) -> Bool { text.unicodeScalars.contains(where: isCJK) }

  /// Han ideographs (with radicals and compatibility forms), kana, bopomofo and Hangul syllables: scripts written
  /// without spaces between words, or (Korean) whose words are worth finding inside compounds.
  static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x2E80...0x2FDF,  // CJK radicals, Kangxi radicals
      0x3005...0x3007, 0x3021...0x3029, 0x3031...0x3035, 0x303B...0x303C,  // 々〆〇, Hangzhou numerals, kana marks
      0x3040...0x30FF,  // Hiragana, Katakana
      0x3100...0x312F, 0x3190...0x31FF,  // Bopomofo, kanbun, strokes, Katakana extension
      0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF,  // Han
      0xAC00...0xD7AF,  // Hangul syllables
      0xFF66...0xFF9F,  // Halfwidth Katakana
      0x20000...0x323AF:  // Han extensions B to H and compatibility supplement
      return true
    default:
      return false
    }
  }

  static func isSpace(_ scalar: Unicode.Scalar) -> Bool { scalar.properties.isWhitespace }

  /// A combining mark stays with the character before it.
  static func isMark(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .nonspacingMark, .spacingMark, .enclosingMark: return true
    default: return false
    }
  }
}
