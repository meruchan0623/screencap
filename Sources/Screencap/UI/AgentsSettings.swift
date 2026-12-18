import AppKit
import ScreencapCore
import SwiftUI

/// Settings' AI Agents pane: whether agents may read the history and see screenshots, connecting agent apps, and
/// which agent read what lately.
struct AgentsSection: View {
  @Binding var access: AgentSettings
  let location: StoreLocation
  let language: AppLanguage
  @State private var statuses: [AgentClient: AgentInstaller.Status] = [:]
  @State private var working: AgentClient?
  @State private var message: String?
  @State private var reads: [AgentAccessLog.Entry] = []
  @State private var copied = false
  @State private var chosen: ManualSetup.Client = .claudeCode

  private var installer: AgentInstaller { MCPCommand.installer }
  private var log: AgentAccessLog { AgentAccessLog(location: location) }

  var body: some View {
    Group {
      Section(L10n.text("Access", language: language)) {
        Toggle(L10n.text("Let agents read my history", language: language), isOn: $access.isEnabled)
        Toggle(L10n.text("Include screenshots", language: language), isOn: $access.includesScreenshots)
          .disabled(!access.isEnabled)
        Toggle(L10n.text("Let agents pause capture", language: language), isOn: $access.allowsCaptureControl)
          .disabled(!access.isEnabled)
        Text(
          L10n.text("Connected agents, such as Claude Code or Cursor, can search what was on your screen and read your days and threads when you ask them something. They send what they read to their own AI provider, and they cannot change anything in Screencap.", language: language)
        )
        .font(.caption).foregroundStyle(.secondary)
        if access.allowsCaptureControl {
          Text(L10n.text("Agents can pause Screencap for up to a day when you ask them, and resume a pause they set. They can never end a pause you set yourself.", language: language))
            .font(.caption).foregroundStyle(.secondary)
        }
      }
      Section(L10n.text("Connect an agent", language: language)) {
        ForEach(AgentClient.allCases) { client in row(client) }
        if let message { Text(L10n.text(message, language: language)).font(.caption).foregroundStyle(.secondary) }
      }
      Section(L10n.text("Setup guide", language: language)) { guide }
      if !reads.isEmpty {
        Section(L10n.text("Recent reads", language: language)) {
          ForEach(Array(reads.enumerated()), id: \.offset) { _, entry in
            HStack(alignment: .firstTextBaseline, spacing: 6) {
              Text(Self.when(entry.at)).monospacedDigit().foregroundStyle(.secondary)
              Text(entry.client).fontWeight(.medium)
              Text(entry.summary).foregroundStyle(entry.allowed ? .secondary : Color.orange).lineLimit(1).truncationMode(.tail)
            }
            .font(.caption)
          }
          HStack {
            Spacer()
            Button(L10n.text("Clear", language: language)) {
              log.clear()
              reads = []
            }
            .buttonStyle(.link).font(.caption)
          }
        }
      }
    }
    .task { await refreshStatuses() }
    .task {
      while !Task.isCancelled {
        reads = log.recent(8)
        try? await Task.sleep(for: .seconds(5))
      }
    }
  }

  /// What agents get from this, the three steps, and the setup to copy for apps Connect can't reach.
  @ViewBuilder var guide: some View {
    let setups = installer.manualSetups
    let setup = setups.first { $0.client == chosen } ?? setups[0]
    Text(L10n.text("An agent such as Claude Code can look things up in your screen history when you ask it. It talks to Screencap through MCP, a standard way for AI apps to use other apps.", language: language))
    VStack(alignment: .leading, spacing: 4) {
      Text(L10n.text("1. Turn on “Let agents read my history” above.", language: language))
      Text(L10n.text("2. Click Connect next to your agent, or copy the setup below for other apps.", language: language))
      Text(L10n.text("3. Restart the agent app, then ask it something like “What did I work on yesterday afternoon?”", language: language))
    }
    if !access.isEnabled {
      Text(L10n.text("Access is off right now, so agents get an error until you turn on “Let agents read my history”.", language: language))
        .foregroundStyle(Color.orange)
    }
    Picker(L10n.text("Set up by hand for", language: language), selection: $chosen) {
      ForEach(setups) { Text(L10n.text($0.name, language: language)).tag($0.client) }
    }
    Text(Self.instruction(setup, language: language)).font(.caption).foregroundStyle(.secondary)
    Text(setup.snippet)
      .font(.caption.monospaced()).textSelection(.enabled)
      .frame(maxWidth: .infinity, alignment: .leading)
    HStack {
      Spacer()
      Button(L10n.text(copied ? "Copied" : "Copy", language: language)) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(setup.snippet, forType: .string)
        copied = true
      }
    }
    Text(L10n.text("To check it worked, the agent shows “Connected” above and what it reads appears under Recent reads. You can also run Screencap mcp status in Terminal.", language: language))
      .font(.caption).foregroundStyle(.secondary)
  }

  static func instruction(_ setup: ManualSetup, language: AppLanguage) -> String {
    if let file = setup.file { return L10n.format("Add this to %@, keeping what is already there.", file, language: language) }
    switch setup.client {
    case .claudeCode: return L10n.text("Paste this into Terminal.", language: language)
    default: return L10n.text("In the app's MCP settings, add a local (stdio) server with this command and argument.", language: language)
    }
  }

  @ViewBuilder func row(_ client: AgentClient) -> some View {
    let status = statuses[client]
    LabeledContent(client.name) {
      HStack {
        Text(L10n.text(Self.label(status), language: language)).font(.caption).foregroundStyle(.secondary)
        Button(L10n.text(working == client ? "Working…" : status == .connected ? "Disconnect" : "Connect", language: language)) { toggle(client, connected: status == .connected) }
          .disabled(working != nil || status == nil || status == .missing)
      }
    }
  }

  static func label(_ status: AgentInstaller.Status?) -> String {
    switch status {
    case nil: "Checking…"
    case .missing: "Not installed"
    case .disconnected: "Not connected"
    case .connected: "Connected"
    case .connectedElsewhere: "Set to another Screencap"
    }
  }

  static func when(_ at: Double) -> String {
    let date = Date(timeIntervalSince1970: at)
    return Calendar.current.isDateInToday(date)
      ? date.formatted(date: .omitted, time: .shortened) : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
  }

  func toggle(_ client: AgentClient, connected: Bool) {
    working = client
    let installer = self.installer
    Task {
      let result = await Task.detached { () -> String in
        do { return connected ? try installer.uninstall(client) : try installer.install(client) } catch { return String(describing: error) }
      }.value
      message = result
      working = nil
      await refreshStatuses()
    }
  }

  /// Looking for Claude Code can start a login shell, so statuses are read off the main thread.
  func refreshStatuses() async {
    let installer = self.installer
    let found = await Task.detached {
      Dictionary(uniqueKeysWithValues: AgentClient.allCases.map { ($0, installer.status($0)) })
    }.value
    statuses = found
  }
}
