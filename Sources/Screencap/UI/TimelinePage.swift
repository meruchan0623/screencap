import ScreencapCore
import SwiftUI

/// The day as horizontal thread swimlanes, on a page of its own: zoom, row count and merge threshold sit at the top
/// (remembered across sessions), the timeline fills the viewport with a top minimap and pinned axes, and today's
/// unsorted tail sits below as a compact collapsible horizontal strip.
struct TimelinePage: View {
  @Bindable var model: AppModel
  @AppStorage("timeline.zoom") private var zoom = 2.2
  @AppStorage("timeline.rows") private var rows = 0
  @AppStorage("timeline.merge") private var merge = 5.0
  @AppStorage("timeline.grouping") private var groupingRaw = TimelineGrouping.threads.rawValue
  @State private var jumpToLatestToken = 0

  private var grouping: TimelineGrouping {
    TimelineGrouping(rawValue: groupingRaw) ?? .threads
  }

  private var groupingBinding: Binding<TimelineGrouping> {
    Binding(
      get: { grouping },
      set: { groupingRaw = $0.rawValue }
    )
  }

  var options: TimelineOptions {
    TimelineOptions(zoom: zoom, rows: rows, mergeMinutes: merge, grouping: grouping)
  }

  var body: some View {
    if model.timeline.items.isEmpty {
      ScrollView {
        VStack(alignment: .leading, spacing: 0) {
          if model.unsortedStretches.isEmpty {
            EmptyDayNote(model: model).padding(.top, 28)
          } else {
            UnsortedTimeline(model: model, stretches: model.unsortedStretches, showsIntro: true).padding(.top, 22)
          }
        }
        .padding(.horizontal, 24).padding(.bottom, 36)
      }
      .scrollContentBackground(.hidden)
    } else {
      VStack(alignment: .leading, spacing: 10) {
        controls
        ParallelTimeline(model: model, options: options, jumpToLatestToken: jumpToLatestToken)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        if !pendingTail.isEmpty {
          PendingTailBar(model: model, stretches: pendingTail)
        }
      }
      .padding(.horizontal, 24)
      .padding(.top, 16)
      .padding(.bottom, 18)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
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
    HStack(spacing: 10) {
      Text(durationText(model.timeline.activeMinutes))
        .font(.mono(13))
        .foregroundStyle(Theme.ink4)
        .fixedSize()
      Spacer(minLength: 8)
      Picker(L10n.text("Group by"), selection: groupingBinding) {
        Text(L10n.text("Threads")).tag(TimelineGrouping.threads)
        Text(L10n.text("Apps")).tag(TimelineGrouping.apps)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .fixedSize()
      HStack(spacing: 6) {
        Text(L10n.text("Zoom"))
          .font(.ui(12))
          .foregroundStyle(Theme.ink5)
          .lineLimit(1)
          .fixedSize()
        Picker(L10n.text("Zoom"), selection: $zoom) {
          Text(L10n.text("Day")).tag(1.2)
          Text(L10n.text("Hours")).tag(2.2)
          Text(L10n.text("Minutes")).tag(4.0)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
      }
      Menu {
        ForEach([4, 6, 8, 0], id: \.self) { count in
          Button {
            rows = count
          } label: {
            HStack {
              Text(count == 0 ? L10n.text("All") : "\(count)")
              if rows == count { Image(systemName: "checkmark") }
            }
          }
        }
      } label: {
        HStack(spacing: 5) {
          Text(L10n.text("Rows"))
            .foregroundStyle(Theme.ink5)
          Text(rows == 0 ? L10n.text("All") : "\(rows)")
            .foregroundStyle(Theme.ink2)
        }
      }
      .menuStyle(.button)
      .buttonStyle(OutlinePillStyle())
      .fixedSize()

      Menu {
        ForEach([(0.0, L10n.text("Off")), (2.0, "2m"), (5.0, "5m"), (15.0, "15m")], id: \.0) { value, label in
          Button {
            merge = value
          } label: {
            HStack {
              Text(label)
              if merge == value { Image(systemName: "checkmark") }
            }
          }
        }
      } label: {
        HStack(spacing: 5) {
          Text(L10n.text("Merge"))
            .foregroundStyle(Theme.ink5)
          Text(mergeLabel(merge))
            .foregroundStyle(Theme.ink2)
        }
      }
      .menuStyle(.button)
      .buttonStyle(OutlinePillStyle())
      .fixedSize()
      .help(L10n.text("Join gaps under"))

      if model.isToday {
        Button {
          jumpToLatestToken += 1
        } label: {
          HStack(spacing: 4) {
            Image(systemName: "arrow.right.to.line")
              .font(.system(size: 10.5, weight: .semibold))
            Text(L10n.text("Now"))
          }
        }
        .buttonStyle(PillStyle(height: 28))
        .fixedSize()
        .help(L10n.text("Jump to latest"))
      }
    }
  }

  private func mergeLabel(_ minutes: Double) -> String {
    minutes <= 0 ? L10n.text("Off") : "\(Int(minutes))m"
  }
}

/// Compact collapsible horizontal strip for today's captures that have not been sorted into activities yet.
private struct PendingTailBar: View {
  let model: AppModel
  let stretches: [CaptureStretch]
  @AppStorage("timeline.pendingExpanded") private var expanded = true
  @State private var inspected: Capture?

  private var totalMinutes: Double {
    stretches.reduce(0) { $0 + $1.minutes }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Button {
        withAnimation(Theme.easeOut) { expanded.toggle() }
      } label: {
        HStack(spacing: 8) {
          Image(systemName: expanded ? "chevron.down" : "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.ink5)
            .frame(width: 12)
          Text(L10n.text("Not sorted yet"))
            .font(.ui(12.5, .medium))
            .foregroundStyle(Theme.ink2)
          Text("\(stretches.count)")
            .font(.mono(10.5, .medium))
            .foregroundStyle(Theme.ink4)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(Capsule().fill(Theme.wash))
          Text(model.sortingStatus)
            .font(.ui(11.5))
            .foregroundStyle(Theme.ink5)
            .lineLimit(1)
            .truncationMode(.tail)
          Spacer(minLength: 8)
          Text(totalMinutes < 0.5 ? "<1m" : durationText(totalMinutes))
            .font(.mono(11.5))
            .foregroundStyle(Theme.ink4)
        }
        .contentShape(Rectangle())
      }
      .buttonStyle(.plain)

      if expanded {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            ForEach(stretches) { stretch in
              PendingStretchCard(model: model, stretch: stretch)
                .onTapGesture { inspected = stretch.representative }
            }
          }
          .padding(.vertical, 1)
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.wash.opacity(0.6)))
    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline))
    .sheet(item: $inspected) { capture in OCRTextModal(database: model.database, capture: capture) }
  }
}

