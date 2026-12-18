import AppKit
import ScreencapCore
import SwiftUI

/// How swimlanes group the day's activities.
enum TimelineGrouping: String, CaseIterable, Equatable {
  case threads
  case apps
}

/// How the timeline is drawn; the Timeline page sets these.
struct TimelineOptions: Equatable {
  /// Points of width per minute.
  var zoom: CGFloat = 2.2
  /// Maximum swimlane rows before the rest share one; 0 means show every lane.
  var rows = 0
  /// A lane's activities closer than this draw as one block.
  var mergeMinutes: Double = 5
  /// Whether swimlanes group activities by thread or by dominant app.
  var grouping: TimelineGrouping = .threads
}

/// The day as horizontal thread swimlanes, time flowing left to right: a row for each of the day's biggest threads
/// and one for the rest. A thread's activities with less than `mergeMinutes` between them draw as one block, titled
/// by its longest activity; a thin line joins its blocks while the thread is going on (no gap over `runGap`).
/// Breaks longer than `breakGap` fold into a narrow vertical band. A top minimap shows the whole day with a
/// draggable viewport frame; the time axis stays pinned at the top and thread titles stay pinned on the left.
struct ParallelTimeline: View {
  let model: AppModel
  var options = TimelineOptions()
  /// Incrementing this jumps the horizontal scroll to the latest activity (the right edge).
  var jumpToLatestToken = 0

  @State private var position = ScrollPosition(x: 0, y: 0)
  @State private var scrollOffset: CGPoint = .zero
  @State private var viewportSize: CGSize = CGSize(width: 800, height: 480)
  @State private var hovering: CGPoint?
  @State private var hoveredLane: LaneKey?
  @State private var anchoredDay: Date?
  @Environment(\.pinnedTimelinePoint) private var pinned

  nonisolated static let runGap: Double = 40 * 60
  nonisolated static let breakGap: Double = 25 * 60
  nonisolated static let foldedBreak: CGFloat = 82
  /// Hour column width kept for `UnsortedTimeline` in `TimelinePage`.
  nonisolated static let gutter: CGFloat = 58
  nonisolated static let axisHeight: CGFloat = 28
  nonisolated static let rowHeight: CGFloat = 42
  nonisolated static let barHeight: CGFloat = 28
  nonisolated static let leadPadding: CGFloat = 12
  nonisolated static let tailPadding: CGFloat = 24

  static let cardWidth: CGFloat = 280
  /// The card's approximate height at `cardWidth`: a 16:10 screenshot, thread/time, title, padding.
  static let cardHeight: CGFloat = (cardWidth - 16) * 10 / 16 + 76

  private var labelWidth: CGFloat { model.selectedActivityID == nil ? 168 : 136 }

