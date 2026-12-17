import Foundation
import Testing

@testable import ScreencapCore

@Suite struct AnalysisSettingsTests {
  func decode(_ json: String) throws -> Settings { try JSONDecoder().decode(Settings.self, from: Data(json.utf8)) }

  @Test func offByDefaultWithThePlansDefaults() throws {
    let settings = try decode(#"{"appearance":"Dark"}"#)
    let analysis = settings.analysis
    #expect(!analysis.enabled && analysis.tier == .standard && analysis.dailyTokenCap == 300_000 && analysis.dailyUSDCap == nil)
    #expect(analysis.hourRetentionDays == 90 && analysis.dayRetentionDays == 365)
    #expect(!analysis.sendsImages && analysis.chatPolicy == .recommended && !analysis.reanalyzeAfterForget && analysis.rewritesCaptions)
    #expect(!analysis.isConfigured(key: { nil }))
  }

  /// A value this build does not know (an enum case from a newer build, a wrong type) falls back alone.
  @Test func unknownValuesFallBackOneByOne() throws {
    let settings = try decode(
      #"{"appearance":"Dark","analysis":{"enabled":true,"preset":"someday","protocolKind":"carrierPigeon","tier":"lavish","baseURL":"https://llm.example.test","model":"tokenizer-mini","chatPolicy":7,"dailyTokenCap":"many","dailyUSDCap":2.5,"capabilities":{"endpointID":"abc","structured":"telepathy","readsImages":true}}}"#)
    #expect(settings.appearance == .dark)
    let analysis = settings.analysis
    #expect(analysis.enabled && analysis.preset == .custom && analysis.protocolKind == .responses && analysis.tier == .standard)
    #expect(analysis.baseURL == "https://llm.example.test" && analysis.model == "tokenizer-mini")
    #expect(analysis.chatPolicy == .recommended && analysis.dailyTokenCap == 300_000 && analysis.dailyUSDCap == 2.5)
    #expect(analysis.capabilities?.endpointID == "abc" && analysis.capabilities?.structured == .promptOnly && analysis.capabilities?.readsImages == true)
  }

  /// Model settings that cannot be read at all never cost the rest of Settings.
  @Test func anUnreadableAnalysisKeepsTheRest() throws {
    let settings = try decode(#"{"appearance":"Dark","analysis":"broken"}"#)
    #expect(settings.appearance == .dark)
    #expect(settings.analysis == AnalysisSettings())
  }

  @Test func roundTrips() throws {
    var settings = Settings()
    settings.analysis.enabled = true
    settings.analysis.preset = .gemini
    settings.analysis.protocolKind = .gemini
    settings.analysis.baseURL = "https://llm.example.test"
    settings.analysis.model = "tokenizer-mini"
    settings.analysis.inputPricePerMTok = 0.3
    let decoded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings))
    #expect(decoded.analysis == settings.analysis)
  }

  @Test func presetsFillProtocolAndAddress() {
    #expect(AnalysisPreset.anthropic.defaultProtocol == .anthropicMessages)
    #expect(AnalysisPreset.gemini.defaultProtocol == .gemini)
    #expect(AnalysisPreset.openAI.defaultProtocol == .responses)
    #expect(AnalysisPreset.ollama.defaultProtocol == .chatCompletions)
    #expect(AnalysisPreset.custom.defaultBaseURL.isEmpty)
    for preset in AnalysisPreset.allCases where preset != .custom {
      #expect(LLMEndpoint.normalizedBase(preset.defaultBaseURL, kind: preset.defaultProtocol) != nil, "\(preset)")
    }
  }
}

@Suite struct AnalysisEndpointTests {
  var settings: AnalysisSettings {
    var settings = AnalysisSettings()
    settings.enabled = true
    settings.protocolKind = .anthropicMessages
    settings.baseURL = "https://llm.example.test/v1"
    settings.model = "tokenizer-mini"
    return settings
  }

  @Test func resolvesWhenOnWithAKey() throws {
    let endpoint = try #require(AnalysisEndpoint.resolve(settings, environment: nil, key: { "test-key" }))
    #expect(endpoint.kind == .anthropicMessages && endpoint.baseURL.absoluteString == "https://llm.example.test" && endpoint.apiKey == "test-key")
    var off = settings
    off.enabled = false
    #expect(AnalysisEndpoint.resolve(off, environment: nil, key: { "test-key" }) == nil)
    // A service away from this Mac needs a key; one on this Mac does not.
    #expect(AnalysisEndpoint.resolve(settings, environment: nil, key: { nil }) == nil)
    #expect(AnalysisEndpoint.resolve(settings, environment: nil, key: { "  " }) == nil)
    var local = settings
    local.baseURL = "http://localhost:11434"
    #expect(AnalysisEndpoint.resolve(local, environment: nil, key: { nil })?.isLocal == true)
    var unsafe = settings
    unsafe.baseURL = "http://llm.example.test"
    #expect(AnalysisEndpoint.resolve(unsafe, environment: nil, key: { "test-key" }) == nil)
  }

