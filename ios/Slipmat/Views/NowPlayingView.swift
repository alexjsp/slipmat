import SlipmatCore
import SonosKit
import SwiftUI

struct NowPlayingView: View {
  @Environment(AppModel.self) private var model
  @State private var artwork: Artwork?
  /// Trails `artwork` past the placeholder, so the background keeps its colours while the next
  /// track's artwork loads instead of dipping to the default ones in between.
  @State private var backdropArtwork: Artwork?
  @State private var showQueue = false
  @State private var showLyrics = false
  @State private var showVolume = false
  @State private var showStartParty = false
  /// False for a moment after the screen comes into view. Whatever changed while it was hidden
  /// (a new track, its artwork) is then shown as it is, not faded in as if it just happened.
  @State private var settled = false
  @Environment(\.scenePhase) private var scenePhase
  /// Ties the volume bar to the panel so one morphs into the other.
  @Namespace private var volumeSpace

  var body: some View {
    let group = model.selectedGroup
    VStack(spacing: 0) {
        header(group)
        if let group {
          GeometryReader { geo in
            // One glass container, so the volume bar's capsule can morph into the panel's card.
            GlassEffectContainer(spacing: 0) {
            ScrollView {
              NowPlayingContent(
                group: group, artwork: artwork, height: geo.size.height, controlsHidden: showVolume,
                volumeSpace: volumeSpace, openVolume: { setVolumePanel(true) })
                .padding(.horizontal, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            // The artwork backdrop is the whole screen: a frosted edge under the header, or the
            // artwork shadow clipped at the scroll view top, would cut a line across it.
            .scrollEdgeEffectHidden(true, for: .all)
            .scrollClipDisabled()
            // The volume panel covers the player from the bottom up rather than joining the scroll,
            // so every room is on screen at once. A tap anywhere else closes it.
            .overlay(alignment: .bottom) {
              if showVolume {
                ZStack(alignment: .bottom) {
                  Color.clear
                    .contentShape(.rect)
                    .onTapGesture { setVolumePanel(false) }
                  VolumePanel(group: group, space: volumeSpace)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                }
              }
            }
            }
            .onChange(of: group.id) { showVolume = false }
          }
        } else {
          EmptyGroupView()
        }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      ArtworkBackdrop(artwork: backdropArtwork, animate: group?.transportState.isActive ?? false)
    }
    .environment(\.colorScheme, .dark)
    // The backdrop is always dark, so a light tab bar over it reads poorly.
    .toolbarColorScheme(.dark, for: .tabBar)
    .transaction { transaction in
      if !settled {
        transaction.animation = nil
        transaction.disablesAnimations = true
      }
    }
    .onAppear {
      // Before the first frame, so the old track's artwork never shows.
      if let url = group?.currentTrack?.artURL, let hit = ArtworkCache.shared.cachedOrOnDisk(url) {
        artwork = hit
      }
      backdropArtwork = artwork
      settle()
    }
    .onChange(of: artwork) { _, artwork in
      if artwork != nil || group?.currentTrack?.artURL == nil { backdropArtwork = artwork }
    }
    .onDisappear { settled = false }
    .onChange(of: scenePhase) { _, phase in
      if phase == .background { settled = false }
      if phase == .active, !settled { settle() }
    }
    .task(id: group?.currentTrack?.artURL) {
      guard let track = group?.currentTrack, let url = track.artURL else {
        withAnimation { artwork = nil }
        return
      }
      if let hit = ArtworkCache.shared.cachedOrOnDisk(url) {
        artwork = hit
        return
      }
      // The old track's artwork would look like the new one's; a placeholder while it loads.
      withAnimation(.easeOut(duration: 0.2)) { artwork = nil }
      let loaded = await ArtworkCache.shared.load(url, for: track)
      withAnimation(.easeInOut(duration: 0.4)) { artwork = loaded }
    }
    // Keep Up Next current while this screen is showing: a new group, track or source is when the
    // queue is most likely to have changed under us.
    .task(id: QueueRefreshKey(group: group)) { await model.refreshQueue() }
    .sheet(isPresented: $showLyrics) {
      LyricsSheet(artwork: artwork).preferredColorScheme(.dark)
    }
    .onChange(of: group?.hasSong) { _, hasSong in
      if hasSong != true { showLyrics = false }
    }
    .sheet(isPresented: $showStartParty) {
      if let group {
        StartPartySheet(group: group).preferredColorScheme(.dark)
      }
    }
    .sheet(isPresented: $showQueue) {
      if let group {
        QueueSheet(groupID: group.id, cached: model.cachedQueue(for: group.id))
          .preferredColorScheme(.dark)
      }
    }
  }

  private func settle() {
    settled = false
    Task {
      try? await Task.sleep(for: .milliseconds(600))
      settled = true
    }
  }

  private func setVolumePanel(_ open: Bool) {
    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { showVolume = open }
  }

  private func header(_ group: SonosKit.Group?) -> some View {
    HStack {
      Button {
        model.showRoomPicker = true
      } label: {
        HStack(spacing: 8) {
          Image(systemName: group.map { $0.memberZoneIDs.count > 1 ? "hifispeaker.2.fill" : "hifispeaker.fill" } ?? "hifispeaker")
          Text(group.map(model.name(of:)) ?? "Choose a room")
            .lineLimit(1)
          Image(systemName: "chevron.down").font(.caption.weight(.bold)).opacity(0.7)
        }
        .font(.headline)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
      }
      .buttonStyle(.plain)
      .glassEffect(.regular.interactive(), in: .capsule)
      .accessibilityIdentifier("roomButton")
      // Not while the app is still working out which group to show at launch.
      .opacity(group == nil && !model.choseDefaultGroup ? 0 : 1)
      Spacer()
      if model.party.party != nil {
        Button(action: model.openParty) {
          Image(systemName: "party.popper.fill").font(.headline).frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Party")
        .accessibilityHint("Shows the party queue")
      } else if let group, model.canStartParty(on: group) {
        Button {
          showStartParty = true
        } label: {
          Image(systemName: "party.popper").font(.headline).frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Start Party")
        .accessibilityHint("Lets guests vote on what plays next")
        .accessibilityIdentifier("startParty")
      }
      if let group, group.hasSong {
        Button {
          showLyrics = true
        } label: {
          Image(systemName: "quote.bubble").font(.headline).frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Lyrics")
      }
      if group?.playbackKind == .queue || group?.playbackKind == .idle {
        Button {
          showQueue = true
        } label: {
          Image(systemName: "list.bullet").font(.headline).frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Queue")
      }
    }
    .padding(.horizontal, 20)
    .padding(.top, 8)
    .padding(.bottom, 4)
  }
}

private struct NowPlayingContent: View {
  var group: SonosKit.Group
  var artwork: Artwork?
  /// The height of the screen it has to fit.
  var height: CGFloat
  /// The volume panel is covering the controls; keep their space but hide them.
  var controlsHidden: Bool
  var volumeSpace: Namespace.ID
  var openVolume: () -> Void

  private static let insets = (top: CGFloat(8), bottom: CGFloat(16))

  var body: some View {
    let duration = group.playbackKind == .queue ? group.currentTrack?.duration ?? 0 : 0
    let gap = NowPlayingLayout.Gap(min: 16, max: .infinity)
    // The scrubber's time labels already leave space under the bar, so a full gap after it would
    // look bigger than the rest.
    let gaps = duration > 0 ? [gap, gap, .init(min: 4, max: 10), gap] : [gap, gap, gap]
    NowPlayingLayout(height: height - Self.insets.top - Self.insets.bottom, gaps: gaps) {
      ArtworkHero(group: group, artwork: artwork)
      TrackTitle(group: group)
        .hiddenUnderPanel(controlsHidden)
      if duration > 0 {
        ProgressScrubber(group: group, duration: duration)
          .hiddenUnderPanel(controlsHidden)
      }
      // Its own glass container: the play button's glass then fades with the rest while the volume
      // panel is open, instead of being drawn by the outer container regardless.
      GlassEffectContainer {
        TransportControls(group: group)
      }
      .hiddenUnderPanel(controlsHidden)
      // Leaves the tree while the panel is open, which is what lets its glass morph into the
      // panel's; the frame keeps the layout from jumping.
      ZStack {
        if !controlsHidden {
          VolumeControl(group: group, space: volumeSpace, open: openVolume)
        }
      }
      .frame(height: 56)
    }
    .padding(.top, Self.insets.top)
    .padding(.bottom, Self.insets.bottom)
  }
}

/// Now Playing's column: square artwork first, then the controls. The controls take the height
/// they need, whatever the title's length or the text size, and the artwork takes what's left of
/// the screen (up to the full width), so everything fits on any phone. Height to spare goes
/// evenly into the gaps rather than pooling at the bottom. Only when even small artwork won't fit
/// does the column grow past `height`, and the scroll view it sits in takes over.
struct NowPlayingLayout: Layout {
  struct Gap {
    var min: CGFloat
    var max: CGFloat
  }

  var height: CGFloat
  /// Between each pair of subviews, in order.
  var gaps: [Gap]
  var minimumArtwork: CGFloat = 120

  private struct Plan {
    var side: CGFloat
    var heights: [CGFloat]
    var gaps: [CGFloat]
    var total: CGFloat { side + heights.dropFirst().reduce(0, +) + gaps.reduce(0, +) }
  }

  private func plan(width: CGFloat, subviews: Subviews) -> Plan {
    let heights = subviews.map { $0.sizeThatFits(.init(width: width, height: nil)).height }
    let gaps = subviews.indices.dropLast().map { $0 < self.gaps.count ? self.gaps[$0] : Gap(min: 16, max: .infinity) }
    let controls = heights.dropFirst().reduce(0, +)
    let side = max(minimumArtwork, min(width, height - controls - gaps.map(\.min).reduce(0, +)))
    // Share what's spare evenly, topping up the capped gaps first and handing their excess on.
    var spare = max(0, height - controls - side - gaps.map(\.min).reduce(0, +))
    var sizes = gaps.map(\.min)
    var open = Array(gaps.indices)
    while spare > 0.5, !open.isEmpty {
      let share = spare / CGFloat(open.count)
      for i in open {
        let add = min(share, gaps[i].max - sizes[i])
        sizes[i] += add
        spare -= add
      }
      open.removeAll { sizes[$0] >= gaps[$0].max }
    }
    return Plan(side: side, heights: heights, gaps: sizes)
  }

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let width = proposal.width ?? 360
    return CGSize(width: width, height: max(height, plan(width: width, subviews: subviews).total))
  }

  func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
    let plan = plan(width: bounds.width, subviews: subviews)
    var y = bounds.minY
    for (i, subview) in subviews.enumerated() {
      if i == 0 {
        subview.place(
          at: CGPoint(x: bounds.midX, y: y), anchor: .top,
          proposal: .init(width: plan.side, height: plan.side))
        y += plan.side
      } else {
        subview.place(
          at: CGPoint(x: bounds.minX, y: y), anchor: .topLeading,
          proposal: .init(width: bounds.width, height: plan.heights[i]))
        y += plan.heights[i]
      }
      if i < plan.gaps.count { y += plan.gaps[i] }
    }
  }
}

extension View {
  /// Keeps the view's space while the volume panel covers it.
  fileprivate func hiddenUnderPanel(_ hidden: Bool) -> some View {
    opacity(hidden ? 0 : 1).allowsHitTesting(!hidden)
  }
}

private struct ArtworkHero: View {
  var group: SonosKit.Group
  var artwork: Artwork?

  var body: some View {
    let playing = group.transportState.isActive
    Color.white.opacity(0.08)
      .aspectRatio(1, contentMode: .fit)
      .overlay {
        if let artwork {
          Image(uiImage: artwork.image).resizable().scaledToFill()
        } else {
          Image(systemName: placeholderSymbol)
            .font(.system(size: 72, weight: .light))
            .foregroundStyle(.white.opacity(0.6))
        }
      }
    .clipShape(.rect(cornerRadius: 24, style: .continuous))
    .shadow(color: .black.opacity(playing ? 0.45 : 0.25), radius: playing ? 30 : 14, y: playing ? 18 : 8)
    .scaleEffect(playing ? 1 : 0.84)
    .animation(.spring(response: 0.5, dampingFraction: 0.72), value: playing)
    .accessibilityHidden(true)
  }

  private var placeholderSymbol: String {
    switch group.playbackKind {
    case .tv: "tv"
    case .lineIn: "cable.connector"
    case .stream: "dot.radiowaves.left.and.right"
    case .idle: "hifispeaker"
    default: "music.note"
    }
  }
}

private struct TrackTitle: View {
  var group: SonosKit.Group

  var body: some View {
    VStack(spacing: 6) {
      // The star sits beside the title, with the same width kept clear on the other side so the
      // title stays centred.
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Color.clear.frame(width: 36, height: 1)
        Text(title)
          .font(.title2.weight(.bold))
          .lineLimit(2)
          .multilineTextAlignment(.center)
          .contentTransition(.opacity)
          .frame(maxWidth: .infinity)
        ZStack {
          if let song = group.currentTrack.flatMap({ SonosURIs.appleMusicSong(in: $0.uri) }) {
            FavoriteButton(song: song)
          }
        }
        .frame(width: 36)
      }
      if let subtitle {
        Text(subtitle)
          .font(.body)
          .foregroundStyle(.white.opacity(0.7))
          .lineLimit(1)
      }
    }
    .frame(maxWidth: .infinity)
    .animation(.easeInOut, value: title)
  }

  private var title: String {
    switch group.playbackKind {
    case .tv: return "TV"
    case .lineIn: return "Line-In"
    case .idle: return "Nothing playing"
    default: return group.currentTrack?.title ?? "Unknown"
    }
  }

  private var subtitle: String? {
    let track = group.currentTrack
    let parts = [track?.artist, track?.album].compactMap { $0 }.filter { !$0.isEmpty }
    if parts.isEmpty { return group.playbackKind == .idle ? "Pick a preset or search for music" : nil }
    return parts.joined(separator: " — ")
  }
}

private struct ProgressScrubber: View {
  @Environment(AppModel.self) private var model
  var group: SonosKit.Group
  var duration: TimeInterval
  @State private var dragValue: Double?

  var body: some View {
    // Six ticks a second keep the bar moving smoothly, lined up so one lands just after each
    // whole second of the track and the time changes on the beat rather than up to a tick late.
    TimelineView(.periodic(from: secondBoundary, by: 1.0 / 6)) { _ in
      // Not the timeline's date: when a poll redraws the view, that's the next tick, still to
      // come, and the time would change early.
      let position = dragValue ?? (group.position(at: .now) ?? 0)
      VStack(spacing: 6) {
        GlassSlider(
          value: Binding(
            get: { position / duration },
            set: { dragValue = $0 * duration }),
          height: 6, expandedHeight: 12,
          onEnded: {
            if let dragValue { model.seek(to: dragValue) }
            Task {
              try? await Task.sleep(for: .milliseconds(600))
              dragValue = nil
            }
          })
        HStack {
          Text(Self.format(position.rounded(.down)))
          Spacer()
          Text("-" + Self.format(max(0, duration.rounded() - position.rounded(.down))))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white.opacity(0.6))
      }
    }
  }

  /// A moment just after the position crossed a whole second.
  private var secondBoundary: Date {
    guard let position = group.position else { return .now }
    let fraction = position - position.rounded(.down)
    return group.positionUpdatedAt.addingTimeInterval(1 - fraction + 0.02)
  }

  static func format(_ seconds: TimeInterval) -> String {
    let s = Int(seconds.rounded())
    return s >= 3600
      ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
      : String(format: "%d:%02d", s / 60, s % 60)
  }
}

private struct TransportControls: View {
  @Environment(AppModel.self) private var model
  var group: SonosKit.Group

  var body: some View {
    let canSkip = group.playbackKind == .queue
    HStack {
      Button(action: model.toggleShuffle) {
        Image(systemName: "shuffle")
          .foregroundStyle(group.playMode.isShuffled ? .white : .white.opacity(0.45))
      }
      .disabled(!canSkip)
      .contextMenu { playModeMenu }
      .accessibilityLabel("Shuffle")
      Spacer()
      Button(action: model.previous) {
        Image(systemName: "backward.fill").font(.system(size: 30))
      }
      .disabled(!canSkip)
      .accessibilityLabel("Previous")
      Spacer()
      Button(action: model.togglePlayPause) {
        Image(systemName: group.transportState.isActive ? "pause.fill" : "play.fill")
          .font(.system(size: 40))
          .contentTransition(.symbolEffect(.replace))
          .frame(width: 84, height: 84)
      }
      .glassEffect(.regular.interactive(), in: .circle)
      .disabled(group.playbackKind == .idle && group.currentTrack == nil)
      .accessibilityLabel(group.transportState.isActive ? "Pause" : "Play")
      .accessibilityIdentifier("playPause")
      Spacer()
      Button(action: model.next) {
        Image(systemName: "forward.fill").font(.system(size: 30))
      }
      .disabled(!canSkip)
      .accessibilityLabel("Next")
      Spacer()
      Button(action: model.cycleRepeat) {
        Image(systemName: group.playMode.repeatMode == .one ? "repeat.1" : "repeat")
          .foregroundStyle(group.playMode.repeatMode == .off ? .white.opacity(0.45) : .white)
      }
      .disabled(!canSkip)
      .contextMenu { playModeMenu }
      .accessibilityLabel("Repeat")
    }
    .font(.title3.weight(.semibold))
    .buttonStyle(.plain)
    .foregroundStyle(.white)
    .padding(.horizontal, 4)
  }

  /// Held shuffle or repeat: every play mode, including crossfade, which has no button of its own.
  @ViewBuilder private var playModeMenu: some View {
    Toggle(
      "Shuffle", systemImage: "shuffle",
      isOn: Binding(get: { group.playMode.isShuffled }, set: { _ in model.toggleShuffle() }))
    Picker(
      "Repeat", systemImage: "repeat",
      selection: Binding(get: { group.playMode.repeatMode }, set: { model.setRepeat($0) })
    ) {
      Text("Off").tag(RepeatMode.off)
      Text("All").tag(RepeatMode.all)
      Text("One").tag(RepeatMode.one)
    }
    .pickerStyle(.menu)
    Toggle(
      "Crossfade", systemImage: "arrow.triangle.merge",
      isOn: Binding(get: { group.crossfade }, set: { _ in model.toggleCrossfade() }))
  }
}

/// The group volume at a glance. It doesn't change anything itself: tapping it opens the volume
/// panel, so a stray touch can't blast the room.
/// The group's volume as a bar, which opens `VolumePanel` (sharing its glass) when tapped.
struct VolumeControl: View {
  var group: SonosKit.Group
  var space: Namespace.ID
  var open: () -> Void

  var body: some View {
    Button(action: open) {
      HStack(spacing: 14) {
        Image(systemName: group.muted ? "speaker.slash.fill" : "speaker.fill")
          .frame(width: 24)
        GeometryReader { geo in
          ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.18))
            Capsule().fill(.white.opacity(group.muted ? 0.4 : 1))
              .frame(width: max(10, geo.size.width * Double(group.volume) / 100))
          }
          .frame(height: 10)
          .frame(maxHeight: .infinity)
        }
        .frame(height: 28)
        .matchedGeometryEffect(id: "volumeBar", in: space)
        Text("\(group.volume)")
          .font(.callout.monospacedDigit().weight(.medium))
          .frame(width: 30, alignment: .trailing)
          .foregroundStyle(.white.opacity(0.8))
      }
      .foregroundStyle(.white)
      .padding(.horizontal, 18)
      .padding(.vertical, 14)
      .contentShape(.capsule)
    }
    .buttonStyle(.plain)
    .glassEffect(.regular.interactive(), in: .capsule)
    .glassEffectID("volume", in: space)
    .accessibilityLabel("Volume \(group.volume)\(group.muted ? ", muted" : "")")
    .accessibilityHint("Opens volume controls for each room")
  }
}

