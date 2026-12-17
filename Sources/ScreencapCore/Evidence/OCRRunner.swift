import CoreGraphics
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Sends kept frames that still lack text to the OCR helper process and stores the result.
///
/// The helper stays up while frames keep coming: loading Vision costs about 0.11 s of CPU, a third of reading one
/// frame, and a launch per batch spent about 0.17% of a core on that alone. After `idleTimeout` without work the
/// helper's input is closed and it exits, which returns Vision's ~240 MB to the system.
public actor OCRRunner {
  struct HelperResult: Decodable {
    let id: String
    let lines: [OCRLine]?
    let ms: Int?
    let error: String?
    /// The helper's recognizer failed and it should be replaced before the next job.
    let restart: Bool?
    /// The text came from the helper's CPU retry.
    let fallback: Bool?
  }

  struct HelperJob: Encodable {
    let id: String
    let path: String
    let window: ScreenRect?
  }

  /// How one frame went.
  enum JobOutcome {
    case done
    /// The helper answered with an error, twice (the second time from a fresh helper).
    case failed
    /// The helper exited or stalled on this frame.
    case helperDied
  }

  /// Prefix of the temporary images that text-only captures are read from.
  static let tempPrefix = "screencap-ocr-"

  let database: AppDatabase
  let location: StoreLocation
  let helperURL: URL
  let idleTimeout: Duration
  let jobTimeout: Duration
  private var textOnlyMode: Bool
  private var helper: OCRHelperProcess?
  private var idleExit: Task<Void, Never>?
  /// One job at a time: the helper answers jobs in order on one pipe, and the actor is reentrant at every `await`, so a
  /// batch and a text-only capture would otherwise write two jobs and race two readers for the answers.
  private var busy = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  public init(
    database: AppDatabase, location: StoreLocation, helperURL: URL,
    idleTimeout: Duration = .seconds(180), jobTimeout: Duration = .seconds(30), textOnlyMode: Bool = false
  ) {
    self.database = database
    self.location = location
    self.helperURL = helperURL
    self.idleTimeout = idleTimeout
    self.jobTimeout = jobTimeout
    self.textOnlyMode = textOnlyMode
  }

  public func setTextOnlyMode(_ enabled: Bool) {
    textOnlyMode = enabled
  }

  /// Recognizes up to `limit` pending frames. Returns the ids that now have text (or failed for good).
  @discardableResult
  public func runBatch(limit: Int = 60) async throws -> [String] {
    let pending = try database.capturesAwaitingOCR(limit: limit)
    guard !pending.isEmpty else { return [] }
    var finished: [String] = []
    for capture in pending {
      guard let path = capture.framePath else { continue }
      let outcome = try await runJob(captureID: capture.id, path: location.url(path).path, window: capture.window)
      if textOnlyMode {
        // Text-only keeps no pictures: the frame goes once it has been read, or has failed for good.
        try? database.setFramePaths(captureID: capture.id, frame: nil, thumb: nil)
        try? FileManager.default.removeItem(at: location.url(path))
        if let thumbPath = capture.thumbPath {
          try? FileManager.default.removeItem(at: location.url(thumbPath))
        }
      }
      finished.append(capture.id)
      if case .helperDied = outcome { break }
    }
    return finished
  }

  /// Recognizes text from an in-memory image through a temporary lossless PNG that is always deleted on return.
  public func recognizeEphemeral(captureID: String, image: CGImage, window: ScreenRect? = nil) async throws {
    let tempURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(Self.tempPrefix)\(captureID)-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: tempURL) }
    do {
      // PNG, not the stored frames' HEIC at 0.6: lossy compression blurs small CJK glyphs, and the file only lives
      // for this read.
      try FrameEncoder.write(image, to: tempURL, type: .png, quality: 1)
      let outcome = try await runJob(captureID: captureID, path: tempURL.path, window: window)
      if case .done = outcome { return }
      keepForRetry(captureID: captureID, image: image)
    } catch {
      try? database.markOCRFailed(captureID: captureID)
      keepForRetry(captureID: captureID, image: image)
      throw error
    }
  }

  /// A text-only capture whose text could not be read keeps its picture until a later batch reads it: otherwise the
  /// moment is lost for good. The batch deletes the picture after that read, whether it succeeds or not.
  private func keepForRetry(captureID: String, image: CGImage) {
    guard let capture = try? database.capture(id: captureID), capture.framePath == nil else { return }
    let relative = location.frameRelativePath(captureID: captureID, at: capture.at)
    do {
      // Near-lossless: the stored frames' usual quality blurs small CJK glyphs, and this one exists to be read.
      try FrameEncoder.writeHEIC(image, to: location.url(relative), quality: 0.95)
      try database.setFramePaths(captureID: captureID, frame: relative, thumb: nil)
      try database.retryOCR(captureID: captureID)
      Log.capture.info("kept the frame of \(captureID, privacy: .public) for one more OCR attempt")
    } catch {
      try? FileManager.default.removeItem(at: location.url(relative))
      Log.capture.error("could not keep a frame for OCR retry: \(error.localizedDescription, privacy: .public)")
    }
  }

  /// Deletes temporary images left by a run that ended mid-read (older than `age` seconds).
  public nonisolated static func removeStaleTemporaryImages(olderThan age: TimeInterval = 600) {
    let directory = FileManager.default.temporaryDirectory
    guard
      let names = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
    else { return }
    let cutoff = Date().addingTimeInterval(-age)
    for url in names where url.lastPathComponent.hasPrefix(tempPrefix) {
      let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
      if (modified ?? .distantPast) < cutoff { try? FileManager.default.removeItem(at: url) }
    }
  }

  /// Reads one frame, retrying once on a fresh helper when the helper answers with an error, and stores the text or
  /// marks the capture failed.
  func runJob(captureID: String, path: String, window: ScreenRect? = nil) async throws -> JobOutcome {
    await acquire()
    idleExit?.cancel()
    defer { release() }
    let job = try JSONEncoder().encode(HelperJob(id: captureID, path: path, window: window))
    for attempt in 0..<2 {
      guard let line = try await recognize(job),
        let result = try? JSONDecoder().decode(HelperResult.self, from: line), result.id == captureID
      else {
        // The helper exited on this frame. Mark it failed so the next helper does not stop on it again.
        Log.capture.error("OCR helper exited on \(captureID, privacy: .public)")
        restartHelper()
        try database.markOCRFailed(captureID: captureID)
        return .helperDied
      }
      // A helper whose recognizer broke stays broken; the next job gets a new one.
      if result.restart == true { restartHelper() }
      if let lines = result.lines {
        if result.fallback == true {
          Log.capture.info("OCR for \(captureID, privacy: .public) read on the CPU after a recognizer failure")
        }
        try database.saveOCR(captureID: result.id, lines: lines, milliseconds: result.ms ?? 0)
        return .done
      }
      Log.capture.error(
        "OCR failed for \(captureID, privacy: .public) (attempt \(attempt + 1)): \(result.error ?? "", privacy: .public)")
      // Retry once from a fresh process: recognizer failures are per process.
      restartHelper()
    }
    try database.markOCRFailed(captureID: captureID)
    return .failed
  }

  /// One job's result line. A helper that is no longer running (it exited while idle) is replaced once; a helper
  /// that exits after taking the job could not read this frame, and the answer is nil.
  private func recognize(_ job: Data) async throws -> Data? {
    for _ in 0..<2 {
      let helper = try self.helper ?? OCRHelperProcess(executable: helperURL)
      self.helper = helper
      switch await helper.recognize(job, timeout: jobTimeout) {
      case .result(let line): return line
      case .notRunning: self.helper = nil
      case .exited:
        self.helper = nil
        return nil
      }
    }
    return nil
  }

  private func restartHelper() {
    helper?.finish()
    helper = nil
  }

  private func acquire() async {
    guard busy else {
      busy = true
      return
    }
    await withCheckedContinuation { waiters.append($0) }
  }

  /// Hands the helper to the next waiting job (`busy` stays set), or frees it and starts the idle countdown.
  private func release() {
    if waiters.isEmpty {
      busy = false
      scheduleIdleExit()
    } else {
      waiters.removeFirst().resume()
    }
  }

  /// CPU seconds the running helper has used so far; finished helpers are in `getrusage(RUSAGE_CHILDREN)`.
  public func liveHelperCPUSeconds() -> Double {
    helper?.cpuSeconds() ?? 0
  }

  /// The running helper's process id, for checks.
  var helperProcessID: Int32? { helper?.processIdentifier }

  /// Closes the helper now (app quit, or the idle timeout).
  public func stopHelper() {
    idleExit?.cancel()
    helper?.finish()
    helper = nil
  }

  private func scheduleIdleExit() {
    idleExit?.cancel()
    let timeout = idleTimeout
    idleExit = Task {
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled, !busy else { return }
      stopHelper()
    }
  }
}

