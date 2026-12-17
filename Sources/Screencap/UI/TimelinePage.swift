import ScreencapCore
import SwiftUI

/// The day as threads side by side, on a page of its own: how it is drawn is set at the top (zoom, how many threads
/// get a column, how close a thread's activities must be to draw as one), the column titles stay pinned, and the
/// settings are remembered.
struct TimelinePage: View {
  @Bindable var model: AppModel
  @AppStorage("timeline.zoom") private var zoom = 2.2
  @AppStorage("timeline.columns") private var columns = 6
  @AppStorage("timeline.merge") private var merge = 5.0
  @State private var position = ScrollPosition(edge: .top)

  var options: TimelineOptions { TimelineOptions(zoom: zoom, columns: columns, mergeMinutes: merge) }

  var body: some View {
    ScrollView {
      LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
        if model.timeline.items.isEmpty {
          if model.unsortedStretches.isEmpty {
            EmptyDayNote(model: model).padding(.top, 28)
          } else {
            UnsortedTimeline(model: model, stretches: model.unsortedStretches, showsIntro: true).padding(.top, 22)
          }
        } else {
          controls.padding(.top, 20).padding(.bottom, 6)
          Section {
            ParallelTimeline(model: model, options: options).padding(.top, 6)
          } header: {
            ParallelTimeline.Header(model: model, options: options)
              .padding(.top, 10).padding(.bottom, 8)
              .background(Theme.page)
              .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
          }
          if !pendingTail.isEmpty {
            UnsortedTimeline(model: model, stretches: pendingTail, showsIntro: false).padding(.top, 28)
          }
        }
      }
      .padding(.horizontal, 40).padding(.bottom, 44)
    }
    .scrollPosition($position)
    .scrollContentBackground(.hidden)
    .onChange(of: model.day) { position.scrollTo(edge: .top) }
  }

  /// Today's captures after its last activity, which understanding has not reached yet.
  var pendingTail: [CaptureStretch] {
    guard model.isToday, let last = model.timeline.items.last.flatMap({ item -> Double? in
      if case .session(let s) = item { return s.endAt }
      return nil
    }) else { return [] }
    return model.unsortedStretches.filter { $0.start >= last - 1 }
  }

  var controls: some View {
    HStack(spacing: 18) {
      Text(durationText(model.timeline.activeMinutes)).font(.mono(13)).foregroundStyle(Theme.ink4)
      Spacer()
      setting(L10n.text("Zoom"), selection: $zoom, options: [(1.2, L10n.text("Day")), (2.2, L10n.text("Hours")), (4.0, L10n.text("Minutes"))])
      setting(L10n.text("Columns"), selection: $columns, options: [(4, "4"), (6, "6"), (8, "8")])
      setting(L10n.text("Join gaps under"), selection: $merge, options: [(0.0, L10n.text("Off")), (2.0, "2m"), (5.0, "5m"), (15.0, "15m")])
    }
  }

  func setting<Value: Hashable>(_ label: String, selection: Binding<Value>, options: [(Value, String)]) -> some View {
    HStack(spacing: 8) {
      Text(label).font(.ui(12)).foregroundStyle(Theme.ink5).lineLimit(1).fixedSize()
      Picker(label, selection: selection) {
        ForEach(options, id: \.0) { value, name in Text(name).tag(value) }
      }
      .pickerStyle(.segmented).labelsHidden().fixedSize()
    }
  }
}

/// Captures no activity holds yet, as a list down the day: a row per stretch in one app or on one site (its time, icon,
/// window title and length), under the hour it began. Clicking a row shows the text that was on screen.
struct UnsortedTimeline: View {
  let model: AppModel
  let stretches: [CaptureStretch]
  /// The note on why the day is not sorted, and the day's apps and sites, above the list.
  var showsIntro: Bool
  @State private var inspected: Capture?

  var hours: [(hour: Double, stretches: [CaptureStretch])] {
    let grouped = Dictionary(grouping: stretches) { ($0.start / 3600).rounded(.down) * 3600 }
    return grouped.keys.sorted().map { ($0, grouped[$0]!) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if showsIntro {
        HStack(alignment: .firstTextBaseline) {
          VStack(alignment: .leading, spacing: 4) {
            Text(model.unsortedNote).font(.ui(13.5, .medium)).foregroundStyle(Theme.ink3)
            Text(model.sortingStatus).font(.ui(12.5)).foregroundStyle(Theme.ink5).fixedSize(horizontal: false, vertical: true)
          }
          Spacer(minLength: 16)
          Text(durationText(model.dayPlaces.reduce(0) { $0 + $1.minutes })).font(.mono(13)).foregroundStyle(Theme.ink4)
        }
        PlaceChips(model: model, places: Array(model.dayPlaces.prefix(10))).padding(.top, 14)
      } else {
        HStack(spacing: 8) {
          Text(L10n.text("Not sorted yet")).font(.ui(13, .medium)).foregroundStyle(Theme.ink3)
          Text(model.sortingStatus).font(.ui(12)).foregroundStyle(Theme.ink5).lineLimit(1)
        }
      }
      VStack(alignment: .leading, spacing: 14) {
        ForEach(hours, id: \.hour) { group in
          HStack(alignment: .top, spacing: 0) {
            Text(clockText(group.hour)).font(.mono(11)).foregroundStyle(Theme.ink6).frame(width: ParallelTimeline.gutter, alignment: .leading)
              .padding(.top, 11)
            VStack(spacing: 2) {
              ForEach(group.stretches) { stretch in
                StretchRow(model: model, stretch: stretch).onTapGesture { inspected = stretch.representative }
              }
            }
          }
          .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 0.5) }
        }
      }
      .padding(.top, 18)
    }
    .sheet(item: $inspected) { capture in OCRTextModal(database: model.database, capture: capture) }
  }
}

/// One stretch in one app or on one site.
struct StretchRow: View {
  let model: AppModel
  let stretch: CaptureStretch
  @State private var hovering = false

  var body: some View {
    let shots = stretch.captures.filter { !$0.isDuplicate }.count
    HStack(spacing: 12) {
      Text("\(clockText(stretch.start))–\(clockText(stretch.end))").font(.mono(11.5)).foregroundStyle(Theme.ink5).frame(width: 96, alignment: .leading)
      PlaceGlyph(model: model, bundleID: stretch.bundleID, host: stretch.host, size: 20)
      VStack(alignment: .leading, spacing: 2) {
        Text(stretch.title).font(.ui(13, .medium)).foregroundStyle(Theme.ink2).lineLimit(1)
        Text(
          ([stretch.appName] + [stretch.host.map(siteName)].compactMap { $0 } + [L10n.format(shots == 1 ? "%d screen" : "%d screens", shots)])
            .joined(separator: " · ")
        )
        .font(.ui(11.5)).foregroundStyle(Theme.ink5).lineLimit(1)
      }
      Spacer(minLength: 12)
      if let url = stretch.representative.flatMap(model.frameURL) {
        Screenshot(url: url, maxPixels: 200, cornerRadius: 5, crop: stretch.representative?.window).frame(width: 64, height: 40)
      }
      Text(stretch.minutes < 0.5 ? "<1m" : durationText(stretch.minutes)).font(.mono(12)).foregroundStyle(Theme.ink3).frame(width: 52, alignment: .trailing)
    }
    .padding(.horizontal, 10).padding(.vertical, 7)
    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hovering ? Theme.wash : .clear))
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
    .help(L10n.text("Show the screen's text"))
  }
}
