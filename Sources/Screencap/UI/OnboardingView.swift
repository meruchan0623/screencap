import AppKit
import ApplicationServices
import ScreencapCore
import SwiftUI

/// The first launch, one step a screen: what Screencap is, the two permissions it needs (each step turns to done by
/// itself once the permission is granted), and where the app lives afterwards.
struct OnboardingView: View {
  enum Step: Int, CaseIterable {
    case welcome, screen, accessibility, automation, done
  }

  @State var step: Step
  /// Shows one step on its own and finishes after it, for a permission asked of somebody who was onboarded
  /// before that permission existed.
  var onlyStep: Step?
  var finish: () -> Void
  @State private var screenAllowed = CGPreflightScreenCaptureAccess()
  @State private var accessibilityAllowed = AXIsProcessTrusted()
  @State private var askedForScreen = false
  @State private var askedForAccessibility = false
  @State private var automationSummary = AutomationAccess.summary()
  @State private var askingAutomation = false

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)
      content.frame(maxWidth: 380).id(step).transition(.opacity)
      Spacer(minLength: 0)
      HStack(spacing: 6) {
        ForEach(onlyStep == nil ? Step.allCases : [], id: \.self) { item in
          Capsule().fill(item == step ? Theme.ink : Theme.ink6.opacity(0.4)).frame(width: item == step ? 16 : 6, height: 6)
        }
      }
      .animation(.snappy(duration: 0.25), value: step)
      .padding(.bottom, 28)
    }
    .frame(width: 560, height: 520)
    .background(Theme.page)
    .task {
      // Permissions granted in System Settings show up here within a second.
      while !Task.isCancelled {
        screenAllowed = CGPreflightScreenCaptureAccess()
        accessibilityAllowed = AXIsProcessTrusted()
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  @ViewBuilder var content: some View {
    switch step {
    case .welcome:
      page(
        icon: Image(nsImage: NSApp.applicationIconImage), title: L10n.text("Screencap remembers your day"),
        body: L10n.text("It captures the screen when something holds still, reads it on this Mac, and turns your day into the threads of your work and play.")) {
          Button(L10n.text("Get started")) { go(.screen) }.buttonStyle(PillStyle(prominent: true, height: 34))
        }
    case .screen:
      page(
        icon: symbol("rectangle.dashed.badge.record"), title: L10n.text("Allow screen recording"),
        body: L10n.text("Screenshots and screen text are kept on this Mac. Password managers and their web vaults are never captured.")) {
          if screenAllowed {
            done(L10n.text("Allowed")) { go(.accessibility) }
          } else {
            Button(L10n.text("Allow")) {
              askedForScreen = true
              CGRequestScreenCaptureAccess()
            }
            .buttonStyle(PillStyle(prominent: true, height: 34))
            if askedForScreen {
              Button(L10n.text("Allowed already? Reopen Screencap")) { Self.relaunch() }.buttonStyle(PillStyle())
            }
          }
        }
    case .accessibility:
      page(
        icon: symbol("macwindow"), title: L10n.text("Read window titles and pages"),
        body: L10n.text("With Accessibility, Screencap knows which document, chat or page was in front, without asking any app.")) {
          if accessibilityAllowed {
            done(L10n.text("Allowed")) { go(.automation) }
          } else {
            Button(L10n.text("Allow")) {
              askedForAccessibility = true
              AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            }
              .buttonStyle(PillStyle(prominent: true, height: 34))
            if askedForAccessibility,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
              Button(L10n.text("Open System Settings")) { NSWorkspace.shared.open(url) }.buttonStyle(PillStyle())
            }
            Button(L10n.text("Not now")) { go(.automation) }.buttonStyle(PillStyle())
          }
        }
    case .automation:
      page(
        icon: symbol("arrow.uturn.backward.square"), title: L10n.text("Jump back into your work"),
        body: L10n.format("Press %@ to pick up a thread where you left it. To put you back on the right page, Screencap asks your browser which tabs are open — macOS will ask you to allow that once per browser.", ResumePaletteController.shortcutName)) {
          if askingAutomation {
            Text(L10n.text("Answer the dialogs macOS is showing…")).font(.ui(13)).foregroundStyle(Theme.ink4)
          } else {
            Button(L10n.text("Allow")) {
              askingAutomation = true
              Task {
                let states = await AutomationAccess.request()
                automationSummary = AutomationAccess.outcome(of: states)
                askingAutomation = false
              }
            }
            .buttonStyle(PillStyle(prominent: true, height: 34))
            Text(L10n.text(automationSummary)).font(.ui(12)).foregroundStyle(Theme.ink5).multilineTextAlignment(.center)
              .fixedSize(horizontal: false, vertical: true)
            if !AutomationAccess.anyAllowed(), !AutomationAccess.anyUnasked() {
              Button(L10n.text("Open System Settings")) { AutomationAccess.openSettings() }.buttonStyle(PillStyle())
            }
            Button(L10n.text(AutomationAccess.anyAllowed() ? "Continue" : "Not now")) {
              if onlyStep == nil { go(.done) } else { finish() }
            }
            .buttonStyle(PillStyle())
          }
        }
    case .done:
      page(
        icon: Image(nsImage: MenuBarGlyph.image()).renderingMode(.template), title: L10n.text("Screencap is in your menu bar"),
        body: L10n.format("Click its icon, or press ⌥⌘S anywhere, to see today; press %@ to jump back into a thread. The first threads appear a few minutes after you start working.", ResumePaletteController.shortcutName)) {
          Button(L10n.text("Open today"), action: finish).buttonStyle(PillStyle(prominent: true, height: 34))
        }
    }
  }

  func page<Actions: View>(icon: Image, title: String, body: String, @ViewBuilder actions: () -> Actions) -> some View {
    VStack(spacing: 0) {
      icon.resizable().aspectRatio(contentMode: .fit).frame(width: 64, height: 64).foregroundStyle(Theme.ink2)
      Text(title).font(.system(size: 24, weight: .medium)).tracking(-0.3).foregroundStyle(Theme.ink)
        .multilineTextAlignment(.center).padding(.top, 22)
      Text(body).font(.ui(14)).foregroundStyle(Theme.ink4).multilineTextAlignment(.center).lineSpacing(3)
        .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
      VStack(spacing: 10) { actions() }.padding(.top, 28)
    }
  }

  func symbol(_ name: String) -> Image { Image(systemName: name).renderingMode(.template) }

  /// A step that is already satisfied: a check and the way on.
  func done(_ label: String, next: @escaping () -> Void) -> some View {
    VStack(spacing: 14) {
      Label(label, systemImage: "checkmark.circle.fill").font(.ui(13.5, .medium)).foregroundStyle(Theme.exact)
      Button(L10n.text("Continue"), action: next).buttonStyle(PillStyle(prominent: true, height: 34))
    }
  }

  func go(_ next: Step) { withAnimation(.easeOut(duration: 0.2)) { step = next } }

  /// macOS can need a fresh start before a new screen recording grant takes effect.
  static func relaunch() {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
      DispatchQueue.main.async { NSApp.terminate(nil) }
    }
  }
}
