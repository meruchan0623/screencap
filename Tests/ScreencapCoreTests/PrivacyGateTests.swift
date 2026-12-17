import Foundation
import Testing

@testable import ScreencapCore

@Suite struct PrivacyGateTests {
  func state(host: String? = nil, bundleID: String = "com.google.Chrome") -> CaptureGate.State {
    var state = CaptureGate.State()
    state.context = ForegroundContext(bundleID: bundleID, appName: "Chrome", windowTitle: "Page", urlHost: host)
    return state
  }

  @Test func excludedSitesMatchTheirSubdomainsOnly() {
    var s = state(host: "mail.bank.example")
    s.excludedDomains = ["bank.example"]
    #expect(CaptureGate.reason(s) == .excludedSite)
    #expect(CaptureGate.evaluate(s) == .blocked(.excluded))
    s.context.urlHost = "bank.example."
    #expect(CaptureGate.reason(s) == .excludedSite)
    s.context.urlHost = "notbank.example"
    #expect(CaptureGate.reason(s) == nil)
    s.context.urlHost = nil
    #expect(CaptureGate.evaluate(s) == .capture)
    #expect(!CaptureGate.isExcludedSite(host: "example.com", domains: []))
  }

  @Test(arguments: [
    ("https://www.Example.com/path?q=1", "example.com"),
    ("*.health.example", "health.example"),
    ("example.com:8443", "example.com"),
    ("  Mail.Google.com  ", "mail.google.com"),
    ("user@intranet.local/", "intranet.local"),
    ("www.com", "www.com"),
  ])
  func normalizesTypedSites(_ input: String, _ expected: String) {
    #expect(CaptureGate.normalizedDomain(input) == expected)
  }

  @Test func rejectsWhatIsNotASite() {
    #expect(CaptureGate.normalizedDomain("") == nil)
    #expect(CaptureGate.normalizedDomain("two words") == nil)
    #expect(CaptureGate.normalizedDomain("https://") == nil)
    var settings = Settings()
    let added = settings.excludeDomain("https://www.bank.example/login")
    let again = settings.excludeDomain("bank.example")
    #expect(added)
    #expect(!again)
    #expect(settings.excludedDomains == ["bank.example"])
    #expect(settings.isExcludedSite("online.bank.example"))
  }

  @Test func settingsFromOlderBuildsHaveNoExcludedSites() throws {
    let old = #"{"captureInterval":60,"excludedBundleIDs":["com.example.app"]}"#
    let settings = try JSONDecoder().decode(Settings.self, from: Data(old.utf8))
    #expect(settings.excludedDomains.isEmpty)
    #expect(settings.excludedBundleIDs == ["com.example.app"])
    var changed = settings
    changed.excludedDomains = ["bank.example"]
    let again = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(changed))
    #expect(again.excludedDomains == ["bank.example"])
  }

  @Test func authPromptsBlockCapture() {
    var s = state()
    s.isAuthDialogShown = true
    #expect(CaptureGate.reason(s) == .authDialog)
    #expect(CaptureGate.evaluate(s) == .blocked(.secureInput))
    #expect(CaptureGate.reason(state(bundleID: "com.apple.LocalAuthentication.UIAgent")) == .authDialog)
    #expect(CaptureGate.isAuthAgent(bundleID: nil, processName: "SecurityAgent"))
    #expect(CaptureGate.isAuthAgent(bundleID: "com.apple.SecurityAgent"))
    #expect(!CaptureGate.isAuthAgent(bundleID: "com.apple.Safari", processName: "Safari"))
    #expect(CaptureGate.systemUIBundleIDs.isSuperset(of: ["com.apple.controlcenter", "com.apple.notificationcenterui", "com.apple.WindowManager", "com.apple.dock"]))
  }

  @Test func reasonsNameWhyAndWhichAreCounted() {
    var s = state()
    s.isPaused = true
    #expect(CaptureGate.reason(s) == .paused)
    s = state()
    s.isFocusedWindowPrivate = true
    #expect(CaptureGate.reason(s) == .privateWindow)
    s = state(host: "vault.bitwarden.com")
    #expect(CaptureGate.reason(s) == .passwordPage)
    s = state()
    s.excludedBundleIDs = ["com.google.chrome"]
    #expect(CaptureGate.reason(s) == .excludedApp)
    s = state()
    s.isSecureInputOn = true
    #expect(CaptureGate.reason(s) == .secureInput)
    s.secondsSinceInput = CaptureGate.idleAfter
    #expect(CaptureGate.reason(s) == .idle)
    #expect(!CaptureGate.BlockReason.idle.isCounted)
    #expect(!CaptureGate.BlockReason.screenUnavailable.isCounted)
    #expect(CaptureGate.BlockReason.privateWindow.isCounted)
  }
}