  var body: some View {
    let layout = Layout(model: model, options: options)
    let canvasWidth = max(layout.width, viewportSize.width)
    let canvasHeight = max(layout.height, viewportSize.height)
    let pointer = pinned ?? hovering
    let hovered = pointer.flatMap { layout.activity(at: $0) }
    let lit: LaneKey? =
      hovered.flatMap { layout.laneKey(for: $0) }
      ?? hoveredLane
      ?? (options.grouping == .threads ? model.hoveredThreadID.map { .thread($0) } : nil)

    VStack(alignment: .leading, spacing: 10) {
      TimelineMinimap(
        model: model,
        layout: layout,
        lit: lit,
        viewportX: scrollOffset.x,
        viewportWidth: viewportSize.width,
        onSeek: { targetX in
          let clamped = min(max(0, targetX), max(0, layout.width - viewportSize.width))
          position.scrollTo(x: clamped)
        }
      )

      VStack(spacing: 0) {
        // Pinned top time axis synced with horizontal scroll.
        HStack(spacing: 0) {
          Color.clear
            .frame(width: labelWidth, height: Self.axisHeight)
            .overlay(alignment: .trailing) { Rectangle().fill(Theme.hairline).frame(width: 1) }
          axisView(layout: layout)
            .frame(maxWidth: .infinity)
            .frame(height: Self.axisHeight)
        }
        .background(Theme.page)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }

        // Pinned left lane titles synced with vertical scroll + bi-directional main canvas.
        HStack(spacing: 0) {
          rowsHeader(layout: layout, lit: lit)
            .frame(width: labelWidth)
            .frame(maxHeight: .infinity, alignment: .top)
            .clipped()
            .background(Theme.page)
            .overlay(alignment: .trailing) { Rectangle().fill(Theme.hairline).frame(width: 1) }

          ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
              Canvas { context, size in
                draw(layout, lit: lit, selectedID: model.selectedActivityID, in: &context, size: size)
              }
              .frame(width: canvasWidth, height: canvasHeight)
              .contentShape(Rectangle())
              .onContinuousHover { phase in
                switch phase {
                case .active(let point): hovering = point
                case .ended: hovering = nil
                }
              }
              .onTapGesture(coordinateSpace: .local) { location in
                if let activity = layout.activity(at: location) {
                  let moment = min(max(layout.t(location.x), activity.startAt), activity.endAt)
                  model.select(activity, capture: model.capture(of: activity, at: moment))
                }
              }

              if let hovered, let pointer {
                let moment = min(max(layout.t(pointer.x), hovered.startAt), hovered.endAt)
                let capture = model.capture(of: hovered, at: moment)
                let cardOrigin = cardOrigin(for: pointer, canvasHeight: canvasHeight)
                StripPreview(model: model, activity: hovered, capture: capture, at: moment, width: Self.cardWidth)
                  .offset(x: cardOrigin.x, y: cardOrigin.y)
                  .allowsHitTesting(false)
              }
            }
            .frame(width: canvasWidth, height: canvasHeight, alignment: .topLeading)
            .background(HorizontalWheelAdapter(canScrollVertically: layout.height > viewportSize.height + 1))
          }
          .scrollPosition($position)
          .scrollContentBackground(.hidden)
          .onScrollGeometryChange(for: ScrollGeometrySnapshot.self) { geo in
            ScrollGeometrySnapshot(
              offset: CGPoint(x: max(0, geo.contentOffset.x + geo.contentInsets.leading), y: max(0, geo.contentOffset.y + geo.contentInsets.top)),
              viewport: geo.visibleRect.size
            )
          } action: { _, next in
            scrollOffset = next.offset
            let wasUnset = viewportSize.width <= 1 || anchoredDay != model.day
            viewportSize = next.viewport
            if wasUnset, next.viewport.width > 1 {
              anchoredDay = model.day
              scrollToInitialPosition(layout: layout, viewportWidth: next.viewport.width)
            }
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
      .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.page))
      .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline))
      .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
    .onChange(of: model.day) {
      hovering = nil
      hoveredLane = nil
      anchoredDay = model.day
      scrollToInitialPosition(layout: Layout(model: model, options: options), viewportWidth: viewportSize.width)
    }
    .onChange(of: options.grouping) {
      hovering = nil
      hoveredLane = nil
    }
    .onChange(of: jumpToLatestToken) {
      let currentLayout = Layout(model: model, options: options)
      let targetX = max(0, currentLayout.width - viewportSize.width)
      position.scrollTo(x: targetX)
    }
    .onChange(of: options.zoom) { oldZoom, newZoom in
      guard viewportSize.width > 1 else { return }
      var oldOptions = options
      oldOptions.zoom = oldZoom
      let oldLayout = Layout(model: model, options: oldOptions)
      let newLayout = Layout(model: model, options: options)
      let centerT = oldLayout.t(scrollOffset.x + viewportSize.width / 2)
      let targetX = min(max(0, newLayout.x(centerT) - viewportSize.width / 2), max(0, newLayout.width - viewportSize.width))
      position.scrollTo(x: targetX)
    }
  }

  private func scrollToInitialPosition(layout: Layout, viewportWidth: CGFloat) {
    guard viewportWidth > 1 else { return }
    let targetX = model.isToday ? max(0, layout.width - viewportWidth) : 0
    position.scrollTo(x: targetX, y: 0)
  }

  private func axisView(layout: Layout) -> some View {
    Canvas { context, size in
      let offsetX = scrollOffset.x
      for (t, x) in layout.hourMarks {
        let screenX = x - offsetX
        guard screenX >= -48, screenX <= size.width + 48 else { continue }
        context.fill(Path(CGRect(x: screenX, y: size.height - 6, width: 0.5, height: 6)), with: .color(Theme.hairline))
        context.draw(
          Text(clockText(t)).font(.mono(11)).foregroundStyle(Theme.ink6),
          at: CGPoint(x: screenX + 4, y: size.height / 2),
          anchor: .leading
        )
      }
      for fold in layout.folds {
        let screenX = fold.x - offsetX
        guard screenX + Self.foldedBreak >= 0, screenX <= size.width else { continue }
        let pill = CGRect(x: screenX + 4, y: 5, width: Self.foldedBreak - 8, height: size.height - 10)
        let pillShape = Path(roundedRect: pill, cornerRadius: 5)
        context.fill(pillShape, with: .color(Theme.wash))
        var pillContext = context
        pillContext.clip(to: pillShape)
        pillContext.draw(
          Text(L10n.format("Away %@", durationText(fold.minutes))).font(.ui(10, .medium)).foregroundStyle(Theme.ink5),
          at: CGPoint(x: pill.midX, y: pill.midY),
          anchor: .center
        )
      }
    }
    .clipped()
  }

  private func rowsHeader(layout: Layout, lit: LaneKey?) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(Array(layout.rows.enumerated()), id: \.offset) { _, row in
        RowTitle(
          model: model,
          row: row,
          compact: model.selectedActivityID != nil,
          dimmed: lit != nil && lit != row.laneKey,
          onHoverLane: { lane in hoveredLane = lane }
        )
        .frame(height: Self.rowHeight)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline.opacity(0.6)).frame(height: 0.5) }
      }
    }
    .offset(y: -scrollOffset.y)
  }

  /// Keeps the floating preview inside the visible viewport, avoiding left/right and top/bottom edges.
  private func cardOrigin(for pointer: CGPoint, canvasHeight: CGFloat) -> CGPoint {
    let minX = scrollOffset.x + 8
    let maxX = max(minX, scrollOffset.x + viewportSize.width - Self.cardWidth - 8)
    let x = min(max(minX, pointer.x - Self.cardWidth / 2), maxX)

    let rowIndex = max(0, Int(pointer.y / Self.rowHeight))
    let rowTop = CGFloat(rowIndex) * Self.rowHeight
    let rowBottom = rowTop + Self.rowHeight

    let visibleTop = scrollOffset.y + 8
    let visibleBottom = min(canvasHeight, scrollOffset.y + viewportSize.height) - 8
    let below = rowBottom + 8
    let above = rowTop - 8 - Self.cardHeight
    let y: CGFloat
    if below + Self.cardHeight <= visibleBottom {
      y = below
    } else if above >= visibleTop {
      y = above
    } else {
      y = max(visibleTop, visibleBottom - Self.cardHeight)
    }
    return CGPoint(x: x, y: y)
  }

  private func draw(_ layout: Layout, lit: LaneKey?, selectedID: Int64?, in context: inout GraphicsContext, size: CGSize) {
    // Horizontal swimlane dividers.
    for index in layout.rows.indices {
      let y = CGFloat(index + 1) * Self.rowHeight
      context.fill(Path(CGRect(x: 0, y: y, width: size.width, height: 0.5)), with: .color(Theme.hairline.opacity(0.6)))
    }
    // Vertical hour gridlines.
    for (_, x) in layout.hourMarks {
      context.fill(Path(CGRect(x: x, y: 0, width: 0.5, height: size.height)), with: .color(Theme.hairline))
    }
    // Folded break vertical bands.
    for fold in layout.folds {
      let band = CGRect(x: fold.x + 6, y: 6, width: Self.foldedBreak - 12, height: max(0, size.height - 12))
      context.fill(Path(roundedRect: band, cornerRadius: 8), with: .color(Theme.wash))
    }

    let barOffset = (Self.rowHeight - Self.barHeight) / 2
    for (index, row) in layout.rows.enumerated() {
      let rowY = CGFloat(index) * Self.rowHeight
      let barY = rowY + barOffset

      // While a lane is going on: a thin horizontal line between its blocks.
      for run in row.runs where !row.isRest {
        let left = layout.x(run.start), right = layout.x(run.end)
        context.fill(
          Path(CGRect(x: left, y: rowY + Self.rowHeight / 2 - 1, width: max(0, right - left), height: 2)),
          with: .color(layout.color(run.laneKey, lit: lit).opacity(0.3))
        )
      }

      for block in row.blocks {
        let left = layout.x(block.start)
        let width = max(6, layout.x(block.end) - left)
        let rect = CGRect(x: left, y: barY, width: width, height: Self.barHeight)
        let shape = Path(roundedRect: rect, cornerRadius: min(7, width / 2))
        let isSelected = selectedID != nil && block.activities.contains { $0.id == selectedID }
        let fillColor = layout.color(block.laneKey, lit: isSelected ? block.laneKey : lit)
        context.fill(shape, with: .color(fillColor))

        if isSelected {
          context.stroke(shape, with: .color(Theme.ink), lineWidth: 2)
        }

        // Single-line title inside the block when wide enough; the rest lane prefixes its lane name.
        guard rect.width >= 42 else { continue }
        let name = row.isRest ? layout.restBlockPrefix(for: block, model: model) : ""
        let textAlpha = (lit == nil || lit == block.laneKey || isSelected) ? 0.96 : 0.55
        let availableWidth = max(0, rect.width - 16)
        let title = Self.fitSingleLine(name + block.main.label, font: Self.blockTitleFont, maxWidth: availableWidth)
        guard !title.isEmpty else { continue }
        var inner = context
        inner.clip(to: Path(CGRect(x: rect.minX + 8, y: rect.minY, width: availableWidth, height: rect.height)))
        inner.draw(
          Text(title)
            .font(.ui(11.5, .medium))
            .foregroundStyle(.white.opacity(textAlpha)),
          at: CGPoint(x: rect.minX + 8, y: rect.midY),
          anchor: .leading
        )
      }
    }
  }

  private static let blockTitleFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)

  /// Fits `string` into `maxWidth` on a single line, appending "…" when truncated.
  private static func fitSingleLine(_ string: String, font: NSFont, maxWidth: CGFloat) -> String {
    guard maxWidth > 0, !string.isEmpty else { return "" }
    let attrs: [NSAttributedString.Key: Any] = [.font: font]
    if (string as NSString).size(withAttributes: attrs).width <= maxWidth { return string }
    let ellipsis = "…"
    let ellipsisWidth = (ellipsis as NSString).size(withAttributes: attrs).width
    guard ellipsisWidth <= maxWidth else { return "" }
    let chars = Array(string)
    var low = 0, high = chars.count
    while low < high {
      let mid = (low + high + 1) / 2
      let candidate = String(chars[..<mid]) + ellipsis
      if (candidate as NSString).size(withAttributes: attrs).width <= maxWidth {
        low = mid
      } else {
        high = mid - 1
      }
    }
    guard low > 0 else { return "" }
    return String(chars[..<low]).trimmingCharacters(in: .whitespaces) + ellipsis
  }
}