/// A fat, finger-friendly slider that grows while dragged.
struct GlassSlider: View {
  @Binding var value: Double
  var height: CGFloat
  var expandedHeight: CGFloat
  var tint: Color = .white
  var onEnded: () -> Void = {}
  @State private var active = false

  var body: some View {
    GeometryReader { geo in
      let h = active ? expandedHeight : height
      ZStack(alignment: .leading) {
        Capsule().fill(.white.opacity(0.18))
        Capsule().fill(tint)
          .frame(width: max(h, geo.size.width * min(1, max(0, value))))
      }
      .frame(height: h)
      .frame(maxHeight: .infinity)
      .contentShape(.rect)
      .gesture(
        DragGesture(minimumDistance: 0)
          .onChanged { drag in
            if !active { withAnimation(.spring(response: 0.25)) { active = true } }
            value = min(1, max(0, drag.location.x / geo.size.width))
          }
          .onEnded { _ in
            withAnimation(.spring(response: 0.3)) { active = false }
            onEnded()
          }
      )
    }
    .frame(height: max(expandedHeight, 28))
    // Only while dragging: the value also moves as a song plays, and that shouldn't buzz.
    .sensoryFeedback(.selection, trigger: Int(value * 20)) { _, _ in active }
  }
}

private struct EmptyGroupView: View {
  @Environment(AppModel.self) private var model
  @State private var showSearching = false

