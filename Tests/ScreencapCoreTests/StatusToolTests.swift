import Foundation
import Testing

@testable import ScreencapCore

/// A defaults domain of its own, removed when the test ends.
final class ScratchDefaults {
  let name = "screencap-tests-\(UUID().uuidString)"
  let defaults: UserDefaults

  init() { defaults = UserDefaults(suiteName: name)! }

  deinit { defaults.removePersistentDomain(forName: name) }
}

@Suite struct StatusToolTests {
  @Test func statusSaysHowCurrentTheHistoryIs() throws {
    let f = try AgentFixture()
    var tools = f.tools
    var settings = Settings()
    settings.textOnlyMode = true
    settings.captureInterval = 60
    tools.host = AgentHost(settings: settings)
    let status = try tools.call("status", arguments: [:]).structured
    #expect(status["state"] == "running")
    #expect(status["capture"] == "capturing")
    #expect(status["latest_screen"] == "2026-10-15 14:58:00")
    #expect(status["latest_screen_minutes_ago"] == 2)
    #expect(status["history_since"] == "2026-10-14 10:00")
    // The open activity's last screen is the newest one: nothing waits to be sorted.
    #expect(status["understanding"]?["sorted_through"] == "2026-10-15 14:58:00")
    #expect(status["understanding"]?["unsorted_screens"] == 0)
    #expect(status["understanding"]?["keeping_up"] == true)
    #expect(status["today"] == ["screens": 5, "activities": 3])
    #expect(status["settings"]?["text_only"] == true)
    #expect(status["settings"]?["capture_interval_seconds"] == 60)
    #expect(status["settings"]?["retention_days"] == 14)
    #expect(status["settings"]?["screenshot_retention_days"] == 14)
    #expect(status["settings"]?["capture_control_allowed"] == false)
    #expect(status["hint"]?.string?.contains("current to 2026-10-15 14:58") == true)
    #expect(status["hint"]?.string?.contains("Text-only mode") == true)
  }

  @Test func statusNamesUnsortedScreensAndStaleHistory() throws {
    let f = try AgentFixture()
    // Two screens after the newest activity's last one, the latest 40 minutes old by the fixture's clock.
    let later = [("n1", f.at("2026-10-15 14:59")), ("n2", f.at("2026-10-15 15:20"))]
    for (id, at) in later {
      try f.writable.insert(
        Capture(
          id: id, at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true,
          context: ForegroundContext(bundleID: "com.apple.Safari", appName: "Safari"), framePath: nil, thumbPath: nil,
          pixelWidth: 10, pixelHeight: 10, dHash: 0, duplicateOf: nil, ocrState: .pending))
    }
    let reader = try AppDatabase(readingAt: f.location.databaseURL.path)
    let now = f.at("2026-10-15 16:00")
    let tools = AgentTools(database: reader, location: f.location, time: f.time, now: { now })
    let status = try tools.call("status", arguments: [:]).structured
    #expect(status["state"] == "stopped")
    #expect(status["latest_screen_minutes_ago"] == 40)
    #expect(status["understanding"]?["unsorted_screens"] == 2)
    #expect(status["understanding"]?["unsorted_minutes"] == 22)
    #expect(status["understanding"]?["keeping_up"] == false)
    #expect(status["text_pending"] == 2)
    #expect(status["hint"]?.string?.contains("Nothing is recorded after 2026-10-15 15:20") == true)
    #expect(status["hint"]?.string?.contains("sorted only up to 2026-10-15 14:58") == true)
  }

  @Test func markersAndPausesNameTheState() {
    let capture = Capture(
      at: 1000, trigger: .timer, displayID: 1, isFocusedDisplay: true, context: ForegroundContext(), framePath: nil, thumbPath: nil,
      pixelWidth: 1, pixelHeight: 1, dHash: 0, duplicateOf: nil, ocrState: .done)
    func state(_ marker: MarkerKind?, pause: CapturePauseStore.State? = nil, now: Double = 1060) -> String {
      AgentTools.recordingState(latest: capture, marker: marker.map { Marker(at: 1010, kind: $0) }, pause: pause, interval: 30, now: now).kind
    }
    #expect(state(nil) == "running")
    #expect(state(nil, now: 1000 + 181) == "stopped")
    #expect(state(.sleep) == "away")
    #expect(state(.idle) == "away")
    #expect(state(.secureInput) == "blocked")
    #expect(state(.excluded) == "blocked")
    #expect(state(.quit) == "stopped")
    #expect(state(.paused) == "paused")
    #expect(state(nil, pause: .init(until: 5000, by: "menu")) == "paused")
    #expect(AgentTools.recordingState(latest: nil, marker: nil, pause: nil, interval: 30, now: 0).kind == "empty")
  }

  /// Both numbers follow the person's settings; a screenshot never outlives its text, whatever was saved.
  @Test func statusReportsHowLongScreenshotsAndTextAreKept() throws {
    let f = try AgentFixture()
    var tools = f.tools
    var settings = Settings()
    settings.retention = RetentionSettings(screenshotDays: 3, textDays: 30)
    tools.host = AgentHost(settings: settings)
    let kept = try tools.call("status", arguments: [:]).structured
    #expect(kept["settings"]?["retention_days"] == 30)
    #expect(kept["settings"]?["screenshot_retention_days"] == 3)

    settings.retention = RetentionSettings(screenshotDays: 60, textDays: 7)
    tools.host = AgentHost(settings: settings)
    let capped = try tools.call("status", arguments: [:]).structured
    #expect(capped["settings"]?["retention_days"] == 7)
    #expect(capped["settings"]?["screenshot_retention_days"] == 7)

    // The output schema lists the new field as required, so clients can rely on it.
    let definition = try #require(AgentTools.definitions.first { $0.name == "status" })
    let required = definition.outputSchema["properties"]?["settings"]?["required"]?.array ?? []
    #expect(required.contains("screenshot_retention_days"))
  }