private struct ScrollGeometrySnapshot: Equatable {
  var offset: CGPoint
  var viewport: CGSize
}

/// Converts vertical mouse-wheel scrolling into horizontal scrolling when Shift is held or when the timeline does not
/// need vertical scrolling, while leaving trackpad two-finger scrolling untouched.
private struct HorizontalWheelAdapter: NSViewRepresentable {
  var canScrollVertically: Bool

  func makeCoordinator() -> Coordinator { Coordinator() }

  func makeNSView(context: Context) -> NSView {
    let view = NSView(frame: .zero)
    context.coordinator.attach(to: view)
    context.coordinator.canScrollVertically = canScrollVertically
    return view
  }

  func updateNSView(_ nsView: NSView, context: Context) {
    context.coordinator.attach(to: nsView)
    context.coordinator.canScrollVertically = canScrollVertically
  }

  static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
    coordinator.detach()
  }

  @MainActor
  final class Coordinator {
    weak var view: NSView?
    var canScrollVertically = false
    private var monitor: Any?

    func attach(to view: NSView) {
      self.view = view
      guard monitor == nil else { return }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
        guard let self else { return event }
        return self.handle(event) ? nil : event
      }
    }

    func detach() {
      if let monitor { NSEvent.removeMonitor(monitor) }
      monitor = nil
    }

    private func handle(_ event: NSEvent) -> Bool {
      guard let view, let window = view.window, event.window === window,
        let scrollView = view.enclosingScrollView
      else { return false }
      // Only intercept wheel events inside this scroll view's visible clip area.
      let pointInClip = scrollView.contentView.convert(event.locationInWindow, from: nil)
      guard scrollView.contentView.bounds.contains(pointInClip) else { return false }
      // Leave trackpad gestures and native horizontal wheels alone.
      guard !event.hasPreciseScrollingDeltas, abs(event.scrollingDeltaX) < 0.01, abs(event.scrollingDeltaY) > 0.01 else {
        return false
      }
      let shiftHeld = event.modifierFlags.contains(.shift)
      guard shiftHeld || !canScrollVertically else { return false }

      let clip = scrollView.contentView
      let docWidth = scrollView.documentView?.bounds.width ?? 0
      let maxX = max(0, docWidth - clip.bounds.width)
      guard maxX > 0 else { return false }
      let step = event.scrollingDeltaY * 28
      let nextX = min(max(0, clip.bounds.origin.x - step), maxX)
      clip.scroll(to: NSPoint(x: nextX, y: clip.bounds.origin.y))
      scrollView.reflectScrolledClipView(clip)
      return true
    }
  }
}