  var body: some View {
    VStack(spacing: 18) {
      Spacer()
      if !model.snapshot.ready || !model.choseDefaultGroup {
        // Usually only a moment, so nothing at all at first: a spinner that flashes up and away
        // looks worse than a beat of plain background.
        if showSearching {
          ProgressView().controlSize(.large).tint(.white)
          Text("Looking for speakers…").font(.headline)
          Text("Make sure you're on the same Wi-Fi as your Sonos system.")
            .font(.subheadline).foregroundStyle(.white.opacity(0.7))
            .multilineTextAlignment(.center)
        }
      } else {
        Image(systemName: "hifispeaker.2").font(.system(size: 56, weight: .light))
        Text("Nothing selected").font(.title2.bold())
        Button("Choose a room") { model.showRoomPicker = true }
          .buttonStyle(.glassProminent)
          .controlSize(.large)
      }
      Spacer()
    }
    .foregroundStyle(.white)
    .padding(.horizontal, 24)
    .padding(.bottom, 24)
    .animation(.easeOut(duration: 0.3), value: showSearching)
    .task {
      try? await Task.sleep(for: .seconds(1.5))
      showSearching = true
    }
  }
}

private struct QueueRefreshKey: Hashable {
  var groupID: String?
  var trackURI: String?
  var trackNumber: Int?
  var kind: PlaybackKind?

