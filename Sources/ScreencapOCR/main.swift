// OCR helper. Reads one JSON object per line on stdin, {"id": "...", "path": "/abs/frame.heic"}, recognizes the
// text of each frame and writes one JSON object per line on stdout, {"id", "lines": [...], "ms"} or {"id", "error"}.
// It stays up while jobs keep coming; the app closes its input when idle so Vision's ~240 MB leaves with the process.
//
// Vision's text recognizer keeps its compiled Neural Engine programs in `~/Library/Caches/<process name>/
// com.apple.e5rt.e5bundlecache`. Every build of this helper is called `screencap-ocr`, so the installed app, a
// development build and test runs all shared one cache, and when another build rewrote it the programs a running
// helper had loaded went stale: from then on every request failed at once with `CRImageReaderError.e5rtError(
// "e5rt_execution_stream_operation_create_precompiled_compute_operation_with_options call failed", 13)` (logged as
// "CRImageReaderError error 1"), whatever the image, until the process exited. `isolateModelCache` gives each build
// its own cache. Should a request still fail, it is retried on the CPU and the result carries `"restart": true`,
// which tells the app to replace this helper (and retry the frame on the new one).
import CoreGraphics
import CoreML
import Foundation
import ImageIO
import Vision

struct WindowRect: Decodable {
  let x: Double
  let y: Double
  let width: Double
  let height: Double
}

struct Job: Decodable {
  let id: String
  let path: String
  let window: WindowRect?
}

struct Line: Encodable {
  let text: String
  let x: Double
  let y: Double
  let width: Double
  let height: Double
}

struct Result: Encodable {
  let id: String
  var lines: [Line]? = nil
  var ms: Int? = nil
  var error: String? = nil
  /// The recognizer failed in this process: the app should start a new helper for the next job.
  var restart: Bool? = nil
  /// The text came from the CPU retry.
  var fallback: Bool? = nil
}

/// Keep 1x screenshots unscaled up to 2560 px on the long side so small CJK and UI text stays legible.
/// Larger displays scale down to 2560 px, and if a focused `window` rect is supplied on a scaled frame we also
/// run a full-resolution crop pass over that window and merge the lines back into full-screen coordinates.
let ocrMaxPixels = 2560
/// Vision rejects images this small or smaller; such a frame has no text worth reading.
let minimumSide = 16

let preferredRecognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

/// Set once a request has failed in this process; later requests go straight to the CPU.
nonisolated(unsafe) var recognizerFailed = false
nonisolated(unsafe) var usedFallback = false

enum OCRHelperError: Error, CustomStringConvertible {
  case decode(String)
  var description: String {
    switch self {
    case .decode(let path): "cannot decode \(path)"
    }
  }
}

func makeRequest(cpuOnly: Bool) -> VNRecognizeTextRequest {
  // Accurate without language correction: correction triples CPU and rewrites identifiers and URLs.
  let request = VNRecognizeTextRequest()
  request.recognitionLevel = .accurate
  request.usesLanguageCorrection = false
  request.automaticallyDetectsLanguage = true
  request.recognitionLanguages = preferredRecognitionLanguages
  if cpuOnly, let cpu = MLComputeDevice.allComputeDevices.first(where: { if case .cpu = $0 { true } else { false } }) {
    request.setComputeDevice(cpu, for: .main)
  }
  return request
}

func perform(_ image: CGImage, cpuOnly: Bool) throws -> [(text: String, box: CGRect)] {
  let request = makeRequest(cpuOnly: cpuOnly)
  try VNImageRequestHandler(cgImage: image).perform([request])
  return (request.results ?? []).compactMap { observation in
    guard let candidate = observation.topCandidates(1).first else { return nil }
    return (candidate.string, observation.boundingBox)
  }
}

/// One recognition, retried on the CPU when the default (Neural Engine) path fails.
func runVision(on image: CGImage) throws -> [(text: String, box: CGRect)] {
  guard image.width > minimumSide, image.height > minimumSide else { return [] }
  if !recognizerFailed {
    do {
      return try perform(image, cpuOnly: false)
    } catch {
      recognizerFailed = true
      FileHandle.standardError.write(Data("recognizer failed, retrying on CPU: \(String(reflecting: error))\n".utf8))
    }
  }
  usedFallback = true
  return try perform(image, cpuOnly: true)
}

func rounded(_ v: Double) -> Double { max(0, (v * 1000).rounded() / 1000) }

func toLine(_ text: String, box: CGRect) -> Line {
  Line(
    text: text, x: rounded(Double(box.minX)), y: rounded(Double(1 - box.maxY)),
    width: rounded(Double(box.width)), height: rounded(Double(box.height)))
}

func overlaps(_ a: Line, _ b: Line) -> Bool {
  let ix = max(0, min(a.x + a.width, b.x + b.width) - max(a.x, b.x))
  let iy = max(0, min(a.y + a.height, b.y + b.height) - max(a.y, b.y))
  let inter = ix * iy
  let minArea = min(a.width * a.height, b.width * b.height)
  return minArea > 0 && inter / minArea >= 0.5
}