  /// The app passes no environment, so the variables cannot send its data anywhere Settings does not show.
  @Test func theEnvironmentIsReadOnlyWhenPassed() throws {
    let environment = [
      "SCREENCAP_ANALYSIS_BASE_URL": "https://other.example.test", "SCREENCAP_ANALYSIS_MODEL": "other-model",
      "SCREENCAP_ANALYSIS_PROTOCOL": "gemini", "SCREENCAP_ANALYSIS_KEY": "env-test-key",
    ]
    let app = try #require(AnalysisEndpoint.resolve(settings, environment: nil, key: { "test-key" }))
    #expect(app.baseURL.host() == "llm.example.test" && app.apiKey == "test-key")
    let cli = try #require(AnalysisEndpoint.resolve(AnalysisSettings(), environment: environment, key: { nil }))
    #expect(cli.kind == .gemini && cli.baseURL.host() == "other.example.test" && cli.model == "other-model" && cli.apiKey == "env-test-key")
    #expect(AnalysisEndpoint.environmentOverrides(environment))
    #expect(!AnalysisEndpoint.environmentOverrides(["HOME": "/tmp", "SCREENCAP_ANALYSIS_MODEL": " "]))
    #expect(AnalysisEndpoint.resolve(settings, environment: ["SCREENCAP_ANALYSIS_PROTOCOL": "smoke-signals"], key: { "k" }) == nil)
    #expect(AnalysisEndpoint.parseProtocol("chat_completions") == .chatCompletions)
    #expect(AnalysisEndpoint.parseProtocol("anthropic") == .anthropicMessages)
  }

  /// The saved key goes only to the saved service: an override naming another host needs its own key.
  @Test func theStoredKeyStaysWithTheSavedService() throws {
    let elsewhere = ["SCREENCAP_ANALYSIS_BASE_URL": "https://other.example.test/v1"]
    #expect(AnalysisEndpoint.resolve(settings, environment: elsewhere, key: { "stored-test-key" }) == nil)
    let otherProtocol = ["SCREENCAP_ANALYSIS_PROTOCOL": "gemini"]
    #expect(AnalysisEndpoint.resolve(settings, environment: otherProtocol, key: { "stored-test-key" }) == nil)
    let withKey = try #require(
      AnalysisEndpoint.resolve(
        settings, environment: elsewhere.merging(["SCREENCAP_ANALYSIS_KEY": "env-test-key"]) { $1 }, key: { "stored-test-key" }))
    #expect(withKey.apiKey == "env-test-key")
    // The same service, written differently, or only another model on it, keeps the saved key.
    let same = ["SCREENCAP_ANALYSIS_BASE_URL": "https://llm.example.test/v1/messages", "SCREENCAP_ANALYSIS_MODEL": "tokenizer-large"]
    let resolved = try #require(AnalysisEndpoint.resolve(settings, environment: same, key: { "stored-test-key" }))
    #expect(resolved.apiKey == "stored-test-key" && resolved.model == "tokenizer-large")
    // A service on this Mac needs no key, and is not sent the saved one.
    let local = try #require(
      AnalysisEndpoint.resolve(settings, environment: ["SCREENCAP_ANALYSIS_BASE_URL": "http://localhost:11434"], key: { "stored-test-key" }))
    #expect(local.isLocal && local.apiKey == nil)
  }

  /// The provider reads settings and key at every call, so a change takes effect on the next question, and hands
  /// back the same service while nothing changed.
  @Test func theProviderFollowsSettings() {
    final class Box: @unchecked Sendable {
      var settings: AnalysisSettings
      var key: String? = "test-key"
      init(_ settings: AnalysisSettings) { self.settings = settings }
    }
    let box = Box(settings)
    let provider = AnalysisEndpoint.clientProvider(settings: { box.settings }, environment: nil, key: { box.key })
    let first = provider() as? LLMService
    #expect(first != nil)
    #expect(provider() as? LLMService === first)
    box.key = nil
    #expect(provider() == nil)
    box.key = "test-key"
    box.settings.model = "tokenizer-large"
    #expect((provider() as? LLMService)?.endpoint.model == "tokenizer-large")
  }

  /// Capabilities from a connection test apply only to the endpoint they were measured on.
  @Test func capabilitiesFromAnotherEndpointAreIgnored() throws {
    let endpoint = try #require(AnalysisEndpoint.resolve(settings, environment: nil, key: { "test-key" }))
    var measured = LLMCapabilities.assumed(for: endpoint)
    measured.structured = .promptOnly
    measured.readsImages = true
    #expect(LLMService(endpoint: endpoint, capabilities: measured).readsImages)
    measured.endpointID = "someone-else"
    let service = LLMService(endpoint: endpoint, capabilities: measured)
    #expect(!service.readsImages && service.capabilities.structured == .strict)
  }
}