  init(group: SonosKit.Group?) {
    groupID = group?.id
    trackURI = group?.currentTrack?.uri
    trackNumber = group?.queueTrackNumber
    kind = group?.playbackKind
  }
}

extension SonosKit.Group {
  /// A track with a title and artist: something lyrics can be looked up for.
  var hasSong: Bool {
    playbackKind != .tv && playbackKind != .lineIn && currentTrack?.title != nil
      && currentTrack?.artist != nil
  }
}

/// A star for the Apple Music song playing: fills when it's a favourite in the user's library.
private struct FavoriteButton: View {
  @Environment(AppModel.self) private var model
  var song: AppleMusicSongID
  @State private var favorite: Bool?
  @State private var saving = false

  var body: some View {
    Button(action: toggle) {
      Image(systemName: favorite == true ? "star.fill" : "star")
        .font(.title3.weight(.semibold))
        .foregroundStyle(.white.opacity(favorite == true ? 1 : 0.6))
        .contentTransition(.symbolEffect(.replace))
        .frame(width: 36, height: 36)
        .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .disabled(saving)
    .accessibilityLabel(favorite == true ? "Remove from Favourites" : "Favourite")
    .task(id: song) {
      favorite = nil
      favorite = try? await AppleMusicFavorites.isFavorite(song)
    }
  }

  private func toggle() {
    let target = !(favorite ?? false)
    let before = favorite
    favorite = target
    saving = true
    Haptics.tap()
    Task {
      do { try await AppleMusicFavorites.setFavorite(target, song) } catch {
        favorite = before
        model.show(error)
      }
      saving = false
    }
  }
}
