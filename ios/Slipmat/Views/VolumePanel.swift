import SonosKit
import SwiftUI

/// Per-room and group volume, modelled on Sonos's own: one row is live at a time, with − and +
/// and a draggable thumb. Touching any other row only makes it the live one, so nothing changes
/// volume by accident.
struct VolumePanel: View {
  @Environment(AppModel.self) private var model
  var group: SonosKit.Group
  var space: Namespace.ID

  private enum Row: Hashable { case group, zone(String) }
  @State private var live: Row = .group
  /// Drives the rows' staggered entrance once the glass has started to grow.
  @State private var revealed = false

  var body: some View {
    // Everything on screen at once; only a house too big for the screen scrolls inside the panel.
    ViewThatFits(in: .vertical) {
      rows
      ScrollView { rows }.scrollIndicators(.hidden)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 10)
    .foregroundStyle(.white)
    .glassEffect(.regular, in: .rect(cornerRadius: 24))
    .glassEffectID("volume", in: space)
    .onAppear { revealed = true }
    // Swallow taps on the panel's padding so they don't close it.
    .contentShape(.rect)
    .onTapGesture {}
  }

  private var rows: some View {
    let zones = model.zones(in: group)
    return VStack(alignment: .leading, spacing: 0) {
      if zones.count > 1 {
        ForEach(Array(zones.enumerated()), id: \.element.id) { index, zone in
          VolumeRow(
            title: zone.name, volume: zone.volume, muted: zone.muted,
            isLive: live == .zone(zone.id),
            makeLive: { withAnimation(.snappy) { live = .zone(zone.id) } },
            toggleMute: { model.toggleMute(zone) },
            setVolume: { model.setZoneVolume(zone, $0) })
          .modifier(Reveal(shown: revealed, order: zones.count - index))
        }
        Divider().overlay(.white.opacity(0.15)).padding(.vertical, 4)
        VolumeRow(
          title: "Group", volume: group.volume, muted: group.muted,
          isLive: live == .group,
          makeLive: { withAnimation(.snappy) { live = .group } },
          toggleMute: { model.toggleGroupMute(group) },
          setVolume: { model.setGroupVolume($0, in: group) },
          barSpace: space)
      } else {
        // One room: its volume is the group's, and it's always the live row.
        VolumeRow(
          title: zones.first?.name ?? "Volume", volume: group.volume, muted: group.muted,
          isLive: true, makeLive: {}, toggleMute: { model.toggleGroupMute(group) },
          setVolume: { model.setGroupVolume($0, in: group) }, barSpace: space)
      }
    }
  }
}

private struct VolumeRow: View {
  var title: String
  var volume: Int
  var muted: Bool
  var isLive: Bool
  var makeLive: () -> Void
  var toggleMute: () -> Void
  var setVolume: (Int) -> Void
  /// Set on the row the Now Playing volume bar flies into.
  var barSpace: Namespace.ID?

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.subheadline.weight(.medium))
      VolumeLine(
        name: title, volume: volume, muted: muted, isLive: isLive, makeLive: makeLive,
        toggleMute: toggleMute, setVolume: setVolume, barSpace: barSpace)
    }
    .padding(.vertical, 6)
    .contentShape(.rect)
    .onTapGesture { if !isLive { makeLive() } }
  }
}

/// One careful volume control. Live, it has − and + and a thumb that drags relative to where it
/// was; otherwise it's a thin bar with a mute button. Touching it never sets a level: a tap on a
/// bar that isn't live only makes it live, and a live bar only moves when dragged.
struct VolumeLine: View {
  var name: String
  var volume: Int
  var muted: Bool
  var isLive: Bool
  var makeLive: () -> Void
  var toggleMute: () -> Void
  var setVolume: (Int) -> Void
  var barSpace: Namespace.ID? = nil

