import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What "Test connection" found: whether the endpoint works, what it accepts, and a line for Settings. Nothing in
/// it repeats the key or a response body.
public struct ProbeReport: Sendable {
  public var ok: Bool
  public var capabilities: LLMCapabilities?
  public var steps: [(name: String, passed: Bool, note: String)]
  public var message: String

  public init(ok: Bool, capabilities: LLMCapabilities?, steps: [(name: String, passed: Bool, note: String)], message: String) {
    self.ok = ok
    self.capabilities = capabilities
    self.steps = steps
    self.message = message
  }
}

/// The connection test of the plan's §10.4, in a handful of tiny calls: the key and model with the parameter names
/// the endpoint accepts (output limit, the lowest reasoning setting, `store`, `prompt_cache_key`), the best
/// structured-output level for `{ok: boolean}`, whether it reads a small image with a known word in it, and whether
/// it reports cache usage. Calls go straight to the endpoint: no breaker and no retries beyond the transport's.
public enum CapabilityProbe {
  static let okSchema = LLMSchema(
    name: "probe",
    json: .object([
      ("type", "object"), ("properties", .object([("ok", .object([("type", "boolean")]))])), ("required", ["ok"]),
      ("additionalProperties", false),
    ]))

  static let wordSchema = LLMSchema(
    name: "probe_image",
    json: .object([
      ("type", "object"), ("properties", .object([("word", .object([("type", "string")]))])), ("required", ["word"]),
      ("additionalProperties", false),
    ]))

  /// The word drawn into the test image. A service that swaps images for a placeholder cannot guess it.
  static let imageWord = "ORCHID"

  public static func run(
    endpoint: LLMEndpoint, transport: HTTPTransport = .shared, now: Double = Date().timeIntervalSince1970,
    image: Data? = CapabilityProbe.testImage()
  ) async -> ProbeReport {
    var steps: [(name: String, passed: Bool, note: String)] = []
    var caps = LLMCapabilities.assumed(for: endpoint)
    caps.probedAt = now
    caps.readsImages = false
    caps.structured = .promptOnly
    var reportsCache = false

    // 1. The key, the model and the parameter names, with every optional parameter on, dropping what is rejected.
    var effortCandidates: [String]
    switch endpoint.kind {
    case .chatCompletions, .responses: effortCandidates = ["none", "minimal", "low"]
    case .anthropicMessages: effortCandidates = ["low"]
    case .gemini: effortCandidates = ["budget:0", "level:minimal", "level:low"]
    }
    if endpoint.kind == .chatCompletions { caps.maxTokensParam = "max_completion_tokens" }
    caps.acceptsEffort = true
    caps.acceptsStore = endpoint.kind != .anthropicMessages && endpoint.kind != .gemini
    caps.acceptsCacheKey = endpoint.kind == .chatCompletions || endpoint.kind == .responses
    let ping = LLMRequest(
      system: "Reply with the JSON object {\"ok\": true}.", parts: [.text("ping")], schema: okSchema, maxOutputTokens: 16,
      effort: .off, cacheKey: "screencap-probe")
    var connected = false
    var lastError: LLMError?
    for _ in 0..<10 {
      let options = LLMCodecs.Options(
        level: .promptOnly, maxTokensParam: caps.maxTokensParam, effort: caps.acceptsEffort ? effortCandidates.first : nil,
        store: caps.acceptsStore, cacheKey: caps.acceptsCacheKey)
      switch await call(ping, endpoint: endpoint, options: options, transport: transport) {
      case .success(let reply):
        connected = true
        reportsCache = reportsCache || reply.usage.cacheRead != nil
      case .failure(.rejectedParameter(let name)):
        lastError = .rejectedParameter(name)
        if dropParameter(name, caps: &caps, effortCandidates: &effortCandidates) { continue }
        if dropAllOptional(&caps) { continue }
      case .failure(.http(400, let code)) where dropAllOptional(&caps):
        lastError = .http(400, code)
        continue
      case .failure(let error):
        lastError = error
      }
      break
    }
    if !connected {
      let note = lastError.map(describe) ?? "no answer"
      steps.append(("connect", false, note))
      return ProbeReport(ok: false, capabilities: nil, steps: steps, message: "Could not use \(endpoint.model): \(note)")
    }
    caps.acceptsEffort = caps.acceptsEffort && !effortCandidates.isEmpty
    caps.lowestEffort = caps.acceptsEffort ? effortCandidates.first : nil
    let accepted = [
      caps.maxTokensParam, caps.acceptsEffort ? "effort \(caps.lowestEffort ?? "low")" : nil, caps.acceptsStore ? "store" : nil,
      caps.acceptsCacheKey ? "prompt_cache_key" : nil,
    ].compactMap { $0 }
    steps.append(("connect", true, accepted.isEmpty ? "key and model accepted" : "accepts " + accepted.joined(separator: ", ")))

    // 2. The best structured-output level that returns `{ok: boolean}`.
    let question = LLMRequest(
      system: "Answer the question with a JSON object.", parts: [.text("Is the sky usually blue on a clear day? Answer {\"ok\": true} or {\"ok\": false}.")],
      schema: okSchema, maxOutputTokens: 200, effort: .off)
    let levels: [StructuredLevel] = endpoint.kind == .anthropicMessages ? [.strict, .promptOnly] : [.strict, .jsonMode, .promptOnly]
    var level: StructuredLevel?
    for candidate in levels {
      var options = LLMCodecs.Options(caps, request: question, kind: endpoint.kind)
      options.level = candidate
      if case .success(let reply) = await call(question, endpoint: endpoint, options: options, transport: transport),
        reply.finish == .stop, let object = reply.text.flatMap(LLMCodecs.object(in:)), object["ok"]?.bool != nil
      {
        reportsCache = reportsCache || reply.usage.cacheRead != nil
        level = candidate
        break
      }
    }
    guard let level else {
      steps.append(("schema", false, "no JSON object came back"))
      return ProbeReport(ok: false, capabilities: nil, steps: steps, message: "\(endpoint.model) answered, but not with JSON the app can read")
    }
    caps.structured = level
    steps.append(("schema", true, levelName(level)))

    // 3. Whether a small image is read, not swapped for a placeholder.
    if let image {
      let request = LLMRequest(
        system: "Read the image and answer with a JSON object.",
        parts: [.text("What single word is written in this image? Answer {\"word\": \"...\"}."), .image(image)],
        schema: wordSchema, maxOutputTokens: 200, effort: .off)
      let result = await call(request, endpoint: endpoint, options: LLMCodecs.Options(caps, request: request, kind: endpoint.kind), transport: transport)
      if case .success(let reply) = result, let word = reply.text.flatMap(LLMCodecs.object(in:))?["word"]?.string,
        word.uppercased().contains(imageWord)
      {
        caps.readsImages = true
        steps.append(("image", true, "reads images"))
      } else {
        steps.append(("image", false, "does not read images; text only"))
      }
    } else {
      steps.append(("image", false, "image test skipped; text only"))
    }

    caps.reportsCacheUsage = reportsCache
    steps.append(("cache", reportsCache, reportsCache ? "reports cache usage" : "reports no cache usage"))
    let summary = "Connected to \(endpoint.model): \(levelName(level))" + (caps.readsImages ? ", reads images" : ", text only")
    return ProbeReport(ok: true, capabilities: caps, steps: steps, message: summary)
  }

