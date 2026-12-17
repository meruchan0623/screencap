import AppKit
import ImageIO
import ScreencapCore
import SwiftUI

/// Capsule button on the wash; `prominent` is the ink "on" state (white text on ink).
struct PillStyle: ButtonStyle {
  var prominent = false
  var destructive = false
  var height: CGFloat = 28

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.ui(12.5, .medium))
      .foregroundStyle(prominent ? Theme.onInk : destructive ? Theme.destructive : Theme.ink2)
      .padding(.horizontal, 12)
      .frame(height: height)
      .background(Capsule().fill(prominent ? Theme.ink : configuration.isPressed ? Theme.washHover : Theme.wash))
      .modifier(PressScale(pressed: configuration.isPressed))
      .contentShape(Capsule())
  }
}

/// A pressed button dips to 0.97; with Reduce Motion it stays still.
struct PressScale: ViewModifier {
  let pressed: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.scaleEffect(pressed && !reduceMotion ? 0.97 : 1).animation(Theme.press, value: pressed)
  }
}

/// A read-only or secondary capsule: transparent with a hairline outline.
struct OutlinePillStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.ui(12.5, .medium))
      .foregroundStyle(Theme.ink4)
      .padding(.horizontal, 11)
      .frame(height: 28)
      .overlay(Capsule().strokeBorder(Theme.hairline))
      .modifier(PressScale(pressed: configuration.isPressed))
      .contentShape(Capsule())
  }
}

/// A round icon button whose disc darkens under the pointer.
struct RoundIconButton: View {
  let systemName: String
  var size: CGFloat = 30
  /// A small dot at the top right, for something waiting behind the button.
  var dot: Color?
  let action: () -> Void
  @State private var hovering = false

  var body: some View {
    Button(action: action) {
      Image(systemName: systemName)
        .font(.system(size: size * 0.42, weight: .medium))
        .foregroundStyle(hovering ? Theme.ink : Theme.ink3)
        .frame(width: size, height: size)
        .background(Circle().fill(Theme.wash).opacity(hovering ? 1 : 0.7))
        .overlay(alignment: .topTrailing) {
          if let dot { Circle().fill(dot).frame(width: size * 0.26, height: size * 0.26).offset(x: -size * 0.04, y: size * 0.04) }
        }
    }
    .buttonStyle(.plain)
    .onHover { hovering = $0 }
    .animation(Theme.hover, value: hovering)
  }
}

/// A thread's identity: the icon of the site or app it happens in, else its colour.
struct ThreadMark: View {
  let model: AppModel
  let threadID: Int64?
  var size: CGFloat = 32

  var body: some View {
    let colors = Theme.mark(threadID)
    if let found = model.place(of: threadID), let image = model.icons.image(for: found.place, app: found.app) {
      model.icons.icon(image, for: found.place)
        .frame(width: size * 0.78, height: size * 0.78)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.2, style: .continuous))
        .frame(width: size, height: size)
    } else {
      RoundedRectangle(cornerRadius: size * 0.3, style: .continuous).fill(colors.background)
        .overlay(Circle().fill(colors.foreground).frame(width: size * 0.3, height: size * 0.3))
        .frame(width: size, height: size)
    }
  }
}

struct Dot: View {
  var color: Color
  var size: CGFloat = 6
  var body: some View { Circle().fill(color).frame(width: size, height: size) }
}

/// Filled wash chip with a thread dot, a title and a mono trailing value.
struct ThreadChip: View {
  let threadID: Int64?
  let title: String
  var trailing: String?

  var body: some View {
    HStack(spacing: 7) {
      Dot(color: Theme.mark(threadID).foreground)
      Text(title).font(.ui(12.5, .medium)).foregroundStyle(Theme.ink2).lineLimit(1)
      if let trailing { Text(trailing).font(.mono(11)).foregroundStyle(Theme.ink5) }
    }
    .padding(.leading, 9).padding(.trailing, 11)
    .frame(height: 28)
    .background(Capsule().fill(Theme.wash))
  }
}

struct SectionLabel: View {
  let text: String
  init(_ text: String) { self.text = text }
  var body: some View { Text(text).font(.ui(12, .medium)).foregroundStyle(Theme.ink6) }
}

