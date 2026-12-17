import Foundation
import ScreencapCore

/// The screen text a text card shows: reading order without the OCR crumbs of icons, toolbars and tab strips
/// ("F6FAIF", "D<->Q", "• ERR"), which read as noise at card size. Falls back to reading order when the filter
/// would leave nothing.
enum TextPreview {
  static func lines(_ ocr: [OCRLine], limit: Int, maxLength: Int) -> [String] {
    let ordered = CaptureText.readingOrder(ocr)
    let kept = ordered.filter(isReadable)
    return (kept.isEmpty ? ordered : kept).prefix(limit).map {
      $0.count > maxLength ? String($0.prefix(maxLength)) + "…" : $0
    }
  }

  static func isReadable(_ line: String) -> Bool {
    var letters = 0, cjk = 0, lower = 0, other = 0
    for scalar in line.unicodeScalars {
      switch scalar.value {
      case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xAC00...0xD7AF, 0xF900...0xFAFF: cjk += 1
      default:
        if CharacterSet.letters.contains(scalar) {
          letters += 1
          if CharacterSet.lowercaseLetters.contains(scalar) { lower += 1 }
        } else if !CharacterSet.whitespaces.contains(scalar) && !CharacterSet.decimalDigits.contains(scalar) {
          other += 1
        }
      }
    }
    if cjk >= 2 { return Double(cjk + letters) / Double(max(1, cjk + letters + other)) >= 0.6 }
    let words = line.split(whereSeparator: { $0 == " " }).filter { $0.count >= 2 }
    // Latin text: a real word or two (lowercase letters present), mostly letters rather than symbols.
    guard letters >= 4, lower >= 2 || words.count >= 2 else { return false }
    return Double(letters) / Double(max(1, letters + other)) >= 0.7
  }
}
