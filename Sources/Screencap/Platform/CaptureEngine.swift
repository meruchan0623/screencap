import AppKit
import Carbon
import ScreencapCore

/// Runs capture: decides when to take a capture, takes it, records it, and keeps OCR flowing.
///
/// When to capture is `DwellScheduler`'s call, from a once-a-second read of the input counters and the view changes
/// `ContextMonitor` reports; wake and unlock capture at once.
@MainActor
final class CaptureEngine {
  let database: AppDatabase
  let location: StoreLocation
  let settings: SettingsStore
  let monitor = ContextMonitor()
  private let capturer: ScreenCapturer
  private let recorder: CaptureRecorder
  private let ocr: OCRRunner

  /// Called after each recorded focused capture and after each OCR batch, so understanding can advance.
  var onEvidence: (() -> Void)?

  private(set) var pausedUntil: Date?
  private(set) var lastCaptureAt: Date?
  private(set) var capturesThisRun = 0
  private var currentBlock: MarkerKind?
  private var lastCountedDay: String?
  /// The place and input counters at the last accessibility read.
  private var lastAXRead: (key: String, counts: InputCounts)?
  private let privateWindows = PrivateWindowScanner()
  private var isAsleep = false
  private var isLocked = false
  /// Asleep, locked by notification, or locked as the window server reports it now (a lock notification can be
  /// missed, and a wake comes before the unlock).
  private var screenUnavailable: Bool { isAsleep || isLocked || Self.sessionIsLocked() }
  private var pollTimer: Timer?
  private var ocrTimer: Timer?
  private var scheduler: DwellScheduler
  private var lastCounts: InputCounts?
  private var isCapturing = false
  private var isRunningOCR = false
  /// Set by a marker that ends the activity (sleep, lock), so the next frame is kept even if it repeats the last one.
  private var startsAfterBreak = false
  /// When every display was last captured. Event captures take only the focused display, and while someone is busy
  /// they keep the timer from ever firing, so the other displays are swept on their own clock instead.
  private var lastAllDisplaysAt: Date?
  /// When each display last showed activity: it held the focused window or the pointer, or its screen changed.
  private var displayActiveAt: [CGDirectDisplayID: Date] = [:]
  /// When the displays left alone were last looked at again (`dormantRecheck`).
  private var lastDormantCheckAt: Date?
  /// A display with no activity for this long is dormant: sweeps leave it out, saving its screenshot and OCR.
  private static let dormantAfter: TimeInterval = 600
  /// Dormant displays are still looked at this often, so a screen that changes on its own (a chat, a dashboard)
  /// wakes up; an unchanged one costs only the screenshot, not a read.
  private static let dormantRecheck: TimeInterval = 600
  private let sharedPause = CapturePauseStore()
  private var screenObserver: NSObjectProtocol?
  private var retryObserver: NSObjectProtocol?

  init(location: StoreLocation, database: AppDatabase, settings: SettingsStore, ocrHelper: URL) {
    self.location = location
    self.database = database
    self.settings = settings
    var rules = DwellScheduler.Rules()
    rules.fallback = settings.current.captureInterval
    scheduler = DwellScheduler(rules: rules)
    capturer = ScreenCapturer(excludedBundleIDs: settings.current.allExcludedBundleIDs)
    let textOnly = settings.current.textOnlyMode
    var reading = EvidenceReading()
    reading.changedShare = 0.15
    reading.perHour = 60
    reading.burst = 4
    recorder = CaptureRecorder(database: database, location: location, reading: reading, textOnlyMode: textOnly)
    ocr = OCRRunner(database: database, location: location, helperURL: ocrHelper, textOnlyMode: textOnly)
  }

  /// Paused here, or by another process (`Screencap mcp`, the menu) through the shared pause in the app's defaults.
  var isPaused: Bool { (pausedUntil.map { $0 > Date() } ?? false) || sharedPause.isPaused() }