/// The OCR helper as a long-lived child: one JSON job per line on its input, one JSON result per line on its output.
final class OCRHelperProcess: @unchecked Sendable {
  private let process = Process()
  private let input = Pipe()
  private let output = Pipe()
  /// Bytes read past the last full line. Only `readLine` touches it, and the runner asks one job at a time.
  private var buffer = Data()

  init(executable: URL) throws {
    process.executableURL = executable
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    process.qualityOfService = .utility
    // The helper needs nothing from the app's environment, which can hold a model service key.
    process.environment = [:]
    try process.run()
  }

  enum Outcome {
    case result(Data)
    /// The helper was gone before it took the job.
    case notRunning
    /// The helper took the job and exited without answering.
    case exited
  }

  /// Sends one job and waits for its result line, terminating the helper if it stalls past `timeout`.
  func recognize(_ job: Data, timeout: Duration = .seconds(30)) async -> Outcome {
    guard process.isRunning, (try? input.fileHandleForWriting.write(contentsOf: job + Data("\n".utf8))) != nil else {
      return .notRunning
    }
    let reader = Task.detached(priority: .utility) { self.readLine() }
    let watchdog = Task {
      try? await Task.sleep(for: timeout)
      guard !Task.isCancelled else { return }
      Log.capture.error("OCR helper timed out; terminating pid \(self.process.processIdentifier)")
      if self.process.isRunning {
        let pid = self.process.processIdentifier
        self.process.terminate()
        try? await Task.sleep(for: .milliseconds(50))
        if self.process.isRunning { kill(pid, SIGKILL) }
      }
    }
    let line = await reader.value
    watchdog.cancel()
    return line.map(Outcome.result) ?? .exited
  }

