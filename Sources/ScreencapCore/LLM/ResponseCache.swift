import CryptoKit
import Foundation

/// Responses stored by the exact request body, which never holds the key. Only command-line runs (replays,
/// `understand`) use it, so a rerun costs nothing; the app never passes one.
public struct ResponseCache: Sendable {
  let directory: URL

  public init(directory: URL) {
    self.directory = directory
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  func path(_ request: Data) -> URL {
    let digest = SHA256.hash(data: request).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent(String(digest.prefix(2))).appendingPathComponent("\(digest).json")
  }

  func read(_ request: Data) -> Data? { try? Data(contentsOf: path(request)) }

  func write(_ request: Data, _ response: Data) {
    let url = path(request)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? response.write(to: url, options: .atomic)
  }
}