/// Whole-day overview strip with a draggable viewport indicator.
private struct TimelineMinimap: View {
  let model: AppModel
  let layout: ParallelTimeline.Layout
  let lit: ParallelTimeline.LaneKey?
  let viewportX: CGFloat
  let viewportWidth: CGFloat
  let onSeek: (CGFloat) -> Void

  var body: some View {
    GeometryReader { geo in
      let total = max(layout.width, 1)
      let barWidth = max(geo.size.width, 1)
      let visibleFraction = min(1, max(0, viewportWidth / total))
      let startFraction = min(max(0, viewportX / total), max(0, 1 - visibleFraction))
      let indicatorWidth = max(24, barWidth * visibleFraction)
      let indicatorX = min(barWidth - indicatorWidth, barWidth * startFraction)

      ZStack(alignment: .leading) {
        Canvas { context, size in
          context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6), with: .color(Theme.wash))
          let rowCount = max(1, layout.rows.count)
          let laneH = max(2, (size.height - 6) / CGFloat(rowCount))
          for (index, row) in layout.rows.enumerated() {
            let y = 3 + CGFloat(index) * laneH
            let h = max(1.5, laneH - 1)
            for block in row.blocks {
              let x = (layout.x(block.start) / total) * size.width
              let w = max(2, ((layout.x(block.end) - layout.x(block.start)) / total) * size.width)
              context.fill(
                Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: 1),
                with: .color(layout.color(block.laneKey, lit: lit))
              )
            }
          }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

        if layout.width > viewportWidth + 1 {
          RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Theme.ink.opacity(0.08))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.ink.opacity(0.55), lineWidth: 1.2))
            .frame(width: indicatorWidth, height: geo.size.height)
            .offset(x: indicatorX)
        }
      }
      .contentShape(Rectangle())
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { value in
            let fraction = min(max(0, value.location.x / barWidth), 1)
            onSeek(fraction * total - viewportWidth / 2)
          }
      )
    }
    .frame(height: 20)
  }
}