  static func levelName(_ level: StructuredLevel) -> String {
    switch level {
    case .strict: "strict JSON schema"
    case .jsonMode: "JSON mode"
    case .promptOnly: "JSON by instruction"
    }
  }

  static func describe(_ error: LLMError) -> String {
    switch error {
    case .auth: "the key was refused"
    case .http(404, _): "the address or the model was not found"
    default: error.summary
    }
  }

  /// Stops sending a rejected parameter; for the reasoning setting, tries the next value up first.
  static func dropParameter(_ name: String, caps: inout LLMCapabilities, effortCandidates: inout [String]) -> Bool {
    switch name {
    case "max_completion_tokens":
      guard caps.maxTokensParam == "max_completion_tokens" else { return false }
      caps.maxTokensParam = "max_tokens"
    case "max_tokens":
      guard caps.maxTokensParam == "max_tokens" else { return false }
      caps.maxTokensParam = "max_completion_tokens"
    case "reasoning_effort", "reasoning", "effort", "output_config", "thinking", "thinkingConfig", "thinkingBudget", "thinkingLevel":
      guard caps.acceptsEffort, !effortCandidates.isEmpty else { return false }
      effortCandidates.removeFirst()
      if effortCandidates.isEmpty { caps.acceptsEffort = false }
    case "store":
      guard caps.acceptsStore else { return false }
      caps.acceptsStore = false
    case "prompt_cache_key":
      guard caps.acceptsCacheKey else { return false }
      caps.acceptsCacheKey = false
    default:
      return false
    }
    return true
  }

  /// Turns every optional parameter off at once, for a 400 that names none; false when they already are.
  static func dropAllOptional(_ caps: inout LLMCapabilities) -> Bool {
    guard caps.acceptsEffort || caps.acceptsCacheKey || caps.acceptsStore else { return false }
    caps.acceptsEffort = false
    caps.acceptsCacheKey = false
    caps.acceptsStore = false
    return true
  }

  static func call(_ request: LLMRequest, endpoint: LLMEndpoint, options: LLMCodecs.Options, transport: HTTPTransport) async -> Result<LLMReply, LLMError> {
    do {
      let (data, response) = try await transport.send(LLMCodecs.urlRequest(request, endpoint: endpoint, options: options))
      guard (200..<300).contains(response.statusCode) else { return .failure(LLMCodecs.classify(status: response.statusCode, data: data)) }
      return .success(try LLMCodecs.decode(data, kind: endpoint.kind))
    } catch let error as LLMError {
      return .failure(error)
    } catch {
      return .failure(.transport("cancelled"))
    }
  }

  /// A 320×96 JPEG with `imageWord` in black on white, drawn here so the test sends nothing from the screen.
  public static func testImage() -> Data? {
    let width = 320
    let height = 96
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 56, nil)
    let attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 0, green: 0, blue: 0, alpha: 1),
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: imageWord, attributes: attributes))
    let bounds = CTLineGetImageBounds(line, context)
    context.textPosition = CGPoint(x: (CGFloat(width) - bounds.width) / 2 - bounds.minX, y: (CGFloat(height) - bounds.height) / 2 - bounds.minY)
    CTLineDraw(line, context)
    guard let image = context.makeImage() else { return nil }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return data as Data
  }
}