/// The highlighter over a search match.
struct MatchMark: View {
  static let color = Color(hex: 0xF5C542)

  var body: some View {
    RoundedRectangle(cornerRadius: 3, style: .continuous).fill(Self.color.opacity(0.2))
      .overlay(RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(Self.color, lineWidth: 1.5))
  }
}

/// Decodes frames and thumbnails off the main thread, downscaled to what a view needs, and keeps up to 96 MB of them
/// decoded. A count limit alone let a scrolled full-width Day page hold 400 frames of up to 1.4 MB each, and the app
/// reached 850 MB.
final class ImageLoader: @unchecked Sendable {
  static let shared = ImageLoader()
  private let cache = NSCache<NSString, NSImage>()

  init() { cache.totalCostLimit = 96 << 20 }

  /// Lets every decoded image go, when the main window closes.
  func removeAll() { cache.removeAllObjects() }

  static func key(_ url: URL, _ maxPixels: Int, _ crop: ScreenRect?) -> NSString {
    "\(url.path)#\(maxPixels)#\(crop.map { "\($0.x),\($0.y),\($0.width),\($0.height)" } ?? "")" as NSString
  }

  /// Room for every picture of a drawn film at once.
  func makeRoom() { cache.totalCostLimit = 4 << 30 }

  /// Decoded here and now, for a frame that is being drawn.
  func now(_ url: URL, maxPixels: Int, crop: ScreenRect? = nil) -> NSImage? {
    if let image = cached(url, maxPixels: maxPixels, crop: crop) { return image }
    guard let cg = FrameEncoder.image(at: url, maxPixels: maxPixels, crop: crop) else { return nil }
    let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    cache.setObject(image, forKey: Self.key(url, maxPixels, crop), cost: cg.width * cg.height * 4)
    return image
  }

  func cached(_ url: URL, maxPixels: Int, crop: ScreenRect? = nil) -> NSImage? { cache.object(forKey: Self.key(url, maxPixels, crop)) }

  func load(_ url: URL, maxPixels: Int, crop: ScreenRect? = nil) async -> NSImage? {
    let key = Self.key(url, maxPixels, crop)
    if let image = cache.object(forKey: key) { return image }
    let image = await Task.detached(priority: .userInitiated) { () -> NSImage? in
      guard let cg = FrameEncoder.image(at: url, maxPixels: maxPixels, crop: crop) else { return nil }
      return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }.value
    if let image { cache.setObject(image, forKey: key, cost: Int(image.size.width * image.size.height) * 4) }
    return image
  }
}

/// A screenshot on a wash tile with a hairline inner outline; fades in once decoded.
struct Screenshot: View {
  let url: URL?
  var maxPixels = 480
  var cornerRadius: CGFloat = 9
  /// Cut to the window that was in front, when the capture knows where it was.
  var crop: ScreenRect?
  /// Marks a place on the picture (fractions of it), such as the line a search matched.
  var mark: CGRect?
  @State private var image: NSImage?

  var body: some View {
    // The picture fills the space it is given as an overlay, so a crop of another shape is cut to that space and
    // never makes the card larger than its frame.
    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Theme.wash)
      .overlay {
        if let image {
          Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            .overlay {
              if let mark {
                GeometryReader { geo in
                  MatchMark()
                    .frame(width: mark.width * geo.size.width + 6, height: mark.height * geo.size.height + 4)
                    .offset(x: mark.minX * geo.size.width - 3, y: mark.minY * geo.size.height - 2)
                }
              }
            }
            .transition(.opacity)
        }
      }
      .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Theme.hairline))
    .task(id: url) {
      guard let url else { return }
      if let cached = ImageLoader.shared.cached(url, maxPixels: maxPixels, crop: crop) {
        image = cached
        return
      }
      let loaded = await ImageLoader.shared.load(url, maxPixels: maxPixels, crop: crop)
      withAnimation(Theme.easeOut) { image = loaded }
    }
  }
}