private struct PendingStretchCard: View {
  let model: AppModel
  let stretch: CaptureStretch
  @State private var hovering = false

  var body: some View {
    HStack(spacing: 9) {
      PlaceGlyph(model: model, bundleID: stretch.bundleID, host: stretch.host, size: 18)
      VStack(alignment: .leading, spacing: 2) {
        Text(stretch.title)
          .font(.ui(12, .medium))
          .foregroundStyle(Theme.ink2)
          .lineLimit(1)
        HStack(spacing: 6) {
          Text("\(clockText(stretch.start))–\(clockText(stretch.end))")
            .font(.mono(10.5))
            .foregroundStyle(Theme.ink5)
          Text("·")
            .font(.ui(10.5))
            .foregroundStyle(Theme.ink6)
          Text(stretch.minutes < 0.5 ? "<1m" : durationText(stretch.minutes))
            .font(.mono(10.5))
            .foregroundStyle(Theme.ink4)
        }
        .lineLimit(1)
      }
    }
    .padding(.horizontal, 10)
    .padding(.vertical, 7)
    .frame(width: 212, alignment: .leading)
    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(hovering ? Theme.washHover : Theme.page))
    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.hairline))
    .contentShape(Rectangle())
    .onHover { hovering = $0 }
    .animation(Theme.hover, value: hovering)
    .help(L10n.text("Show the screen's text"))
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