private struct PinnedTimelinePoint: EnvironmentKey {
  static let defaultValue: CGPoint? = nil
}

extension EnvironmentValues {
  /// Where the pointer is on the timeline, in its own coordinates (offscreen snapshots, which cannot hover).
  var pinnedTimelinePoint: CGPoint? {
    get { self[PinnedTimelinePoint.self] }
    set { self[PinnedTimelinePoint.self] = newValue }
  }
}

extension ParallelTimeline {
  /// Stable identity of a swimlane (either a thread or a dominant app).
  enum LaneKey: Hashable {
    case thread(Int64)
    case app(String)

    /// Stable positive integer for `Theme.mark(_:)` colour lookup.
    var colorSeed: Int64 {
      switch self {
      case .thread(let id):
        return id
      case .app(let key):
        // Deterministic FNV-1a 64-bit hash so app lane colours stay stable across launches.
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in key.utf8 {
          hash ^= UInt64(byte)
          hash &*= 1_099_511_628_211
        }
        return Int64(bitPattern: hash & 0x7FFF_FFFF_FFFF_FFFF)
      }
    }
  }

  /// Dominant app metadata for an activity when grouping by app.
  struct AppInfo: Equatable {
    let key: String
    let bundleID: String?
    let name: String
  }

  /// A lane's activities with no gap over `runGap` between them: the lane is going on.
  struct Run {
    let laneKey: LaneKey?
    var start: Double
    var end: Double
  }

  /// A lane's activities close enough together to draw as one.
  struct Block {
    let laneKey: LaneKey?
    var activities: [Activity]
    var start: Double { activities.first!.startAt }
    var end: Double { activities.map(\.endAt).max()! }
    /// The longest activity, which titles the block.
    var main: Activity { activities.max { $0.minutes < $1.minutes }! }
  }

  enum RowKind: Equatable {
    case thread(Int64)
    case app(AppInfo)
    case rest(foldedCount: Int, unassignedCount: Int, grouping: TimelineGrouping)
  }

  struct Row {
    let kind: RowKind
    let minutes: Double
    var blocks: [Block]
    var runs: [Run]

    var laneKey: LaneKey? {
      switch kind {
      case .thread(let id): .thread(id)
      case .app(let info): .app(info.key)
      case .rest: nil
      }
    }

    var isRest: Bool {
      if case .rest = kind { return true }
      return false
    }
  }

  struct Fold {
    let x: CGFloat
    let minutes: Double
  }

  /// The rows, the horizontal time scale with its folded breaks, and where each activity is drawn.
  struct Layout {
    var rows: [Row] = []
    var stops: [(t: Double, x: CGFloat)] = []
    var folds: [Fold] = []
    var width: CGFloat = 0
    var height: CGFloat = 0
    let grouping: TimelineGrouping
    let shown: Set<LaneKey>
    private let activityLane: [Int64: LaneKey]
    private let appInfos: [String: AppInfo]

