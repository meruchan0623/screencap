import Foundation
import Testing

@testable import ScreencapCore

@Suite struct ElectronAccessibilityTests {
  /// A fake app bundle with the given directories inside `Contents`.
  func bundle(_ name: String, _ directories: [String]) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("screencap-tests-\(UUID().uuidString)").appendingPathComponent("\(name).app")
    for directory in directories {
      try FileManager.default.createDirectory(
        at: url.appendingPathComponent("Contents").appendingPathComponent(directory), withIntermediateDirectories: true)
    }
    return url
  }

  @Test func asksElectronAppsButNotBrowsersOrEditors() throws {
    let slack = try bundle("Slack", ["Frameworks/Electron Framework.framework"])
    let native = try bundle("Notes", ["Frameworks/Other.framework"])
    let editor = try bundle("Code", ["Frameworks/Electron Framework.framework", "Resources/app/out/vs/workbench"])
    let chrome = try bundle("Google Chrome", ["Frameworks/Electron Framework.framework"])

    #expect(ElectronAccessibility.isElectron(bundleURL: slack))
    #expect(!ElectronAccessibility.isElectron(bundleURL: native))
    #expect(ElectronAccessibility.shouldEnable(bundleID: "com.tinyspeck.slackmacgap", bundleURL: slack))
    #expect(!ElectronAccessibility.shouldEnable(bundleID: "com.apple.Notes", bundleURL: native))
    #expect(!ElectronAccessibility.shouldEnable(bundleID: "com.example.fork", bundleURL: editor))
    #expect(!ElectronAccessibility.shouldEnable(bundleID: "com.google.Chrome", bundleURL: chrome))
    #expect(!ElectronAccessibility.shouldEnable(bundleID: "com.microsoft.VSCode", bundleURL: slack))
    #expect(!ElectronAccessibility.shouldEnable(bundleID: "com.tinyspeck.slackmacgap", bundleURL: nil))
  }

  @Test func asksEachProcessOnceAndLooksAtItsBundleOnce() {
    let ledger = ElectronAccessibility.Ledger(attempts: 3)
    var looks = 0
    func ask(_ pid: Int32, _ bundleID: String, eligible: Bool) -> Bool {
      ledger.shouldAsk(pid: pid, bundleID: bundleID) {
        looks += 1
        return eligible
      }
    }

    #expect(ask(10, "com.tinyspeck.slackmacgap", eligible: true))
    ledger.record(pid: 10, .enabled)
    #expect(!ask(10, "com.tinyspeck.slackmacgap", eligible: true))
    #expect(looks == 1)

    // Not Electron: never asked, and its bundle is looked at once.
    #expect(!ask(11, "com.apple.Notes", eligible: false))
    #expect(!ask(11, "com.apple.Notes", eligible: false))
    #expect(looks == 2)

    // An app that answered without the attribute is not asked again.
    #expect(ask(12, "com.example.old-electron", eligible: true))
    ledger.record(pid: 12, .refused)
    #expect(!ask(12, "com.example.old-electron", eligible: true))

    // A busy app is asked again, up to three times in all.
    #expect(ask(13, "com.hnc.Discord", eligible: true))
    ledger.record(pid: 13, .noAnswer)
    #expect(ask(13, "com.hnc.Discord", eligible: true))
    ledger.record(pid: 13, .noAnswer)
    #expect(ask(13, "com.hnc.Discord", eligible: true))
    ledger.record(pid: 13, .noAnswer)
    #expect(!ask(13, "com.hnc.Discord", eligible: true))

    // A reused process id with another app is a new process.
    #expect(ask(10, "com.hnc.Discord", eligible: true))
  }

  @Test func startsOverPastItsCapacity() {
    let ledger = ElectronAccessibility.Ledger(attempts: 1, capacity: 2)
    #expect(ledger.shouldAsk(pid: 1, bundleID: "a") { true })
    ledger.record(pid: 1, .enabled)
    #expect(!ledger.shouldAsk(pid: 2, bundleID: "b") { false })
    #expect(!ledger.shouldAsk(pid: 1, bundleID: "a") { true })
    // A third process clears the ledger; the first is asked once more.
    #expect(ledger.shouldAsk(pid: 3, bundleID: "c") { true })
    #expect(ledger.shouldAsk(pid: 1, bundleID: "a") { true })
  }
}