@Suite struct LabelledSecretTests {
  @Test(arguments: [
    ("password: hunter22", "password: [hidden]"),
    ("Password = correct horse", "Password = [hidden] horse"),
    ("DB_PASSWORD=s3cr3t!", "DB_PASSWORD=[hidden]"),
    ("passwd=letmein", "passwd=[hidden]"),
    ("api_key=abcd1234efgh", "api_key=[hidden]"),
    ("\"apiKey\": \"Zx9-qq\"", "\"apiKey\": \"[hidden]\""),
    ("token=abc", "token=[hidden]"),
    ("secret: Sup3rS3cret", "secret: [hidden]"),
    ("client_secret = 9f8e7d", "client_secret = [hidden]"),
    ("Authorization: Bearer abc.def.ghi-123", "Authorization: Bearer [hidden]"),
    ("curl -H 'Authorization: Basic dXNlcjpwYXNz'", "curl -H 'Authorization: Basic [hidden]'"),
    ("密码：Abc12345", "密码：[hidden]"),
    ("登录密码: qwerty12", "登录密码: [hidden]"),
    ("【某银行】您的验证码是 483920，5分钟内有效", "【某银行】您的验证码是 [hidden]，5分钟内有效"),
    ("验证码：7731", "验证码：[hidden]"),
  ])
  func masksLabelledValues(_ text: String, _ expected: String) {
    let (scrubbed, found) = SecretScrubber.scrub(text)
    #expect(found)
    #expect(scrubbed == expected)
  }

  @Test(arguments: [
    "Reset your password: click the link below",
    "Forgot password?",
    "Password: ••••••••",
    "密码：请输入密码",
    "忘记密码？",
    "验证码：发送",
    "max_tokens: 4096",
    "Tests pass: 276",
    "Input tokens: 1200",
    "The secret: patience",
  ])
  func leavesLabelsWithoutSecretsAlone(_ text: String) {
    let (scrubbed, found) = SecretScrubber.scrub(text)
    #expect(!found)
    #expect(scrubbed == text)
  }
}

@Suite struct PrivacyStatusTests {
  @Test func statusCountsCapturesKeptOutToday() throws {
    let f = try AgentFixture()
    let zone = f.time.timeZone
    for reason in [CaptureGate.BlockReason.privateWindow, .privateWindow, .excludedSite, .idle] {
      try f.writable.countBlockedCapture(reason, at: f.at("2026-10-15 14:30"), timeZone: zone)
    }
    // Yesterday's count is not today's.
    try f.writable.countBlockedCapture(.paused, at: f.at("2026-10-14 14:30"), timeZone: zone)
    let status = try f.tools.call("status", arguments: [:]).structured
    #expect(status["blocked_today"]?["total"] == 3)
    #expect(status["blocked_today"]?["by_reason"] == ["private_window": 2, "excluded_site": 1])
    #expect(status["blocked_today"]?["last_at"] == "2026-10-15 14:30:00")
    #expect(status["hint"]?.string?.contains("3 captures were kept out today") == true)
  }

  @Test func statusWithNothingKeptOutSaysZero() throws {
    let f = try AgentFixture()
    let status = try f.tools.call("status", arguments: [:]).structured
    #expect(status["blocked_today"]?["total"] == 0)
    #expect(status["hint"]?.string?.contains("kept out") == false)
  }

  @Test func searchAndNowSeeTheAppsOwnText() throws {
    let f = try AgentFixture()
    let capture = Capture(
      id: "ax1", at: f.at("2026-10-15 14:59"), trigger: .timer, displayID: 1, isFocusedDisplay: true,
      context: ForegroundContext(bundleID: "com.tencent.xinWeChat", appName: "WeChat", windowTitle: "WeChat"), framePath: nil,
      thumbPath: nil, pixelWidth: 10, pixelHeight: 10, dHash: 0, duplicateOf: nil, ocrState: .skipped)
    try f.writable.insert(capture, ax: AXCapture(lines: ["Quokka invoice INV-7781 approved by finance"]))
    let search = try f.tools.call("search", arguments: ["query": "quokka"]).structured
    #expect(search["total"] == 1)
    #expect(search["results"]?.array?.first?["match"]?["text"]?.string?.contains("«Quokka»") == true)
    let now = try f.tools.call("now", arguments: [:]).structured
    #expect(now["screen"]?["text"]?.string?.contains("INV-7781") == true)
  }
}