    @MainActor init(model: AppModel, options: TimelineOptions) {
      grouping = options.grouping
      let activities = model.timeline.items.flatMap { item -> [Activity] in
        if case .session(let s) = item { return s.activities + s.detours }
        return []
      }
      .filter { $0.endAt > model.span.lowerBound }
      .sorted { $0.startAt < $1.startAt }

      var laneByActivityID: [Int64: LaneKey] = [:]
      var appsByKey: [String: AppInfo] = [:]
      var minutes: [LaneKey: Double] = [:]

      for activity in activities {
        let key: LaneKey?
        switch options.grouping {
        case .threads:
          key = activity.threadID.map { .thread($0) }
        case .apps:
          if let info = Self.dominantApp(of: activity, model: model) {
            appsByKey[info.key] = appsByKey[info.key] ?? info
            key = .app(info.key)
          } else {
            key = nil
          }
        }
        if let key {
          if let id = activity.id { laneByActivityID[id] = key }
          minutes[key, default: 0] += activity.minutes
        }
      }

      activityLane = laneByActivityID
      appInfos = appsByKey

      let ranked = minutes.sorted { a, b in
        if a.value != b.value { return a.value > b.value }
        return Self.sortTitle(for: a.key, apps: appsByKey, model: model) < Self.sortTitle(for: b.key, apps: appsByKey, model: model)
      }

      let hasUnassigned = activities.contains { Self.laneKey(of: $0, grouping: options.grouping, lookup: laneByActivityID) == nil }
      let named: [(key: LaneKey, value: Double)]
      if options.rows <= 0 {
        named = ranked
      } else {
        let restExists = hasUnassigned || ranked.count > options.rows
        named = Array(ranked.prefix(max(1, options.rows - (restExists ? 1 : 0))))
      }

      shown = Set(named.map(\.key))
      let merge = options.mergeMinutes * 60
      rows = named.map { entry in
        let own = activities.filter { Self.laneKey(of: $0, grouping: options.grouping, lookup: laneByActivityID) == entry.key }
        let rowKind: RowKind = switch entry.key {
        case .thread(let id): .thread(id)
        case .app(let appKey): .app(appsByKey[appKey] ?? AppInfo(key: appKey, bundleID: nil, name: appKey))
        }
        return Row(
          kind: rowKind,
          minutes: entry.value,
          blocks: Self.blocks(of: own, merge: merge) { _ in entry.key },
          runs: Self.runs(of: own, laneKey: entry.key)
        )
      }

      let rest = activities.filter { activity in
        guard let key = Self.laneKey(of: activity, grouping: options.grouping, lookup: laneByActivityID) else { return true }
        return !shown.contains(key)
      }
      if !rest.isEmpty {
        let foldedCount = max(0, ranked.count - named.count)
        let unassignedCount = rest.filter { Self.laneKey(of: $0, grouping: options.grouping, lookup: laneByActivityID) == nil }.count
        rows.append(
          Row(
            kind: .rest(foldedCount: foldedCount, unassignedCount: unassignedCount, grouping: options.grouping),
            minutes: rest.map(\.minutes).reduce(0, +),
            blocks: Self.blocks(of: rest, merge: merge) { Self.laneKey(of: $0, grouping: options.grouping, lookup: laneByActivityID) },
            runs: []
          )
        )
      }
      buildScale(activities, zoom: options.zoom)
      width = (stops.last?.x ?? 0) + ParallelTimeline.tailPadding
      height = CGFloat(rows.count) * ParallelTimeline.rowHeight
    }

    func laneKey(for activity: Activity) -> LaneKey? {
      Self.laneKey(of: activity, grouping: grouping, lookup: activityLane)
    }

    private static func laneKey(of activity: Activity, grouping: TimelineGrouping, lookup: [Int64: LaneKey]) -> LaneKey? {
      switch grouping {
      case .threads:
        return activity.threadID.map { .thread($0) }
      case .apps:
        return activity.id.flatMap { lookup[$0] }
      }
    }

    @MainActor private static func sortTitle(for key: LaneKey, apps: [String: AppInfo], model: AppModel) -> String {
      switch key {
      case .thread(let id): model.threadName(id)
      case .app(let appKey): apps[appKey]?.name ?? appKey
      }
    }