  /// What the line shows while the user is changing it, ahead of the speaker catching up.
  @State private var pending: Int?
  @State private var dragStart: Int?
  @State private var settle: Task<Void, Never>?

  var body: some View {
    let shown = pending ?? volume
    HStack(spacing: 12) {
      if isLive {
        stepButton("minus", label: "\(name) volume down") { change(to: shown - 1) }
      } else {
        Button(action: toggleMute) {
          Image(systemName: muted ? "speaker.slash.fill" : "speaker.fill")
            .font(.footnote)
            .frame(width: 32, height: 32)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(muted ? "Unmute \(name)" : "Mute \(name)")
      }
      if let barSpace {
        track(shown).matchedGeometryEffect(id: "volumeBar", in: barSpace)
      } else {
        track(shown)
      }
      Text("\(shown)")
        .font(.footnote.monospacedDigit())
        .foregroundStyle(.white.opacity(muted ? 0.4 : 0.7))
        .frame(width: 26, alignment: .trailing)
      if isLive {
        stepButton("plus", label: "\(name) volume up") { change(to: shown + 1) }
      }
    }
    .contentShape(.rect)
    .onTapGesture { if !isLive { makeLive() } }
    .sensoryFeedback(.selection, trigger: shown) { _, _ in isLive }
    .accessibilityElement(children: .contain)
    .accessibilityAdjustableAction { direction in
      change(to: shown + (direction == .increment ? 1 : -1))
    }
  }
  private func track(_ shown: Int) -> some View {
    GeometryReader { geo in
      let fraction = CGFloat(shown) / 100
      let height: CGFloat = isLive ? 14 : 6
      let thumbWidth: CGFloat = 40
      ZStack(alignment: .leading) {
        Capsule().fill(.white.opacity(0.18)).frame(height: height)
        Capsule().fill(.white.opacity(muted ? 0.35 : (isLive ? 0.9 : 0.8)))
          .frame(width: max(height, geo.size.width * fraction), height: height)
        if isLive {
          Capsule().fill(.white)
            .frame(width: thumbWidth, height: 26)
            .shadow(color: .black.opacity(0.25), radius: 4, y: 1)
            .offset(x: min(geo.size.width - thumbWidth, max(0, geo.size.width * fraction - thumbWidth / 2)))
        }
      }
      .frame(maxHeight: .infinity)
      .contentShape(.rect)
      // Relative drag on the live row only: the thumb follows the finger from wherever it was, so
      // putting a finger down never jumps the volume.
      .gesture(
        DragGesture(minimumDistance: 3)
          .onChanged { drag in
            guard isLive else { return }
            let start = dragStart ?? shown
            dragStart = start
            change(to: start + Int((drag.translation.width / geo.size.width * 100).rounded()))
          }
          .onEnded { _ in dragStart = nil },
        including: isLive ? .all : .subviews)
    }
    .frame(height: 30)
  }

  private func stepButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol)
        .font(.body.weight(.semibold))
        .frame(width: 32, height: 32)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .buttonRepeatBehavior(.enabled)
    .accessibilityLabel(label)
  }

  private func change(to value: Int) {
    let clamped = min(100, max(0, value))
    guard clamped != (pending ?? volume) else { return }
    pending = clamped
    setVolume(clamped)
    // Hand the display back to the speaker's reported volume once the user stops.
    settle?.cancel()
    settle = Task {
      try? await Task.sleep(for: .seconds(1.2))
      guard !Task.isCancelled else { return }
      pending = nil
    }
  }
}

/// Rooms rise into place one after another, bottom first, as the panel grows up from the bar.
private struct Reveal: ViewModifier {
  var shown: Bool
  var order: Int

  func body(content: Content) -> some View {
    content
      .opacity(shown ? 1 : 0)
      .offset(y: shown ? 0 : 14)
      .animation(.spring(response: 0.3, dampingFraction: 0.88).delay(0.03 + Double(order) * 0.02), value: shown)
  }
}
