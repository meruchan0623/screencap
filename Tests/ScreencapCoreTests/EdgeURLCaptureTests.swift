import Foundation
import Testing

@testable import ScreencapCore

@Suite struct EdgeURLCaptureTests {
  @Test(arguments: [
    "com.microsoft.edgemac",
    "com.microsoft.edgemac.Beta",
    "com.microsoft.edgemac.Dev",
    "com.microsoft.edgemac.Canary",
  ])
  func edgeVariantsAreRecognizedForAXURLCapture(_ bundleID: String) {
    #expect(PrivateWindows.browsers[bundleID] == .chromium)
    #expect(PrivateWindows.chromiumBundleIDs.contains(bundleID))
    #expect(PrivateWindows.urlCapableBundleIDs.contains(bundleID))
    #expect(PrivateWindows.isPrivate(bundleID: bundleID, title: "Docs - Microsoft Edge (InPrivate)"))
    #expect(!PrivateWindows.isPrivate(bundleID: bundleID, title: "Docs - Microsoft Edge"))
  }

  @Test func browserCatalogPartitionsChromiumSafariAndFirefox() {
    let expectedChromium = [
      "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
      "org.chromium.Chromium", "com.brave.Browser", "com.brave.Browser.beta", "com.brave.Browser.nightly",
      "com.microsoft.edgemac", "com.microsoft.edgemac.Beta", "com.microsoft.edgemac.Dev",
      "com.microsoft.edgemac.Canary", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
      "com.operasoftware.OperaGX", "company.thebrowser.Browser", "company.thebrowser.dia",
    ]
    for bundleID in expectedChromium {
      #expect(PrivateWindows.chromiumBundleIDs.contains(bundleID))
      #expect(PrivateWindows.urlCapableBundleIDs.contains(bundleID))
    }

    for safari in ["com.apple.Safari", "com.apple.SafariTechnologyPreview"] {
      #expect(!PrivateWindows.chromiumBundleIDs.contains(safari))
      #expect(PrivateWindows.urlCapableBundleIDs.contains(safari))
    }

    for firefox in ["org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "app.zen-browser.zen"] {
      #expect(!PrivateWindows.chromiumBundleIDs.contains(firefox))
      #expect(!PrivateWindows.urlCapableBundleIDs.contains(firefox))
    }
  }

  @Test func edgeVariantsAreNotTreatedAsGenericElectronApps() throws {
    let fakeBundle = FileManager.default.temporaryDirectory
      .appendingPathComponent("EdgeFake-\(UUID().uuidString).app")
    let electronFramework = fakeBundle.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
    try FileManager.default.createDirectory(at: electronFramework, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fakeBundle) }

    for bundleID in [
      "com.microsoft.edgemac", "com.microsoft.edgemac.Beta",
      "com.microsoft.edgemac.Dev", "com.microsoft.edgemac.Canary",
    ] {
      #expect(!ElectronAccessibility.shouldEnable(bundleID: bundleID, bundleURL: fakeBundle))
    }
  }
}