    /// Dominant foreground app of `activity`, weighted by capture dwell time (ignoring Screencap itself unless it is the only app).
    @MainActor private static func dominantApp(of activity: Activity, model: AppModel) -> AppInfo? {
      let captures = model.captures(of: activity).sorted { $0.at < $1.at }
      guard !captures.isEmpty else { return nil }
      let nonOwn = captures.filter { $0.context.bundleID != AppModel.ownBundleID }
      let pool = nonOwn.isEmpty ? captures : nonOwn

      var secondsByKey: [String: Double] = [:]
      var infoByKey: [String: AppInfo] = [:]
      for (index, capture) in pool.enumerated() {
        let bundle = capture.context.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let appName = capture.context.appName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBundle = (bundle?.isEmpty == false) ? bundle : nil
        let normalizedName = (appName?.isEmpty == false) ? appName : nil
        guard let rawKey = normalizedBundle ?? normalizedName else { continue }
        let key = rawKey.lowercased()
        let gap = index + 1 < pool.count ? max(5, min(pool[index + 1].at - capture.at, 90)) : 30
        secondsByKey[key, default: 0] += gap
        if let existing = infoByKey[key] {
          // Prefer an entry that carries both a non-empty bundleID and a readable appName.
          if existing.bundleID == nil, normalizedBundle != nil {
            infoByKey[key] = AppInfo(key: key, bundleID: normalizedBundle, name: normalizedName ?? existing.name)
          }
        } else {
          infoByKey[key] = AppInfo(key: key, bundleID: normalizedBundle, name: normalizedName ?? normalizedBundle ?? rawKey)
        }
      }

      guard let bestKey = secondsByKey.max(by: { a, b in
        if a.value != b.value { return a.value < b.value }
        return a.key > b.key
      })?.key else { return nil }
      return infoByKey[bestKey]
    }

    @MainActor func restBlockPrefix(for block: Block, model: AppModel) -> String {
      switch block.laneKey {
      case .thread(let id):
        return "\(model.threadName(id)) · "
      case .app(let appKey):
        let name = appInfos[appKey]?.name ?? appKey
        return "\(name) · "
      case nil:
        return grouping == .threads ? "\(model.threadName(nil)) · " : ""
      }
    }

    /// Neighbouring activities of one lane with at most `merge` seconds between them become one block.
    static func blocks(of activities: [Activity], merge: Double, keyFor: (Activity) -> LaneKey?) -> [Block] {
      var blocks: [Block] = []
      for activity in activities {
        let key = keyFor(activity)
        if let last = blocks.last, last.laneKey == key, activity.startAt - last.end <= merge {
          blocks[blocks.count - 1].activities.append(activity)
        } else {
          blocks.append(Block(laneKey: key, activities: [activity]))
        }
      }
      return blocks
    }

    static func runs(of activities: [Activity], laneKey: LaneKey?) -> [Run] {
      var runs: [Run] = []
      for activity in activities {
        if let last = runs.last, activity.startAt - last.end <= ParallelTimeline.runGap {
          runs[runs.count - 1].end = max(last.end, activity.endAt)
        } else {
          runs.append(Run(laneKey: laneKey, start: activity.startAt, end: activity.endAt))
        }
      }
      return runs
    }

    mutating func buildScale(_ activities: [Activity], zoom: CGFloat) {
      var busy: [(Double, Double)] = []
      for activity in activities {
        if let last = busy.last, activity.startAt - last.1 <= ParallelTimeline.breakGap {
          busy[busy.count - 1].1 = max(last.1, activity.endAt)
        } else {
          busy.append((activity.startAt, activity.endAt))
        }
      }
      var x: CGFloat = ParallelTimeline.leadPadding
      for (index, stretch) in busy.enumerated() {
        if index > 0 {
          folds.append(Fold(x: x, minutes: (stretch.0 - busy[index - 1].1) / 60))
          x += ParallelTimeline.foldedBreak
        }
        stops.append((stretch.0, x))
        x += CGFloat((stretch.1 - stretch.0) / 60) * zoom
        stops.append((stretch.1, x))
      }
    }

    func x(_ t: Double) -> CGFloat {
      guard let first = stops.first else { return 0 }
      if t <= first.t { return first.x }
      for (a, b) in zip(stops, stops.dropFirst()) where t <= b.t {
        if b.t <= a.t { return b.x }
        return a.x + CGFloat((t - a.t) / (b.t - a.t)) * (b.x - a.x)
      }
      return stops.last!.x
    }