  @Test func pauseAndResumeNeedTheirOwnSwitch() throws {
    let scratch = ScratchDefaults()
    let pauses = CapturePauseStore(defaults: scratch.defaults)
    let f = try AgentFixture()
    let now = f.at("2026-10-15 15:00")
    let switches = MCPServerTests.Switches(AgentSettings(isEnabled: true))
    let server = MCPServer(
      location: f.location, access: { switches.value }, settings: { Settings() }, pauses: pauses, version: "1", time: f.time,
      now: { now })
    func call(_ tool: String, _ arguments: JSONValue = [:]) throws -> JSONValue {
      let message: JSONValue = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": .string(tool), "arguments": arguments]]
      let line = try #require(server.handle(message.serialized()))
      return try #require(try JSONValue.parse(line)["result"])
    }

    let refused = try call("pause", ["minutes": 10])
    #expect(refused["isError"] == true)
    #expect(refused["content"]?.array?.first?["text"]?.string?.contains("Let agents pause capture") == true)
    #expect(!pauses.isPaused(at: now))
    #expect(try call("status")["structuredContent"]?["settings"]?["capture_control_allowed"] == false)

    switches.value.allowsCaptureControl = true
    let paused = try call("pause", ["minutes": 10])
    #expect(paused["structuredContent"]?["paused_until"] == "2026-10-15 15:10")
    #expect(pauses.current(at: now)?.until == now + 600)
    #expect(pauses.current(at: now)?.by?.hasPrefix("agent") == true)
    let status = try #require(try call("status")["structuredContent"])
    #expect(status["state"] == "paused")
    #expect(status["paused_until"] == "2026-10-15 15:10")
    #expect(try call("now")["structuredContent"]?["capture"] == "paused until 2026-10-15 15:10")
    // An agent asking for more than a day gets a day.
    #expect(try call("pause", ["minutes": 100_000])["structuredContent"]?["minutes"] == 1440)

    let resumed = try call("resume")
    #expect(resumed["structuredContent"]?["state"] == "running")
    #expect(!pauses.isPaused(at: now))
    #expect(try call("resume")["structuredContent"]?["state"] == "running")

    // The person's own pause is theirs: an agent can neither end nor replace it.
    pauses.pause(until: now + 3600, by: "menu")
    let blocked = try call("resume")
    #expect(blocked["isError"] == true)
    #expect(blocked["content"]?.array?.first?["text"]?.string?.contains("only they can resume it") == true)
    _ = try call("pause", ["minutes": 1])
    #expect(pauses.current(at: now) == .init(until: now + 3600, by: "menu"))

    // Every call is in the access log, the refusal included.
    let lines = try String(contentsOf: AgentAccessLog(location: f.location).url, encoding: .utf8)
    #expect(lines.contains("pause refused: capture control is off"))
    #expect(lines.contains("paused capture for 10 min"))
  }

  @Test func aPauseEndsOnItsOwn() {
    let scratch = ScratchDefaults()
    let pauses = CapturePauseStore(defaults: scratch.defaults)
    pauses.pause(until: 2000, by: "agent: Claude")
    #expect(pauses.isPaused(at: 1999))
    #expect(!pauses.isPaused(at: 2000))
    pauses.resume()
    #expect(pauses.current(at: 0) == nil)
  }

  @Test func olderSettingsLeaveCaptureControlOff() throws {
    let old = #"{"isEnabled":true,"includesScreenshots":true}"#
    let decoded = try JSONDecoder().decode(AgentSettings.self, from: Data(old.utf8))
    #expect(decoded == AgentSettings(isEnabled: true, includesScreenshots: true, allowsCaptureControl: false))
    #expect(AgentSettings().allowsCaptureControl == false)
  }

  @Test func statusSaysHowFarHourSummariesReach() throws {
    let f = try AgentFixture()
    var tools = f.tools
    var settings = Settings()
    settings.excludedDomains = ["bank.example.com"]
    tools.host = AgentHost(settings: settings)
    let off = try tools.call("status", arguments: [:]).structured
    #expect(off["settings"]?["excluded_sites"] == 1)
    let digests = try #require(off["digests"])
    #expect(digests["state"] == "off")
    #expect(digests["tier"] == "standard")
    #expect(digests["digest_retention_days"] == ["hour": 90, "day": 365])
    // No digest yet: today's first active hour (09:00) is where summaries stop.
    #expect(digests["summarized_through"] == "2026-10-15 09:00")
    #expect(
      digests["pending_ranges"]
        == [["from": "2026-10-15 09:00", "to": "2026-10-15 10:00"], ["from": "2026-10-15 14:00", "to": "2026-10-15 15:00"]])
    #expect(digests["lag_minutes"] == 360)
    #expect(digests["failed_today"] == 0)

    // Turned on with an endpoint and a model: the MCP process never reads the key itself.
    settings.analysis.enabled = true
    settings.analysis.protocolKind = .responses
    settings.analysis.baseURL = "https://llm.example.test/v1"
    settings.analysis.model = "example-model-1"
    tools.host = AgentHost(settings: settings)
    let on = try #require(try tools.call("status", arguments: [:]).structured["digests"])
    #expect(on["state"] == "running")
    #expect(on["model"] == "example-model-1")
    #expect(on["spend_today"]?["calls"] == 0)

    settings.analysis.baseURL = ""
    tools.host = AgentHost(settings: settings)
    #expect(try tools.call("status", arguments: [:]).structured["digests"]?["state"] == "unconfigured")
  }
}
