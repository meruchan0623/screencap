import Foundation

/// How much an hour's digest may read and write. The tier changes quotas only, never how hours are cut.
public enum DigestTier: String, Codable, CaseIterable, Sendable {
  case local, lean, standard, detailed
}

/// What chat apps send to a cloud model: `recommended` sends a personal chat's name only and a work chat's topic
/// text; a model on this Mac always reads the full text.
public enum ChatPolicy: String, Codable, CaseIterable, Sendable {
  case recommended, fullText
}

/// A starting point in Settings: a service's protocol and address, filled in for the person to adjust.
public enum AnalysisPreset: String, Codable, CaseIterable, Sendable {
  case openAI, anthropic, gemini, deepSeek, kimi, zhipu, ollama, lmStudio, custom

  public var defaultProtocol: LLMProtocol {
    switch self {
    case .openAI, .custom: .responses
    case .anthropic: .anthropicMessages
    case .gemini: .gemini
    case .deepSeek, .kimi, .zhipu, .ollama, .lmStudio: .chatCompletions
    }
  }

  /// The service's public API address; empty for `custom`. Ollama and LM Studio listen on this Mac.
  public var defaultBaseURL: String {
    switch self {
    case .openAI: "https://api.openai.com/v1"
    case .anthropic: "https://api.anthropic.com"
    case .gemini: "https://generativelanguage.googleapis.com"
    case .deepSeek: "https://api.deepseek.com"
    case .kimi: "https://api.moonshot.cn/v1"
    case .zhipu: "https://open.bigmodel.cn/api/paas/v4"
    case .ollama: "http://localhost:11434/v1"
    case .lmStudio: "http://localhost:1234/v1"
    case .custom: ""
    }
  }
}

/// The person's own model service and what Screencap may send it. Off by default: nothing leaves the Mac until it
/// is turned on. The key is in the Keychain (`Keychain.Account.analysisKey`), never here.
public struct AnalysisSettings: Codable, Sendable, Equatable {
  public var enabled = false
  public var preset = AnalysisPreset.custom
  public var protocolKind = LLMProtocol.responses
  public var baseURL = ""
  public var model = ""
  public var tier = DigestTier.standard
  /// Screenshots go only in the detailed tier, and only with this on.
  public var sendsImages = false
  public var chatPolicy = ChatPolicy.recommended
  /// The realtime budget: tokens a day before the tier steps down, then local templates until midnight.
  public var dailyTokenCap = 300_000
  public var dailyUSDCap: Double? = nil
  public var inputPricePerMTok: Double? = nil
  public var outputPricePerMTok: Double? = nil
  public var hourRetentionDays = 90
  public var dayRetentionDays = 365
  /// After Forget, a digest is rewritten from a local template unless this asks the model again.
  public var reanalyzeAfterForget = false
  /// The hourly call may rewrite on-device activity captions and titles (plan §15).
  public var rewritesCaptions = true
  public var refreshesTodayDigest = true
  /// The last connection test, used only while its `endpointID` is the configured endpoint's.
  public var capabilities: LLMCapabilities? = nil

  public init() {}

  /// Every field falls back on its own: a missing key or a value this build does not know (an enum case from a
  /// newer build) keeps the default instead of losing the whole of Settings.
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    let d = AnalysisSettings()
    func value<T: Decodable>(_ type: T.Type, _ key: CodingKeys, _ fallback: T) -> T {
      ((try? c.decodeIfPresent(type, forKey: key)) ?? nil) ?? fallback
    }
    enabled = value(Bool.self, .enabled, d.enabled)
    preset = value(AnalysisPreset.self, .preset, d.preset)
    protocolKind = value(LLMProtocol.self, .protocolKind, d.protocolKind)
    baseURL = value(String.self, .baseURL, d.baseURL)
    model = value(String.self, .model, d.model)
    tier = value(DigestTier.self, .tier, d.tier)
    sendsImages = value(Bool.self, .sendsImages, d.sendsImages)
    chatPolicy = value(ChatPolicy.self, .chatPolicy, d.chatPolicy)
    dailyTokenCap = value(Int.self, .dailyTokenCap, d.dailyTokenCap)
    dailyUSDCap = (try? c.decodeIfPresent(Double.self, forKey: .dailyUSDCap)) ?? nil
    inputPricePerMTok = (try? c.decodeIfPresent(Double.self, forKey: .inputPricePerMTok)) ?? nil
    outputPricePerMTok = (try? c.decodeIfPresent(Double.self, forKey: .outputPricePerMTok)) ?? nil
    hourRetentionDays = value(Int.self, .hourRetentionDays, d.hourRetentionDays)
    dayRetentionDays = value(Int.self, .dayRetentionDays, d.dayRetentionDays)
    reanalyzeAfterForget = value(Bool.self, .reanalyzeAfterForget, d.reanalyzeAfterForget)
    rewritesCaptions = value(Bool.self, .rewritesCaptions, d.rewritesCaptions)
    refreshesTodayDigest = value(Bool.self, .refreshesTodayDigest, d.refreshesTodayDigest)
    capabilities = (try? c.decodeIfPresent(LLMCapabilities.self, forKey: .capabilities)) ?? nil
  }

  /// Whether a model would be asked: turned on, with an address that is safe to send to, a model and (away from
  /// this Mac) a key. The GUI passes no environment.
  public func isConfigured(environment: [String: String]? = nil, key: () -> String? = { AnalysisEndpoint.storedKey() }) -> Bool {
    AnalysisEndpoint.resolve(self, environment: environment, key: key) != nil
  }
}
