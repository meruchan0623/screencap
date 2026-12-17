import Foundation

/// A token count before sending, from characters: about 3.5 Latin characters or 1.2 CJK characters per token
/// (plan §9.5). Starting values only; the digester calibrates per endpoint from the usage services report.
public enum TokenEstimate {
  public static let imageTokens = 1000

  public static func estimate(_ text: String) -> Int {
    var cjk = 0
    var other = 0
    for scalar in text.unicodeScalars {
      if HistoryText.isWideScalar(scalar) { cjk += 1 } else { other += 1 }
    }
    return Int((Double(other) / 3.5).rounded(.up)) + Int((Double(cjk) / 1.2).rounded(.up))
  }
}