/// A capture's picture: its screenshot when one was kept, else `TextShot`, so a text-only capture never leaves an
/// empty box.
struct CaptureImage: View {
  let model: AppModel
  let capture: Capture?
  var maxPixels = 560
  var cornerRadius: CGFloat = 10
  /// Cut the screenshot to the window that was in front.
  var cropsToWindow = true
  /// Said when there is no capture at all (an activity whose captures are gone).
  var title: String?
  var mark: CGRect?

  var body: some View {
    if let url = capture.flatMap(model.frameURL) {
      Screenshot(url: url, maxPixels: maxPixels, cornerRadius: cornerRadius, crop: cropsToWindow ? capture?.window : nil, mark: mark)
    } else {
      TextShot(model: model, capture: capture, cornerRadius: cornerRadius, title: title)
    }
  }
}

/// What a capture showed when no screenshot of it was kept (text-only mode): the app or site with its icon, the
/// window title and the first lines of its screen text. Small sizes keep the icon and the title only.
struct TextShot: View {
  let model: AppModel
  let capture: Capture?
  var cornerRadius: CGFloat = 10
  var title: String?
  @State private var lines: [String] = []
  @State private var readID: String?

  var context: ForegroundContext { capture?.context ?? ForegroundContext() }

  var place: Place? {
    if let host = context.urlHost, !host.isEmpty { return .site(host) }
    return context.bundleID.map(Place.app)
  }

  var placeName: String {
    if let host = context.urlHost, !host.isEmpty { return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host }
    return context.appName ?? ""
  }

  var heading: String {
    let window = ForegroundContext.stableTitle(context.windowTitle).trimmingCharacters(in: .whitespaces)
    if !window.isEmpty { return window }
    return title ?? context.appName ?? L10n.text("No screenshot kept")
  }

  var body: some View {
    GeometryReader { geo in
      let size = geo.size
      ZStack(alignment: .topLeading) {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Theme.wash)
        if size.height < 70 || size.width < 110 {
          icon(min(size.height * 0.46, 26)).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
          let roomy = size.height > 150
          VStack(alignment: .leading, spacing: roomy ? 7 : 5) {
            HStack(spacing: 6) {
              icon(roomy ? 18 : 15)
              Text(placeName).font(.ui(roomy ? 11.5 : 10.5, .medium)).foregroundStyle(Theme.ink4).lineLimit(1)
              Spacer(minLength: 4)
              if let capture { Text(clockText(capture.at)).font(.mono(roomy ? 10.5 : 9.5)).foregroundStyle(Theme.ink6) }
            }
            Text(heading).font(.ui(roomy ? 14 : 12, .semibold)).foregroundStyle(Theme.ink2).lineLimit(2)
              .fixedSize(horizontal: false, vertical: true)
            if !lines.isEmpty {
              Text(lines.joined(separator: "\n")).font(.ui(roomy ? 11.5 : 10.5)).foregroundStyle(Theme.ink4).lineSpacing(roomy ? 2.5 : 1.5)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0.6), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            } else {
              Spacer(minLength: 0)
              if roomy, readID != nil, readID == capture?.id {
                Text(L10n.text("No text was read from this screen")).font(.ui(11)).foregroundStyle(Theme.ink6).lineLimit(1)
              }
            }
          }
          .padding(roomy ? 14 : 10)
          .frame(width: size.width, height: size.height, alignment: .topLeading)
        }
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).strokeBorder(Theme.hairline))
    .task(id: capture?.id) {
      guard let id = capture?.id else {
        lines = []
        return
      }
      let database = model.database
      let read = await Task.detached(priority: .userInitiated) { () -> [String] in
        TextPreview.lines((try? database.ocrLines(captureID: id)) ?? [], limit: 14, maxLength: 120)
      }.value
      lines = read
      readID = id
    }
  }

  @ViewBuilder func icon(_ side: CGFloat) -> some View {
    if let place, let image = model.icons.image(for: place, app: context.bundleID) {
      model.icons.icon(image, for: place).frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.22, style: .continuous))
    } else {
      Image(systemName: "text.alignleft").font(.system(size: side * 0.7, weight: .medium)).foregroundStyle(Theme.ink5)
        .frame(width: side, height: side)
    }
  }
}