func recognize(_ path: String, window: WindowRect?) throws -> [Line] {
  guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
    CGImageSourceGetCount(source) > 0
  else { throw OCRHelperError.decode(path) }
  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
  let pixelWidth = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
  let pixelHeight = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
  let maxSide = max(pixelWidth, pixelHeight)

  // Always decode through the thumbnail path: it yields a plain 8-bit RGB bitmap whatever the file holds (HEIC
  // tiles, 16-bit or HDR PNG), which is what the recognizer reads most reliably.
  let wasScaled = maxSide > ocrMaxPixels
  let options: [CFString: Any] = [
    kCGImageSourceCreateThumbnailFromImageAlways: true,
    kCGImageSourceThumbnailMaxPixelSize: wasScaled || maxSide <= 0 ? ocrMaxPixels : maxSide,
    kCGImageSourceCreateThumbnailWithTransform: true,
    kCGImageSourceShouldCacheImmediately: true,
  ]
  guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
    throw OCRHelperError.decode(path)
  }

  var lines = try runVision(on: image).map { toLine($0.text, box: $0.box) }

  // On very large displays where the full frame had to be downscaled, run a crisp pass on the active window. It
  // only adds detail, so a failure here keeps the full-frame lines.
  if wasScaled, let win = window, win.width > 0.05, win.height > 0.05,
    let original = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
  {
    let w = Double(original.width)
    let h = Double(original.height)
    let cropRect = CGRect(
      x: max(0, min(w - 1, (win.x * w).rounded(.down))),
      y: max(0, min(h - 1, (win.y * h).rounded(.down))),
      width: max(1, min(w, (win.width * w).rounded(.up))),
      height: max(1, min(h, (win.height * h).rounded(.up)))
    ).intersection(CGRect(x: 0, y: 0, width: w, height: h))
    if cropRect.width >= 32, cropRect.height >= 32, let cropped = original.cropping(to: cropRect),
      let items = try? runVision(on: cropped)
    {
      // Map back through the rect actually cropped, which the clamping above may have moved.
      let fx = cropRect.minX / w
      let fy = cropRect.minY / h
      let fw = cropRect.width / w
      let fh = cropRect.height / h
      let winLines = items.map { item -> Line in
        Line(
          text: item.text,
          x: rounded(fx + Double(item.box.minX) * fw),
          y: rounded(fy + Double(1 - item.box.maxY) * fh),
          width: rounded(Double(item.box.width) * fw),
          height: rounded(Double(item.box.height) * fh))
      }
      // Prefer the high-res window pass inside the active window region, dropping lower-res duplicates.
      lines.removeAll { existing in winLines.contains { overlaps(existing, $0) } }
      lines.append(contentsOf: winLines)
    }
  }
  return lines
}

/// Names this process after its own build (path, size and modification time of the executable), which moves Vision's
/// compiled-model cache to `~/Library/Caches/screencap-ocr-<key>`, and removes such caches of other builds that have
/// not been used for two weeks.
func isolateModelCache() {
  guard let path = Bundle.main.executablePath else { return }
  let attributes = try? FileManager.default.attributesOfItem(atPath: path)
  let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
  let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
  // FNV-1a: stable across launches, unlike `hashValue`.
  var hash: UInt64 = 0xcbf2_9ce4_8422_2325
  for byte in "\(path)|\(size)|\(Int64(modified))".utf8 {
    hash ^= UInt64(byte)
    hash = hash &* 0x100_0000_01b3
  }
  let prefix = "screencap-ocr-"
  let name = prefix + String(hash, radix: 16)
  ProcessInfo.processInfo.processName = name

  guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
    let entries = try? FileManager.default.contentsOfDirectory(
      at: caches, includingPropertiesForKeys: [.contentModificationDateKey])
  else { return }
  // Marks this build's cache as in use, so another build's sweep leaves it alone.
  try? FileManager.default.setAttributes(
    [.modificationDate: Date()], ofItemAtPath: caches.appendingPathComponent(name).path)
  let cutoff = Date().addingTimeInterval(-14 * 86_400)
  for entry in entries where entry.lastPathComponent.hasPrefix(prefix) && entry.lastPathComponent != name {
    let used = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    if let used, used < cutoff { try? FileManager.default.removeItem(at: entry) }
  }
}

isolateModelCache()
let encoder = JSONEncoder()
let decoder = JSONDecoder()
while let input = readLine(strippingNewline: true) {
  guard !input.isEmpty, let job = try? decoder.decode(Job.self, from: Data(input.utf8)) else { continue }
  var result = Result(id: job.id)
  let started = DispatchTime.now().uptimeNanoseconds
  usedFallback = false
  do {
    result.lines = try autoreleasepool { try recognize(job.path, window: job.window) }
    result.ms = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
  } catch {
    result.error = "\(error.localizedDescription) [\(String(reflecting: error))]"
  }
  if usedFallback { result.fallback = true }
  if recognizerFailed { result.restart = true }
  if let data = try? encoder.encode(result) {
    FileHandle.standardOutput.write(data + Data("\n".utf8))
  }
}
