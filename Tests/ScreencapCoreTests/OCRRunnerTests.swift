import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import ScreencapCore

/// Runs the real OCR helper that `swift build` puts beside the test bundle (any `--scratch-path`), else in
/// `.build/debug` (scripts/verify.sh builds before testing).
@Suite(.serialized) struct OCRRunnerTests {
  static let helper: URL = {
    let besideTests = Bundle.allBundles.map(\.bundleURL).filter { $0.pathExtension == "xctest" }
      .map { $0.deletingLastPathComponent().appendingPathComponent("screencap-ocr") }
    let fallback = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(".build/debug/screencap-ocr")
    return (besideTests + [fallback]).first { FileManager.default.isExecutableFile(atPath: $0.path) } ?? fallback
  }()

  /// A stand-in helper: a shell script that answers each job line with `answer` (a shell expression that may use
  /// `$id`), for runner logic that the real helper cannot be made to show on demand.
  static func scriptHelper(in location: StoreLocation, name: String, _ body: String) throws -> URL {
    let url = location.root.appendingPathComponent(name)
    try FileManager.default.createDirectory(at: location.root, withIntermediateDirectories: true)
    try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    return url
  }

  /// A white frame with one line of black text.
  static func frame(_ text: String, fontName: String = "Helvetica") -> CGImage {
    let context = CGContext(
      data: nil, width: 1600, height: 900, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 1600, height: 900))
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(fontName as CFString, 56, nil),
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
    ]
    context.textPosition = CGPoint(x: 120, y: 420)
    CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes)), context)
    return context.makeImage()!
  }

  func add(_ text: String, at: Double, to location: StoreLocation, _ database: AppDatabase) throws -> Capture {
    let path = "Frames/\(UUID().uuidString).heic"
    try FrameEncoder.writeHEIC(Self.frame(text), to: location.url(path))
    let capture = Capture(
      at: at, trigger: .timer, displayID: 1, isFocusedDisplay: true, context: ForegroundContext(appName: "Preview"),
      framePath: path, thumbPath: nil, pixelWidth: 1600, pixelHeight: 900, dHash: 0, duplicateOf: nil, ocrState: .pending)
    try database.insert(capture)
    return capture
  }

  @Test func oneHelperReadsSeveralBatchesAndARestartedOneCarriesOn() async throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.helper.path), "run swift build first")
    let (location, database) = try temporaryStore()
    try FileManager.default.createDirectory(at: location.url("Frames"), withIntermediateDirectories: true)
    let runner = OCRRunner(database: database, location: location, helperURL: Self.helper)

    let first = try add("Quarterly lease annex", at: 1, to: location, database)
    #expect(try await runner.runBatch() == [first.id])
    let helper = try #require(await runner.helperProcessID)
    let second = try add("Second frame of text", at: 2, to: location, database)
    #expect(try await runner.runBatch() == [second.id])
    #expect(await runner.helperProcessID == helper)
    #expect(await runner.liveHelperCPUSeconds() > 0)
    #expect(try database.ocrLines(captureID: first.id).map(\.text).joined(separator: " ").contains("lease"))

    // A helper that died while idle is replaced, and the next frame still gets its text.
    kill(helper, SIGKILL)
    try await Task.sleep(for: .milliseconds(300))
    let third = try add("Third frame after a crash", at: 3, to: location, database)
    #expect(try await runner.runBatch() == [third.id])
    #expect(try database.capture(id: third.id)?.ocrState == .done)
    #expect(await runner.helperProcessID != helper)

    await runner.stopHelper()
    #expect(await runner.helperProcessID == nil)
  }

  @Test func ephemeralOCRReadsTextWithoutPersistingFrameOrLeavingTempFiles() async throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.helper.path), "run swift build first")
    let (location, database) = try temporaryStore()
    let recorder = CaptureRecorder(database: database, location: location, textOnlyMode: true)
    let runner = OCRRunner(database: database, location: location, helperURL: Self.helper, textOnlyMode: true)

    let image = Self.frame("Ephemeral text only capture")
    let capture = try await recorder.record(
      .init(
        image: image, displayID: 1, isFocusedDisplay: true,
        context: ForegroundContext(appName: "Notes"), trigger: .manual, at: 10))
    #expect(capture.framePath == nil)
    #expect(capture.thumbPath == nil)
    #expect(capture.ocrState == .pending)

    try await runner.recognizeEphemeral(captureID: capture.id, image: image)
    let updated = try #require(try database.capture(id: capture.id))
    #expect(updated.ocrState == .done)
    #expect(updated.framePath == nil)
    #expect(updated.thumbPath == nil)
    #expect(try database.ocrLines(captureID: capture.id).map(\.text).joined(separator: " ").contains("Ephemeral"))
    #expect(!FileManager.default.fileExists(atPath: location.url("Frames").path))
    #expect(!FileManager.default.fileExists(atPath: location.url("Thumbs").path))

    let leftoverTemp = try FileManager.default.contentsOfDirectory(
      at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil
    ).filter { $0.lastPathComponent.hasPrefix("screencap-ocr-\(capture.id)-") }
    #expect(leftoverTemp.isEmpty)

    await runner.stopHelper()
  }

  @Test func recognizesChineseAndEnglishScreenText() async throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.helper.path), "run swift build first")
    let (location, database) = try temporaryStore()
    try FileManager.default.createDirectory(at: location.url("Frames"), withIntermediateDirectories: true)
    let runner = OCRRunner(database: database, location: location, helperURL: Self.helper)

    let path = "Frames/\(UUID().uuidString).heic"
    try FrameEncoder.writeHEIC(Self.frame("Screencap 中文识别 测试", fontName: "PingFangSC-Regular"), to: location.url(path))
    let capture = Capture(
      at: 30, trigger: .timer, displayID: 2, isFocusedDisplay: false, context: ForegroundContext(appName: "Preview"),
      framePath: path, thumbPath: nil, pixelWidth: 1600, pixelHeight: 900, dHash: 0, duplicateOf: nil, ocrState: .pending)
    try database.insert(capture)

    #expect(try await runner.runBatch() == [capture.id])
    let recognized = try database.ocrLines(captureID: capture.id).map(\.text).joined(separator: " ")
    #expect(recognized.contains("中文识别"))
    #expect(recognized.contains("测试"))
    #expect(recognized.contains("Screencap"))
    #expect(try database.search("测试").map(\.captureID) == [capture.id])

    await runner.stopHelper()
  }

  @Test func stalledOCRHelperTimesOutAndRecoversWithoutLeakingTempFiles() async throws {
    let (location, database) = try temporaryStore()
    let stalledHelper = location.root.appendingPathComponent("stalled-ocr.sh")
    try "#!/bin/sh\nsleep 30\n".write(to: stalledHelper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stalledHelper.path)

    let recorder = CaptureRecorder(database: database, location: location, textOnlyMode: true)
    let runner = OCRRunner(
      database: database, location: location, helperURL: stalledHelper,
      jobTimeout: .milliseconds(150), textOnlyMode: true)

    let image = Self.frame("Should time out cleanly")
    let capture = try await recorder.record(
      .init(
        image: image, displayID: 1, isFocusedDisplay: true,
        context: ForegroundContext(appName: "Notes"), trigger: .manual, at: 20))

    try await runner.recognizeEphemeral(captureID: capture.id, image: image)
    let updated = try #require(try database.capture(id: capture.id))
    // A text-only read that failed keeps its picture for one more attempt by the batch.
    #expect(updated.ocrState == .pending)
    let kept = try #require(updated.framePath)
    #expect(FileManager.default.fileExists(atPath: location.url(kept).path))
    #expect(updated.thumbPath == nil)
    #expect(await runner.helperProcessID == nil)

    // The batch's attempt fails too: the capture fails for good and its picture goes, as text-only mode keeps none.
    #expect(try await runner.runBatch() == [capture.id])
    let final = try #require(try database.capture(id: capture.id))
    #expect(final.ocrState == .failed)
    #expect(final.framePath == nil)
    #expect(!FileManager.default.fileExists(atPath: location.url(kept).path))

    let leftoverTemp = try FileManager.default.contentsOfDirectory(
      at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: nil
    ).filter { $0.lastPathComponent.hasPrefix("screencap-ocr-\(capture.id)-") }
    #expect(leftoverTemp.isEmpty)
  }

  /// A helper whose recognizer broke (the shared model cache case) answers with an error and `restart`; the runner
  /// replaces it and reads the frame on the new one instead of failing the capture.
  @Test func aRecognizerFailureIsRetriedOnAFreshHelper() async throws {
    let (location, database) = try temporaryStore()
    let marker = location.root.appendingPathComponent("first-helper-ran")
    // The first helper process fails every job; later ones answer with text.
    let helper = try Self.scriptHelper(
      in: location, name: "flaky-ocr.sh",
      """
      first=0; [ -e '\(marker.path)' ] || { first=1; touch '\(marker.path)'; }
      while IFS= read -r line; do
        id=$(printf '%s' "$line" | sed -E 's/.*"id":"([^"]+)".*/\\1/')
        if [ $first = 1 ]; then
          printf '{"id":"%s","error":"CRImageReaderError error 1","restart":true}\\n' "$id"
        else
          printf '{"id":"%s","lines":[{"text":"Recovered text","x":0.1,"y":0.1,"width":0.3,"height":0.02}],"ms":5}\\n' "$id"
        fi
      done
      """)
    try FileManager.default.createDirectory(at: location.url("Frames"), withIntermediateDirectories: true)
    let runner = OCRRunner(database: database, location: location, helperURL: helper)
    let capture = try add("unused by the script", at: 1, to: location, database)

    #expect(try await runner.runBatch() == [capture.id])
    #expect(try database.capture(id: capture.id)?.ocrState == .done)
    #expect(try database.ocrLines(captureID: capture.id).map(\.text) == ["Recovered text"])
    await runner.stopHelper()
  }

  /// A frame that fails on the fresh helper too is marked failed, once, and the batch goes on.
  @Test func aFrameThatFailsTwiceIsMarkedFailed() async throws {
    let (location, database) = try temporaryStore()
    let helper = try Self.scriptHelper(
      in: location, name: "failing-ocr.sh",
      """
      while IFS= read -r line; do
        id=$(printf '%s' "$line" | sed -E 's/.*"id":"([^"]+)".*/\\1/')
        printf '{"id":"%s","error":"cannot decode"}\\n' "$id"
      done
      """)
    try FileManager.default.createDirectory(at: location.url("Frames"), withIntermediateDirectories: true)
    let runner = OCRRunner(database: database, location: location, helperURL: helper)
    let first = try add("a", at: 1, to: location, database)
    let second = try add("b", at: 2, to: location, database)

    #expect(try await runner.runBatch() == [first.id, second.id])
    #expect(try database.capture(id: first.id)?.ocrState == .failed)
    #expect(try database.capture(id: second.id)?.ocrState == .failed)
    // Nothing is waiting any more, so the next batch does not read them again.
    #expect(try await runner.runBatch().isEmpty)
    await runner.stopHelper()
  }

  /// A batch and text-only captures arriving together share one helper: their jobs go one at a time, and every
  /// capture gets its own text.
  @Test func concurrentBatchAndEphemeralJobsEachGetTheirOwnText() async throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.helper.path), "run swift build first")
    let (location, database) = try temporaryStore()
    try FileManager.default.createDirectory(at: location.url("Frames"), withIntermediateDirectories: true)
    let runner = OCRRunner(database: database, location: location, helperURL: Self.helper)
    let stored = try add("Stored frame alpha", at: 1, to: location, database)
    let recorder = CaptureRecorder(database: database, location: location, textOnlyMode: true)
    var ephemeral: [Capture] = []
    for (index, word) in ["Ephemeral bravo", "Ephemeral charlie"].enumerated() {
      let capture = try await recorder.record(
        .init(
          image: Self.frame(word), displayID: UInt32(10 + index), isFocusedDisplay: true,
          context: ForegroundContext(appName: "Notes \(index)"), trigger: .manual, at: Double(10 + index)))
      ephemeral.append(capture)
    }
    let (idA, idB) = (ephemeral[0].id, ephemeral[1].id)

    async let batch = runner.runBatch()
    async let one: Void = runner.recognizeEphemeral(captureID: idA, image: Self.frame("Ephemeral bravo"))
    async let two: Void = runner.recognizeEphemeral(captureID: idB, image: Self.frame("Ephemeral charlie"))
    _ = try await (batch, one, two)

    func text(_ id: String) throws -> String { try database.ocrLines(captureID: id).map(\.text).joined(separator: " ") }
    #expect(try text(stored.id).contains("alpha"))
    #expect(try text(idA).contains("bravo"))
    #expect(try text(idB).contains("charlie"))
    await runner.stopHelper()
  }

  /// Each build of the helper keeps Vision's compiled models in a cache of its own, named after the build, so another
  /// build cannot invalidate them under a running helper.
  @Test func helperUsesABuildSpecificModelCache() async throws {
    try #require(FileManager.default.isExecutableFile(atPath: Self.helper.path), "run swift build first")
    let (location, database) = try temporaryStore()
    try FileManager.default.createDirectory(at: location.url("Frames"), withIntermediateDirectories: true)
    let runner = OCRRunner(database: database, location: location, helperURL: Self.helper)
    let capture = try add("Model cache check", at: 1, to: location, database)
    #expect(try await runner.runBatch() == [capture.id])
    let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
    let isolated = try FileManager.default.contentsOfDirectory(atPath: caches.path)
      .filter { $0.hasPrefix("screencap-ocr-") }
    #expect(!isolated.isEmpty)
    await runner.stopHelper()
  }
}
