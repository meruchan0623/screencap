import AppKit
import ScreencapCore
import SwiftUI

/// Settings' Agents section: whether agents may read the history and see screenshots, connecting agent apps, and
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

  private var installer: AgentInstaller { MCPCommand.installer }
  private var log: AgentAccessLog { AgentAccessLog(location: location) }

  var body: some View {
    Section(L10n.text("Agents", language: language)) {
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
      ForEach(AgentClient.allCases) { client in row(client) }
      LabeledContent(L10n.text("Claude Code by hand", language: language)) {
        HStack {
          Text(installer.claudeCodeCommand)
            .font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
          Button(L10n.text(copied ? "Copied" : "Copy", language: language)) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(installer.claudeCodeCommand, forType: .string)
            copied = true
          }
        }
      }
      if let message { Text(L10n.text(message, language: language)).font(.caption).foregroundStyle(.secondary) }
      if !reads.isEmpty {
        VStack(alignment: .leading, spacing: 4) {
          HStack {
            Text(L10n.text("Recent reads", language: language)).font(.caption.weight(.semibold))
            Spacer()
            Button(L10n.text("Clear", language: language)) {
              log.clear()
              reads = []
            }
            .buttonStyle(.link).font(.caption)
          }
          ForEach(Array(reads.enumerated()), id: \.offset) { _, entry in
            HStack(alignment: .firstTextBaseline, spacing: 6) {
              Text(Self.when(entry.at)).monospacedDigit().foregroundStyle(.secondary)
              Text(entry.client).fontWeight(.medium)
              Text(entry.summary).foregroundStyle(entry.allowed ? .secondary : Color.orange).lineLimit(1).truncationMode(.tail)
            }
            .font(.caption)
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
