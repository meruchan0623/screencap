import Foundation

/// What a call cost, from the prices the person entered per million tokens. Cache reads and writes are counted at
/// the input price: providers price them differently and Settings asks for one input price, so the estimate errs high.
public enum Pricing {
  /// Nil when either price is unknown or the service reported no counts.
  public static func costUSD(_ usage: LLMUsage, inputPerMTok: Double?, outputPerMTok: Double?) -> Double? {
    guard let inputPerMTok, let outputPerMTok, inputPerMTok >= 0, outputPerMTok >= 0 else { return nil }
    guard usage.uncached != nil || usage.cacheRead != nil || usage.cacheWrite != nil || usage.output != nil else { return nil }
    return (Double(usage.inputTotal) * inputPerMTok + Double(usage.output ?? 0) * outputPerMTok) / 1_000_000
  }
}
