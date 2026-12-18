import AppKit
import Combine
import Observation
import ScreencapCore
import SwiftUI

/// The settings being edited, shared by every pane, so a change in one pane is never undone by another pane's older
/// copy. A change is written to the store at once; a write from anywhere else (the menu-bar panel, onboarding) is read
/// back.
@MainActor
@Observable
final class SettingsState {
  var settings: ScreencapCore.Settings {
    didSet { commit(from: oldValue) }
  }
  /// After a change made here has been saved.
  @ObservationIgnored var onChange: () -> Void = {}
  /// After the language changed, from here or elsewhere: AppKit's own labels (tabs, window title) are set again.
  @ObservationIgnored var onLanguageChange: () -> Void = {}
  @ObservationIgnored private let store: SettingsStore
  @ObservationIgnored private var subscription: AnyCancellable?

  init(store: SettingsStore) {
    self.store = store
    settings = store.current
    // Any defaults write in the process posts this, window frames included, so it only rereads the settings.
    // Posted on whichever thread wrote (Sparkle writes from its own), so it is brought to the main thread first.
    subscription = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in MainActor.assumeIsolated { self?.reread() } }
  }

  func reread() {
    let latest = store.current
    if settings != latest { settings = latest }
  }

  private func commit(from old: ScreencapCore.Settings) {
    let value = settings
    let languageChanged = old.language != value.language
    // Read back from the store: already saved, and the language is applied by `LanguageState` itself.
    guard value != store.current else {
      if languageChanged { onLanguageChange() }
      return
    }
    store.update { $0 = value }
    if languageChanged {
      LanguageState.shared.set(value.language)
      L10n.apply(toBundle: value.language)
      onLanguageChange()
    }
    onChange()
  }
}

/// The settings window: a toolbar of panes as in the settings of Mac apps, each pane a SwiftUI form. The window is
/// titled with the pane shown, and opens on the pane last looked at.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
  static let defaultSize = NSSize(width: 660, height: 640)
  static let minimumSize = NSSize(width: 600, height: 420)
  let state: SettingsState
  /// When the window closes.
  var onClose: () -> Void = {}
  private let tabs: SettingsTabController

  /// `onChange` runs after each change is saved, so the app can apply it.
  init(model: AppModel, onChange: @escaping () -> Void) {
    let state = SettingsState(store: model.settings)
    state.onChange = onChange
    let tabs = SettingsTabController()
    let remembered = UserDefaults.standard.string(forKey: SettingsTabController.paneKey).flatMap(SettingsPane.init(rawValue:))
    tabs.tabStyle = .toolbar
    for pane in SettingsPane.allCases {
      // The forms scroll, so they report no size of their own: the window keeps the size it is given.
      let hosting = NSHostingController(rootView: SettingsPaneView(pane: pane, model: model, state: state))
      hosting.sizingOptions = []
      hosting.preferredContentSize = Self.defaultSize
      let item = NSTabViewItem(viewController: hosting)
      item.identifier = pane.rawValue
      item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: nil)
      tabs.addTabViewItem(item)
    }
    tabs.selectedTabViewItemIndex = SettingsPane.allCases.firstIndex(of: remembered ?? .general) ?? 0
    self.state = state
    self.tabs = tabs

    let window = NSWindow(contentViewController: tabs)
    window.styleMask = [.titled, .closable, .resizable]
    window.toolbarStyle = .preference
    window.contentMinSize = Self.minimumSize
    window.isReleasedWhenClosed = false
    // One size at each launch, kept while the app runs; the tab controller keeps it from pane to pane.
    window.setContentSize(Self.defaultSize)
    window.center()
    super.init(window: window)
    window.delegate = self
    state.onLanguageChange = { [weak self] in self?.relabel() }
    relabel()
    // Only now: putting the panes in a window selects one again.
    tabs.remembersPane = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  func show() {
    showWindow(nil)
    window?.makeKeyAndOrderFront(nil)
  }

  /// Tab names and the window's title in the language now chosen.
  func relabel() {
    let language = state.settings.language
    for item in tabs.tabViewItems {
      guard let pane = (item.identifier as? String).flatMap(SettingsPane.init(rawValue:)) else { continue }
      let title = pane.title(in: language)
      item.label = title
      item.viewController?.title = title
    }
    tabs.showTitle()
  }

  func windowWillClose(_ notification: Notification) {
    onClose()
  }
}

/// The panes as toolbar tabs. Each pane is shown at the window's present size, which the person may have changed:
/// left alone, the tab controller would size the window to the pane's form, which scrolls and so has next to no
/// height of its own.
final class SettingsTabController: NSTabViewController {
  static let paneKey = "settingsPane"
  /// Off while the window is being put together, which selects panes on its own.
  var remembersPane = false

  override func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
    if isViewLoaded, let size = view.window?.contentLayoutRect.size, size.width > 0, size.height > 0,
      let pane = tabViewItem?.viewController
    {
      pane.preferredContentSize = size
      pane.view.setFrameSize(size)
    }
    super.tabView(tabView, willSelect: tabViewItem)
  }

  override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
    super.tabView(tabView, didSelect: tabViewItem)
    showTitle()
    if remembersPane, let pane = tabViewItem?.identifier as? String {
      UserDefaults.standard.set(pane, forKey: Self.paneKey)
    }
  }

  /// The window is titled with the pane shown, as in the settings of Mac apps.
  func showTitle() {
    let index = selectedTabViewItemIndex
    guard tabViewItems.indices.contains(index) else { return }
    let label = tabViewItems[index].label
    title = label
    view.window?.title = label
  }
}