    /// The moment drawn at horizontal coordinate `x`.
    func t(_ x: CGFloat) -> Double {
      guard let first = stops.first else { return 0 }
      if x <= first.x { return first.t }
      for (a, b) in zip(stops, stops.dropFirst()) where x <= b.x {
        if b.x <= a.x { return b.t }
        return a.t + Double((x - a.x) / (b.x - a.x)) * (b.t - a.t)
      }
      return stops.last!.t
    }

    func color(_ laneKey: LaneKey?, lit: LaneKey?) -> Color {
      var color = laneKey.map { shown.contains($0) } == true
        ? Theme.mark(laneKey?.colorSeed).foreground
        : Theme.ink5.opacity(0.55)
      if let lit, lit != laneKey { color = color.opacity(0.22) }
      return color
    }

    /// Hours inside busy stretches: a folded break has no clock.
    var hourMarks: [(Double, CGFloat)] {
      var marks: [(Double, CGFloat)] = []
      for pair in stride(from: 0, to: stops.count - 1, by: 2) {
        let (a, b) = (stops[pair], stops[pair + 1])
        var hour = (a.t / 3600).rounded(.up) * 3600
        while hour <= b.t {
          marks.append((hour, x(hour)))
          hour += 3600
        }
      }
      return marks
    }

    /// The activity under `point` in canvas coordinates: within the block there, the one at that moment, else the block's longest.
    func activity(at point: CGPoint) -> Activity? {
      guard point.y >= 0, point.x >= 0 else { return nil }
      let index = Int(point.y / ParallelTimeline.rowHeight)
      guard rows.indices.contains(index),
        let block = rows[index].blocks.first(where: { x($0.start) - 2 <= point.x && point.x <= max(x($0.end), x($0.start) + 6) + 2 })
      else { return nil }
      let moment = t(point.x)
      return block.activities.first { $0.startAt <= moment && moment < $0.endAt } ?? block.main
    }
  }

  /// One pinned left row header: lane icon, name and day duration. Hovering lights the row; clicking a thread opens it.
  struct RowTitle: View {
    let model: AppModel
    let row: Row
    var compact = false
    var dimmed = false
    var onHoverLane: (LaneKey?) -> Void = { _ in }
    @State private var hovering = false

    private var titleText: String {
      switch row.kind {
      case .thread(let id):
        return model.threadName(id)
      case .app(let info):
        return info.name
      case .rest(let foldedCount, let unassignedCount, let grouping):
        if foldedCount > 0 {
          switch grouping {
          case .threads:
            let format = foldedCount == 1 ? "Everything else (%d thread)" : "Everything else (%d threads)"
            return L10n.format(format, foldedCount)
          case .apps:
            let format = foldedCount == 1 ? "Everything else (%d app)" : "Everything else (%d apps)"
            return L10n.format(format, foldedCount)
          }
        }
        if unassignedCount > 0 {
          return grouping == .threads
            ? L10n.text("Everything else (unassigned)")
            : L10n.text("Everything else (unknown app)")
        }
        return L10n.text("Everything else")
      }
    }

    var body: some View {
      let iconSize: CGFloat = compact ? 18 : 20
      HStack(spacing: compact ? 6 : 8) {
        switch row.kind {
        case .thread(let id):
          ThreadMark(model: model, threadID: id, size: iconSize)
        case .app(let info):
          PlaceGlyph(model: model, bundleID: info.bundleID, host: nil, size: iconSize)
        case .rest:
          Image(systemName: "square.stack")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Theme.ink5)
            .frame(width: iconSize, height: iconSize)
        }
        VStack(alignment: .leading, spacing: 1) {
          Text(titleText)
            .font(.ui(12, .medium))
            .foregroundStyle(Theme.ink2)
            .lineLimit(1)
            .truncationMode(.tail)
          Text(durationText(row.minutes))
            .font(.mono(10.5))
            .foregroundStyle(Theme.ink5)
            .lineLimit(1)
        }
        Spacer(minLength: 0)
      }
      .padding(.horizontal, compact ? 8 : 10)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
      .opacity(dimmed ? 0.45 : 1)
      .background(hovering ? Theme.wash : .clear)
      .contentShape(Rectangle())
      .help(titleText)
      .onHover { inside in
        guard let lane = row.laneKey else { return }
        hovering = inside
        onHoverLane(inside ? lane : nil)
        if case .thread(let id) = row.kind {
          if inside { model.hoveredThreadID = id } else if model.hoveredThreadID == id { model.hoveredThreadID = nil }
        }
      }
      .onTapGesture {
        guard case .thread(let id) = row.kind else { return }
        model.section = .threads
        model.openThreadID = id
        model.refresh()
      }
    }
  }
}