  func start() {
    mark(.launched)
    monitor.onContextChange = { [weak self] _ in self?.contextChanged() }
    monitor.onViewChange = { [weak self] _ in self?.scheduler.viewChanged(at: Date().timeIntervalSince1970) }
    screenObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        Task { await self.capturer.invalidate() }
      }
    }
    retryObserver = NotificationCenter.default.addObserver(forName: .ocrRetryRequested, object: nil, queue: .main) {
      [weak self] note in
      let id = note.object as? String
      MainActor.assumeIsolated {
        guard let self, let id else { return }
        self.retryOCR(captureID: id)
      }
    }
    monitor.onMarker = { [weak self] kind in self?.lifecycle(kind) }
    monitor.onApplicationsChanged = { [weak self] in
      guard let self else { return }
      Task { await self.capturer.invalidate() }
    }
    monitor.start()
    lastCounts = InputCounts.read()
    pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.poll() }
    }
    pollTimer?.tolerance = 0.2
    ocrTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.runOCR() }
    }
    ocrTimer?.tolerance = 5
    recoverOCR()
    poll()
  }

  /// Launch-time OCR housekeeping: temporary images a quit left behind, text-only captures whose picture went with
  /// the last run, and failed frames that are still stored, which get one more try (see `requeueFailedOCR`).
  private func recoverOCR() {
    // Synchronous, before the first capture: a text-only capture taken meanwhile is pending without a frame too.
    OCRRunner.removeStaleTemporaryImages(olderThan: 0)
    do {
      let stranded = try database.failStrandedOCR()
      let requeued = try database.requeueFailedOCR()
      if stranded > 0 || requeued > 0 {
        Log.capture.info("OCR recovery: \(stranded) stranded marked failed, \(requeued) failed frames queued again")
      }
      if requeued > 0 { runOCR() }
    } catch {
      Log.capture.error("OCR recovery failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Reads a failed capture's stored frame again (the text viewer's Retry). False when there is no frame to read.
  @discardableResult
  func retryOCR(captureID: String) -> Bool {
    guard (try? database.retryOCR(captureID: captureID)) == true else { return false }
    runOCR()
    return true
  }

  /// Reads the input counters and takes the capture the scheduler says is due.
  private func poll() {
    let now = Date().timeIntervalSince1970
    let counts = InputCounts.read()
    if let lastCounts { scheduler.observe(counts.since(lastCounts), at: now) }
    lastCounts = counts
    guard !screenUnavailable, let trigger = scheduler.due(at: now) else { return }
    capture(trigger)
  }

  /// CPU seconds of the OCR helper while it is still running; a finished helper counts in the process's children.
  func liveOCRCPUSeconds() async -> Double {
    await ocr.liveHelperCPUSeconds()
  }

  func stopOCRHelper() async {
    await ocr.stopHelper()
  }

  func stop() {
    if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
    if let retryObserver { NotificationCenter.default.removeObserver(retryObserver) }
    mark(.quit)
    pollTimer?.invalidate()
    ocrTimer?.invalidate()
  }

  func pause(for duration: TimeInterval?) {
    pausedUntil = duration.map { Date().addingTimeInterval($0) } ?? .distantFuture
    mark(.paused)
  }

  func resume() {
    pausedUntil = nil
    sharedPause.resume()
    mark(.resumed)
    capture(.manual)
  }

  /// After captures were deleted ("Forget last 10 minutes"): the recorder's remembered last kept and read frames may
  /// be gone, and a repeat of one would be stored as `duplicateOf` a missing row. Forget them now, and treat the next
  /// capture as one after a break in case a capture is already in flight.
  func historyForgotten() {
    startsAfterBreak = true
    let recorder = recorder
    Task { await recorder.forgetKeptFrames() }
  }

  func applySettings() async {
    let current = settings.current
    scheduler.rules.fallback = current.captureInterval
    await capturer.setExcluded(current.allExcludedBundleIDs)
    await recorder.setTextOnlyMode(current.textOnlyMode)
    await ocr.setTextOnlyMode(current.textOnlyMode)
  }

  func capture(_ trigger: CaptureTrigger) {
    guard !isCapturing else { return }
    let current = settings.current
    var state = CaptureGate.State()
    state.isPaused = isPaused
    state.isScreenUnavailable = screenUnavailable
    state.secondsSinceInput = CGEventSource.secondsSinceLastEventType(
      .combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    state.isSecureInputOn = IsSecureEventInputEnabled()
    state.hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    state.context = monitor.readContext()
    state.excludedBundleIDs = current.allExcludedBundleIDs
    state.excludedDomains = current.excludedDomains
    state.isAuthDialogShown = SystemPrompts.isAuthPromptShown()
    let privateScan = privateWindows.scan()
    state.isFocusedWindowPrivate = privateScan.isFocusedWindowPrivate
    if trigger == .manual { state.secondsSinceInput = 0 }
    if let reason = CaptureGate.reason(state) {
      let kind = reason.marker
      if currentBlock != kind { mark(kind) }
      currentBlock = kind
      let now = Date().timeIntervalSince1970
      scheduler.blocked(at: now)
      // A pause counts only while someone is at the Mac: an idle night of pause is not a night of kept-out moments.
      if reason != .paused || state.secondsSinceInput < CaptureGate.idleAfter { countBlocked(reason, at: now) }
      return
    }
    let resumedAfterBlock = currentBlock != nil || startsAfterBreak
    currentBlock = nil
    startsAfterBreak = false
    isCapturing = true
    let context = state.context
    let textOnly = current.textOnlyMode
    let frontmost = NSWorkspace.shared.frontmostApplication
    // The focused window's own text, read on its own queue while the screen is captured (`AXTextReader`). A timer
    // capture of the same place with no input since the last read most likely repeats it, and skips the read.
    let counts = InputCounts.read()
    if resumedAfterBlock { lastAXRead = nil }
    let unchanged = trigger != .manual && lastAXRead.map { $0.key == context.key && $0.counts == counts } ?? false
    if !unchanged { lastAXRead = (context.key, counts) }
    let axRead: Task<AXCapture?, Never>? = unchanged ? nil : frontmost.map { app in
      let pid = app.processIdentifier
      let bundleID = app.bundleIdentifier
      return Task.detached(priority: .utility) { await AXTextReader.read(pid: pid, bundleID: bundleID) }
    }
    let focusedWindow = frontmost.flatMap { FocusedDisplay.focusedWindow(forProcess: $0.processIdentifier) }
    let focused = focusedWindow?.displayID
    let at = Date()
    lastCaptureAt = at
    // Every display at least once per capture interval, whatever triggered this capture.
    let allDisplays =
      trigger == .timer || resumedAfterBlock
      || lastAllDisplaysAt.map { at.timeIntervalSince($0) >= scheduler.rules.fallback } ?? true
    if allDisplays { lastAllDisplaysAt = at }
    for id in [focused, Self.pointerDisplayID()].compactMap({ $0 }) { displayActiveAt[id] = at }
    var skippedDisplays: Set<CGDirectDisplayID> = []
    if allDisplays {
      let dormant = displayActiveAt.filter { at.timeIntervalSince($0.value) >= Self.dormantAfter }.keys
      if lastDormantCheckAt.map({ at.timeIntervalSince($0) >= Self.dormantRecheck }) ?? true {
        lastDormantCheckAt = at
      } else {
        skippedDisplays = Set(dormant)
      }
    }
    let isAnchor = scheduler.captured(trigger, place: context.placeKey, at: at.timeIntervalSince1970)
    // Each other display is labelled with the window on top of it, not with the app in front.
    var displayContexts: [CGDirectDisplayID: ForegroundContext] = [:]
    if allDisplays {
      for id in Self.activeDisplayIDs() where id != focused && !skippedDisplays.contains(id) {
        displayContexts[id] = monitor.context(
          onDisplay: id, excludedBundleIDs: current.allExcludedBundleIDs, privateScan: privateScan)
      }
    }
    let excludedDomains = current.excludedDomains
    Task {
      defer { Task { @MainActor in self.isCapturing = false } }
      do {
        if resumedAfterBlock { await recorder.forgetKeptFrames() }
        await recorder.setTextOnlyMode(textOnly)
        await ocr.setTextOnlyMode(textOnly)
        let frames = try await capturer.capture(focusedDisplayID: focused, allDisplays: allDisplays, skipping: skippedDisplays, privateScan: privateScan)
        let ax = await axRead?.value
        var ephemeralJobs: [(id: String, image: CGImage, window: ScreenRect?)] = []
        var hasPendingDiskOCR = false
        for frame in frames {
          let frameContext = frame.isFocused ? context : displayContexts[frame.displayID] ?? ForegroundContext()
          // The gate checked only the page in front; a left-out site on top of another display is not kept either.
          if !frame.isFocused, CaptureGate.isExcludedSite(host: frameContext.urlHost, domains: excludedDomains) { continue }
          let window = frame.isFocused ? focusedWindow?.window : nil
          let recorded = try await recorder.record(
            CapturedFrame(
              image: frame.image, displayID: frame.displayID, isFocusedDisplay: frame.isFocused, context: frameContext,
              trigger: trigger, at: at.timeIntervalSince1970, window: window,
              isAnchor: isAnchor, ax: frame.isFocused ? ax : nil))
          // A new screen is activity; after a break every frame is new, so it says nothing then.
          let changed = recorded.duplicateOf == nil && !resumedAfterBlock
          await MainActor.run {
            if changed || self.displayActiveAt[frame.displayID] == nil { self.displayActiveAt[frame.displayID] = at }
          }
          if recorded.ocrState == .pending {
            if textOnly {
              ephemeralJobs.append((recorded.id, frame.image, window))
            } else {
              hasPendingDiskOCR = true
            }
          }
        }
        await MainActor.run {
          self.isCapturing = false
          self.capturesThisRun += 1
          self.onEvidence?()
          if hasPendingDiskOCR { self.runOCR() }
        }
        if !ephemeralJobs.isEmpty {
          let ocr = self.ocr
          Task.detached(priority: .utility) { [weak engine = self] in
            for job in ephemeralJobs {
              do {
                try await ocr.recognizeEphemeral(captureID: job.id, image: job.image, window: job.window)
              } catch {
                Log.capture.error("ephemeral OCR failed for \(job.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
              }
            }
            await MainActor.run { engine?.onEvidence?() }
          }
        }
      } catch {
        Log.capture.error("capture failed: \(error.localizedDescription, privacy: .public)")
        await capturer.invalidate()
      }
    }
  }

  /// Today's tally of captures kept out, by reason, written off the main thread (`AppDatabase.countBlockedCapture`).
  /// The first count of a day also drops tallies older than 60 days.
  private func countBlocked(_ reason: CaptureGate.BlockReason, at now: Double) {
    guard reason.isCounted else { return }
    let database = database
    let today = TimeFormatter().day(now)
    let prune = lastCountedDay != today
    lastCountedDay = today
    Task.detached(priority: .utility) {
      do {
        try database.countBlockedCapture(reason, at: now)
        if prune { try database.pruneBlockedCaptures(before: TimeFormatter().day(now - 60 * 86_400)) }
      } catch {
        Log.capture.error("blocked-capture count failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  private static func activeDisplayIDs() -> [CGDirectDisplayID] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
    return Array(ids.prefix(Int(count)))
  }

  /// The display under the pointer.
  private static func pointerDisplayID() -> CGDirectDisplayID? {
    guard let point = CGEvent(source: nil)?.location else { return nil }
    var displayID: CGDirectDisplayID = 0
    var count: UInt32 = 0
    guard CGGetDisplaysWithPoint(point, 1, &displayID, &count) == .success, count > 0 else { return nil }
    return displayID
  }

  private func contextChanged() {
    // A new app or site may have opened windows (a private browser window among them) that the cached list lacks.
    Task { await capturer.invalidate() }
  }

  private func lifecycle(_ kind: MarkerKind) {
    switch kind {
    case .sleep: isAsleep = true
    case .wake: isAsleep = false
    case .screenLocked: isLocked = true
    case .screenUnlocked: isLocked = false
    default: break
    }
    if kind.breaksActivity { startsAfterBreak = true }
    mark(kind)
    if !screenUnavailable, kind == .wake || kind == .screenUnlocked { capture(.contextSwitch) }
  }

  static func sessionIsLocked() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return (session["CGSSessionScreenIsLocked"] as? Bool) == true || (session["kCGSSessionOnConsoleKey"] as? Bool) == false
  }

  private func mark(_ kind: MarkerKind) {
    do { try database.insert(Marker(at: Date().timeIntervalSince1970, kind: kind)) } catch {
      Log.capture.error("marker write failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  func runOCR() {
    guard !isRunningOCR else { return }
    isRunningOCR = true
    Task {
      defer { Task { @MainActor in self.isRunningOCR = false } }
      do {
        let done = try await ocr.runBatch()
        if !done.isEmpty { await MainActor.run { self.onEvidence?() } }
      } catch {
        Log.capture.error("OCR batch failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }
}

/// Window-server event counters since login. Reading them needs no permission and costs about 0.1 µs.
struct InputCounts: Equatable {
  var keys: UInt32
  var clicks: UInt32
  var scrolls: UInt32

  static func read() -> InputCounts {
    func count(_ types: [CGEventType]) -> UInt32 {
      types.reduce(0) { $0 &+ CGEventSource.counterForEventType(.combinedSessionState, eventType: $1) }
    }
    return InputCounts(
      keys: count([.keyDown]), clicks: count([.leftMouseDown, .rightMouseDown, .otherMouseDown]),
      scrolls: count([.scrollWheel]))
  }

  func since(_ earlier: InputCounts) -> DwellScheduler.Input {
    DwellScheduler.Input(
      keys: Int(keys &- earlier.keys), clicks: Int(clicks &- earlier.clicks), scrolls: Int(scrolls &- earlier.scrolls))
  }
}
