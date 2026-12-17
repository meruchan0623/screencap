import Foundation

/// Finds secrets in screen text and window titles before they are stored, so they are never indexed, searched, shown
/// to an agent or sent to a model: API keys and tokens by their known shapes, private-key blocks, JSON web tokens,
/// long random-looking runs, Screencap's own recovery key, and card and bank account numbers that pass their check
/// digits. Each is replaced by `mask`. A frame whose text held one is never sent to a model (`hadSecret`).
public enum SecretScrubber {
  public static let mask = "[hidden]"

  /// Shapes that are secrets wherever they appear.
  nonisolated(unsafe) static let keyShapes: [Regex<Substring>] = [
    /sk-(?:or-v1-|proj-|ant-[a-z0-9]+-)?[A-Za-z0-9_\-]{20,}/,
    /(?:AKIA|ASIA)[0-9A-Z]{16}/,
    /gh[pousr]_[A-Za-z0-9]{30,}/,
    /github_pat_[A-Za-z0-9_]{30,}/,
    /glpat-[A-Za-z0-9_\-]{20,}/,
    /xox[abposr]-[A-Za-z0-9\-]{10,}/,
    /AIza[0-9A-Za-z_\-]{35}/,
    /(?:sk|rk|pk)_(?:live|test)_[0-9A-Za-z]{16,}/,
    /npm_[A-Za-z0-9]{36}/,
    /eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}/,
    /-----BEGIN [A-Z ]*PRIVATE KEY-----/,
    // Screencap's recovery key: eight groups of eight hex digits.
    /(?:[0-9a-fA-F]{8}-){7}[0-9a-fA-F]{8}/,
    // 48 or more hex digits (a 64-digit secret key, a SHA-256), longer than a 40-digit commit hash.
    /\b[0-9a-fA-F]{48,}\b/,
  ]

  /// A run that could be a token; kept unless it looks random (`isRandom`).
  nonisolated(unsafe) static let run = /[A-Za-z0-9+\/=_\-]{32,}/
  /// 13 to 19 digits, maybe grouped by spaces or hyphens: a card number when the Luhn check passes.
  nonisolated(unsafe) static let digits = /\b\d(?:[ \-]?\d){12,18}\b/
  /// An IBAN: country, check digits and up to 30 letters and digits, maybe in groups of four.
  nonisolated(unsafe) static let iban = /\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,4})?\b/

  /// `password: hunter2`, `api_key=…`, `Authorization: Bearer …`: a value written after a label that says it is
  /// secret. A label before a colon takes a value only when it looks like one (`looksSecret`), so prose such as
  /// "Reset your password: click below" stays; after `=`, as in config files and shell lines, any value goes.
  nonisolated(unsafe) static let labelled =
    /(?i)(^|[^A-Za-z0-9])(pass(?:word|wd|phrase|code)|pwd|secret|client[_\-]?secret|api[_\-]?key|apikey|access[_\-]?key|secret[_\-]?key|private[_\-]?key|(?:access|auth|refresh|session|bearer|id)?[_\-]?token)\b(["']?\s*)([:=：])(\s*["']?)([^\s"',;，；]+)/
  /// `Authorization: Bearer abc…`, `Authorization: Basic …`: the scheme stays, the credential goes.
  nonisolated(unsafe) static let authorization = /(?i)\b(authorization|proxy-authorization)(\s*[:=：]\s*)(?:(bearer|basic|token|digest)\s+)?([^\s"',;]{6,})/
  nonisolated(unsafe) static let bearer = /(?i)\b(bearer)(\s+)([A-Za-z0-9._~+\/=\-]{12,})/
  /// Chinese labels: 密码、口令、密钥、令牌 and one-time codes (验证码、动态码、校验码). The value is what follows the colon, or
  /// for codes also "是"/"为" and the digits of the code, as text messages put it.
  nonisolated(unsafe) static let chineseLabelled =
    /(支付密码|登录密码|密码|口令|密钥|秘钥|私钥|令牌|授权码)(\s*[:：=]\s*)([\x21-\x7E]{4,})/
  nonisolated(unsafe) static let chineseCode = /(验证码|校验码|动态码|动态密码|确认码|安全码)(\s*(?:是|为)?\s*[:：]?\s*)([0-9A-Za-z]{4,8})(?![0-9A-Za-z])/

  /// Masks values that sit after a label naming them secret (see `labelled`). Returns whether any was masked.
  static func scrubLabelled(_ text: inout String) -> Bool {
    var found = false
    text.replace(authorization) { match in
      guard !isAlreadyMasked(match.output.4) else { return String(match.output.0) }
      found = true
      return "\(match.output.1)\(match.output.2)\(match.output.3.map { "\($0) " } ?? "")\(mask)"
    }
    text.replace(bearer) { match in
      guard !isAlreadyMasked(match.output.3) else { return String(match.output.0) }
      found = true
      return "\(match.output.1)\(match.output.2)\(mask)"
    }
    text.replace(labelled) { match in
      // The label may follow an underscore (`DB_PASSWORD=`), which is kept with what comes before it.
      let (lead, label, quote, separator, opening, value) = (match.output.1, match.output.2, match.output.3, match.output.4, match.output.5, match.output.6)
      let isAssignment = separator == "="
      guard !isAlreadyMasked(value), isAssignment ? value.count >= 3 : looksSecret(value) else { return String(match.output.0) }
      found = true
      return "\(lead)\(label)\(quote)\(separator)\(opening)\(mask)"
    }
    text.replace(chineseLabelled) { match in
      guard !isAlreadyMasked(match.output.3) else { return String(match.output.0) }
      found = true
      return "\(match.output.1)\(match.output.2)\(mask)"
    }
    text.replace(chineseCode) { match in
      // A code is digits, or letters and digits together; "验证码：发送" is a button, not a code.
      guard match.output.3.contains(where: \.isNumber) else { return String(match.output.0) }
      found = true
      return "\(match.output.1)\(match.output.2)\(mask)"
    }
    return found
  }

  /// A value after `label:` that reads like a credential rather than a word: it has a digit or a symbol, mixes case,
  /// or is long. Bullets and the mask itself are not secrets.
  static func looksSecret(_ value: Substring) -> Bool {
    // Sentence punctuation after a word ("click.") does not make it a credential.
    var value = value
    while let last = value.last, ".,!?)]}:".contains(last) { value = value.dropLast() }
    guard value.count >= 4, !isAlreadyMasked(value) else { return false }
    if value.count >= 12 { return true }
    if value.contains(where: { $0.isNumber || (!$0.isLetter && !$0.isNumber) }) { return true }
    return value.contains(where: \.isUppercase) && value.dropFirst().contains(where: \.isLowercase)
      && value.dropFirst().contains(where: \.isUppercase)
  }

  static func isAlreadyMasked(_ value: Substring) -> Bool {
    value.hasPrefix(mask) || value.allSatisfy { "•*●·.…xX-_".contains($0) }
  }

  public static func scrub(_ text: String) -> (text: String, found: Bool) {
    var result = text
    // Labels come first: "密码：a1b2c3" is short, and the shapes below would leave it alone.
    var found = scrubLabelled(&result)
    guard result.count >= 13 else { return (result, found) }
    for shape in keyShapes where result.contains(shape) {
      result.replace(shape, with: mask)
      found = true
    }
    result.replace(run) { match in
      guard isRandom(match.output) else { return String(match.output) }
      found = true
      return mask
    }
    result.replace(digits) { match in
      guard luhn(match.output.filter(\.isNumber)) else { return String(match.output) }
      found = true
      return mask
    }
    result.replace(iban) { match in
      guard ibanChecks(match.output.filter { !$0.isWhitespace }) else { return String(match.output) }
      found = true
      return mask
    }
    return (result, found)
  }

  /// Whether text held a secret that was masked.
  public static func hadSecret(_ text: String) -> Bool { text.contains(mask) }

  /// Mixed case and digits with little of it in words: a token or a secret key. Names and paths are mostly words
  /// (`UnderstandingEngine`, `Settings2026`); in random base64 under a tenth of the characters fall in a run of four
  /// or more lowercase letters. Tuned on generated tokens: 98% of random 32-character ones are caught.
  static func isRandom(_ run: Substring) -> Bool {
    guard run.contains(where: \.isNumber), run.contains(where: \.isUppercase), run.contains(where: \.isLowercase) else { return false }
    let wordy = run.matches(of: /[A-Z]?[a-z]{4,}/).reduce(0) { $0 + $1.output.count }
    guard Double(wordy) < 0.4 * Double(run.count) else { return false }
    var counts: [Character: Int] = [:]
    for character in run { counts[character, default: 0] += 1 }
    let length = Double(run.count)
    let entropy = counts.values.reduce(0.0) { sum, count in
      let p = Double(count) / length
      return sum - p * log2(p)
    }
    return entropy >= 3.8
  }

  static func luhn(_ number: String) -> Bool {
    let values = number.reversed().compactMap(\.wholeNumberValue)
    guard (13...19).contains(values.count), Set(values).count > 1 else { return false }
    let sum = values.enumerated().reduce(0) { sum, item in
      guard item.offset % 2 == 1 else { return sum + item.element }
      let doubled = item.element * 2
      return sum + (doubled > 9 ? doubled - 9 : doubled)
    }
    return sum % 10 == 0
  }

  /// ISO 13616: the rearranged number, letters as 10 to 35, is 1 modulo 97.
  static func ibanChecks(_ iban: String) -> Bool {
    guard (15...34).contains(iban.count) else { return false }
    let rearranged = iban.dropFirst(4) + iban.prefix(4)
    var remainder = 0
    for character in rearranged {
      guard let value = character.wholeNumberValue ?? (character.isLetter ? Int(character.asciiValue ?? 0) - 55 : nil) else { return false }
      for digit in String(value) { remainder = (remainder * 10 + digit.wholeNumberValue!) % 97 }
    }
    return remainder == 1
  }
}

extension ForegroundContext {
  /// The title and the page path with secrets masked (a terminal's title can show a command with a key in it, a
  /// reset link carries a token in its path).
  public var scrubbed: ForegroundContext {
    var context = self
    context.windowTitle = windowTitle.map { SecretScrubber.scrub($0).text }
    context.urlPath = urlPath.map { SecretScrubber.scrub($0).text }
    return context
  }
}