  private func readLine() -> Data? {
    while true {
      if let newline = buffer.firstIndex(of: 0x0A) {
        let line = Data(buffer[buffer.startIndex..<newline])
        buffer.removeSubrange(buffer.startIndex...newline)
        return line
      }
      let chunk = output.fileHandleForReading.availableData
      if chunk.isEmpty { return nil }
      buffer.append(chunk)
    }
  }

  /// Closes the helper's input and waits for it to exit (it finishes the job in hand, at most a fraction of a second),
  /// so its CPU is counted in `getrusage(RUSAGE_CHILDREN)` from then on.
  /// A helper that does not exit within `grace` (it is stuck in Vision) is terminated.
  func finish(grace: TimeInterval = 3) {
    try? input.fileHandleForWriting.close()
    let deadline = Date().addingTimeInterval(grace)
    while process.isRunning, Date() < deadline { usleep(10_000) }
    if process.isRunning {
      let pid = process.processIdentifier
      process.terminate()
      usleep(100_000)
      if process.isRunning { kill(pid, SIGKILL) }
    }
    process.waitUntilExit()
  }

  var processIdentifier: Int32 { process.processIdentifier }

  /// User and system CPU seconds of the helper so far.
  func cpuSeconds() -> Double {
    var info = rusage_info_v2()
    let status = withUnsafeMutablePointer(to: &info) { pointer in
      pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(process.processIdentifier, RUSAGE_INFO_V2, $0) }
    }
    guard status == 0 else { return 0 }
    // The times are in Mach absolute time units, which are not nanoseconds on Apple silicon.
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    return Double(info.ri_user_time + info.ri_system_time) * Double(timebase.numer) / Double(timebase.denom) / 1e9
  }
}
