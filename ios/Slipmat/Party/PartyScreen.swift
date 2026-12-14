import SlipmatCore
import SonosKit
import SwiftUI

/// Now Playing built around the queue: what played, what's on, and what's coming, in the order
/// the votes put it. Tapping a song coming up votes for it. The host also gets the transport, the
/// volume, a press-and-hold to remove, an invite and End Party. A party opened from a link shows
/// while it joins, and says so when it's over, until the guest leaves it.
struct PartyScreen: View {
  @Environment(AppModel.self) private var model
  @State private var artwork: Artwork?
  @State private var showSearch = false
  @State private var showInvite = false
  @State private var confirmEnd = false
  @State private var confirmLeave = false
  @State private var showVolume = false
  /// Ties the host's volume bar to the panel, so one grows into the other.
  @Namespace private var volumeSpace

  var body: some View {
    let session = model.party
    ZStack {
      if let ended = session.ended {
        PartyEndedView(message: ended, done: leave).transition(.opacity)
      } else if let party = session.party {
        VStack(spacing: 0) {
          PartyHeader(
            party: party, isHost: session.isHost, isLinked: session.link != nil,
            invite: { showInvite = true }, end: { confirmEnd = true }, leave: { confirmLeave = true }
          )
          // On the header, so the confirmation points at the menu it came from.
          .confirmationDialog("End the party?", isPresented: $confirmEnd, titleVisibility: .visible) {
            Button("End Party", role: .destructive) { end() }
          } message: {
            Text("Guests won't be able to vote or add songs any more. The music keeps playing.")
          }
          .confirmationDialog("Leave the party?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave Party", role: .destructive, action: leave)
          } message: {
            Text("To come back, open the invite link again.")
          }
          if let problem = session.linkProblem {
            Label(problem, systemImage: "wifi.exclamationmark")
              .font(.footnote.weight(.semibold))
              .foregroundStyle(.white.opacity(0.8))
              .padding(.horizontal, 20)
              .padding(.bottom, 6)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
          PartyQueue(party: party)
            // With the volume panel up, a tap anywhere else puts it away.
            .overlay {
              if showVolume {
                Color.clear.contentShape(.rect).onTapGesture { setVolumePanel(false) }
              }
            }
        }
        .safeAreaInset(edge: .bottom) {
          if session.isHost, let group = model.partyGroup {
            hostControls(group, canAdd: party.canAdd)
          } else if party.canAdd {
            addButton
              .frame(maxWidth: .infinity, alignment: .trailing)
              .padding(.horizontal, 16)
              .padding(.bottom, 12)
          }
        }
        .sheet(isPresented: $showSearch) {
          PartySearchSheet().preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showInvite) {
          PartyInviteSheet(partyName: party.presetName).preferredColorScheme(.dark)
        }
      } else if session.link != nil {
        PartyJoiningView(problem: session.linkProblem, leave: leave).transition(.opacity)
      }
    }
    .animation(.easeInOut(duration: 0.3), value: session.ended)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      ArtworkBackdrop(artwork: artwork, animate: session.party?.isPlaying ?? false)
    }
    .environment(\.colorScheme, .dark)
    .toolbarColorScheme(.dark, for: .tabBar)
    .task(id: session.party?.current.flatMap(session.artURL)) {
      guard let url = session.party?.current.flatMap(session.artURL) else {
        withAnimation { artwork = nil }
        return
      }
      if let hit = ArtworkCache.shared.cachedOrOnDisk(url) {
        artwork = hit
        return
      }
      // Keep the old colours while the next artwork loads rather than flashing the defaults.
      let loaded = await ArtworkCache.shared.load(url)
      withAnimation(.easeInOut(duration: 0.4)) { artwork = loaded }
    }
  }

  private func leave() {
    withAnimation { model.leavePartyLink() }
  }

  /// The host gets the party's volume, the same bar and panel as Now Playing's, beside a plus
  /// for adding a song.
  private func hostControls(_ group: SonosKit.Group, canAdd: Bool) -> some View {
    GlassEffectContainer(spacing: 12) {
      if showVolume {
        VolumePanel(group: group, space: volumeSpace)
      } else {
        HStack(spacing: 12) {
          VolumeControl(group: group, space: volumeSpace) { setVolumePanel(true) }
          if canAdd { addButton }
        }
      }
    }
    .padding(.horizontal, 16)
    .padding(.bottom, 12)
    .onChange(of: group.id) { showVolume = false }
  }

  /// A round + at the bottom right, beside the host's volume or on its own for a guest.
  private var addButton: some View {
    Button {
      showSearch = true
    } label: {
      Image(systemName: "plus")
        .font(.title3.weight(.semibold))
        .frame(width: 56, height: 56)
        .contentShape(.circle)
    }
    .buttonStyle(.plain)
    .foregroundStyle(.white)
    .glassEffect(.regular.tint(.red).interactive(), in: .circle)
    .accessibilityLabel("Add a Song")
    .accessibilityIdentifier("partyAddSong")
  }

  private func setVolumePanel(_ open: Bool) {
    withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) { showVolume = open }
  }

  private func end() {
    Task {
      do {
        try await model.party.end()
        Haptics.success()
      } catch {
        model.show(error)
      }
    }
  }
}

private struct PartyHeader: View {
  @Environment(AppModel.self) private var model
  var party: PartyView
  var isHost: Bool
  /// Opened from a link: closing it leaves the party.
  var isLinked: Bool
  var invite: () -> Void
  var end: () -> Void
  var leave: () -> Void

  var body: some View {
    HStack(alignment: .center, spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        Label("Party", systemImage: "party.popper.fill")
          .font(.caption.weight(.bold))
          .textCase(.uppercase)
          .foregroundStyle(.white.opacity(0.7))
        Text(party.presetName)
          .font(.title2.weight(.bold))
          .lineLimit(1)
        Text(party.groupName)
          .font(.subheadline)
          .foregroundStyle(.white.opacity(0.7))
          .lineLimit(1)
      }
      Spacer()
      GlassEffectContainer(spacing: 10) {
        HStack(spacing: 10) {
          if isHost {
            Button(action: invite) {
              Image(systemName: "qrcode").font(.headline).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Invite guests")
            .accessibilityIdentifier("partyInvite")
            Menu {
              Button("End Party", systemImage: "stop.circle", role: .destructive, action: end)
            } label: {
              Image(systemName: "ellipsis").font(.headline).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("More")
          }
          if isLinked {
            Button(action: leave) {
              Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Leave party")
            .accessibilityIdentifier("partyLeave")
          } else {
            Button {
              withAnimation { model.closeParty() }
            } label: {
              Image(systemName: "chevron.down").font(.headline).frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Close party")
            .accessibilityHint("Back to the player")
          }
        }
      }
    }
    .foregroundStyle(.white)
    .padding(.horizontal, 20)
    .padding(.top, 8)
    .padding(.bottom, 8)
  }
}

/// Lands a scroll on `offset` when it was going to stop within `distance` of it anyway.
private struct SnapNear: ScrollTargetBehavior {
  var offset: CGFloat?
  var distance: CGFloat

  func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
    guard let offset, abs(target.rect.minY - offset) < distance else { return }
    target.rect.origin.y = offset
  }
}

/// Played tracks, then the current one, then what's coming. It opens on the current track, so
/// what already played is only there for someone who scrolls up.
private struct PartyQueue: View {
  @Environment(AppModel.self) private var model
  var party: PartyView

  private static let currentID = "party-current"
  private static let contentSpace = "party-content"
  /// How near its natural spot the current song can come to rest and still be pulled the rest
  /// of the way: a little under one played row, so scrolling up to read them still works.
  private static let snapDistance: CGFloat = 56

  /// Where the current card starts in the list's content, and the scroll view's insets and
  /// sizes. Read from the layout as it changes, so a new song (which moves the last one up into
  /// Played, and the current card down a row) moves the spot with it.
  @State private var cardTop: CGFloat?
  @State private var scroll: ScrollGeometry?
  /// True while the list moves itself to the current song. Snapping waits, because the layout
  /// reports where a new song's card went only after the move has begun.
  @State private var settling = false

  /// How far the list is scrolled with the current song at the top: its natural spot.
  private var naturalOffset: CGFloat? {
    guard let cardTop, let scroll else { return nil }
    let lowest = -scroll.contentInsets.top
    let highest = max(
      lowest, scroll.contentSize.height - scroll.containerSize.height + scroll.contentInsets.bottom)
    return min(highest, max(lowest, cardTop - scroll.contentInsets.top))
  }

  var body: some View {
    let session = model.party
    ScrollViewReader { proxy in
      // A scroll view rather than a List, which ignores scroll target behaviours.
      ScrollView {
        LazyVStack(spacing: 0) {
        ForEach(party.played) { track in
          PlayedRow(track: track, artURL: session.artURL(track))
            .partyRow(inset: PartyRowInset.value)
        }
        CurrentCard(party: party, isHost: session.isHost)
          .partyRow(vertical: 10)
          .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.contentSpace)).minY } action: {
            cardTop = $0
          }
          .id(Self.currentID)
        if party.upcoming.isEmpty {
          Text(
            party.canAdd
              ? "Nothing's coming up yet. Add a song to get it going."
              : "Nothing's coming up yet."
          )
          .font(.subheadline)
          .foregroundStyle(.white.opacity(0.6))
          .frame(maxWidth: .infinity)
          .padding(.vertical, 24)
          .partyRow()
        } else {
          Text("Up Next")
            .font(.footnote.weight(.semibold))
            .textCase(.uppercase)
            .foregroundStyle(.white.opacity(0.6))
            .padding(.top, 6)
            .partyRow()
          ForEach(party.upcoming) { track in
            UpcomingRow(
              track: track, artURL: session.artURL(track),
              busy: session.voting.contains(track.id)
            ) { vote(track) }
            .partyRow(inset: PartyRowInset.value)
            .contextMenu {
              if session.isHost {
                Button("Remove", systemImage: "trash", role: .destructive) { remove(track) }
              }
            }
          }
        }
        // Room to scroll the last song clear of the Add button.
        Color.clear.frame(height: 24).partyRow()
        }
        .coordinateSpace(.named(Self.contentSpace))
      }
      .scrollEdgeEffectHidden(true, for: .top)
      .animation(.spring(response: 0.45, dampingFraction: 0.82), value: party.upcoming.map(\.id))
      .animation(.spring(response: 0.45, dampingFraction: 0.82), value: party.played.map(\.id))
      .onScrollGeometryChange(for: ScrollGeometry.self) { $0 } action: { _, new in
        scroll = new
      }
      // A drag that would come to rest just short of (or just past) the opening position looks
      // like a near miss, so it's steered there as it lets go and lands in one movement. Further
      // away, the person meant to be where they're going.
      .scrollTargetBehavior(SnapNear(offset: settling ? nil : naturalOffset, distance: Self.snapDistance))
      .onAppear { settle(proxy, animated: false) }
      // A new song moves the last one up into Played; keep the current one at the top.
      .onChange(of: party.current?.id) { settle(proxy, animated: true) }
      .onChange(of: party.id) { settle(proxy, animated: false) }
    }
  }

  /// Put the current song at the top.
  private func settle(_ proxy: ScrollViewProxy, animated: Bool) {
    settling = true
    Task {
      // After the layout has made room for the new song.
      await Task.yield()
      if animated {
        withAnimation(.snappy) { proxy.scrollTo(Self.currentID, anchor: .top) }
      } else {
        proxy.scrollTo(Self.currentID, anchor: .top)
      }
      try? await Task.sleep(for: .milliseconds(600))
      settling = false
    }
  }

  private func vote(_ track: PartyTrack) {
    Haptics.tap()
    Task {
      do {
        try await model.party.toggleVote(track.id)
      } catch {
        // A party that just ended says so on its own screen.
        if model.party.ended == nil { model.show(error) }
      }
    }
  }

  private func remove(_ track: PartyTrack) {
    Task {
      do {
        try await model.party.remove(track.id)
        Haptics.success()
      } catch {
        model.show(error)
      }
    }
  }
}

/// A party from a link, on its way in.
private struct PartyJoiningView: View {
  var problem: String?
  var leave: () -> Void

  var body: some View {
    VStack(spacing: 18) {
      ProgressView().controlSize(.large).tint(.white)
      Text("Joining the party…").font(.title3.weight(.semibold))
      if let problem {
        Text(problem)
          .font(.callout)
          .foregroundStyle(.white.opacity(0.7))
          .multilineTextAlignment(.center)
      }
      Button("Cancel", action: leave)
        .buttonStyle(.glass)
        .controlSize(.large)
        .accessibilityIdentifier("partyLeave")
    }
    .foregroundStyle(.white)
    .padding(32)
  }
}

/// The party from a link has ended, or its link no longer works.
private struct PartyEndedView: View {
  var message: String
  var done: () -> Void

  var body: some View {
    VStack(spacing: 16) {
      Image(systemName: "party.popper")
        .font(.system(size: 56))
        .foregroundStyle(.white.opacity(0.8))
      Text("The party’s over").font(.title2.weight(.bold))
      Text(message)
        .font(.callout)
        .foregroundStyle(.white.opacity(0.7))
        .multilineTextAlignment(.center)
      Button("Done", action: done)
        .buttonStyle(.glassProminent)
        .controlSize(.large)
        .padding(.top, 8)
        .accessibilityIdentifier("partyEndedDone")
    }
    .foregroundStyle(.white)
    .padding(32)
    .accessibilityIdentifier("partyEnded")
  }
}

extension View {
  /// A row of the party list: no separators or row background, so the backdrop shows through.
  /// The screen's 16pt margin, which the card, the + and every row's contents line up on.
  /// A song row passes `inset`, its own padding (room for its highlight), so its contents
  /// still land on the margin.
  fileprivate func partyRow(vertical: CGFloat = 3, inset: CGFloat = 0) -> some View {
    padding(
      EdgeInsets(top: vertical, leading: 16 - inset, bottom: vertical, trailing: 16 - inset))
  }
}

private struct CurrentCard: View {
  @Environment(AppModel.self) private var model
  var party: PartyView
  var isHost: Bool

  var body: some View {
    let track = party.current
    VStack(alignment: .leading, spacing: 16) {
      HStack(spacing: 16) {
        ArtworkImage(url: track.flatMap(model.party.artURL), cornerRadius: 16)
          .frame(width: 104, height: 104)
          .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
          .scaleEffect(party.isPlaying ? 1 : 0.92)
          .animation(.spring(response: 0.5, dampingFraction: 0.72), value: party.isPlaying)
        VStack(alignment: .leading, spacing: 4) {
          Label(party.isPlaying ? "Now Playing" : "Paused", systemImage: "waveform")
            .symbolEffect(.variableColor.iterative, isActive: party.isPlaying)
            .font(.caption.weight(.bold))
            .textCase(.uppercase)
            .foregroundStyle(.white.opacity(0.75))
          Text(track?.title ?? "Nothing playing")
            .font(.title3.weight(.bold))
            .lineLimit(2)
            .contentTransition(.opacity)
          if let artist = track?.artist {
            Text(artist)
              .font(.subheadline)
              .foregroundStyle(.white.opacity(0.7))
              .lineLimit(1)
          }
        }
        Spacer(minLength: 0)
      }
      if let duration = track?.durationSeconds, duration > 0 {
        PartyProgress(party: party, duration: duration)
      }
      if isHost { HostTransport(party: party) }
    }
    .foregroundStyle(.white)
    .padding(18)
    .glassEffect(.regular.tint(.white.opacity(0.06)), in: .rect(cornerRadius: 28))
    .animation(.easeInOut, value: track?.id)
    .accessibilityElement(children: .contain)
  }
}

/// The current track's progress, moved on from the server's last reading while it plays.
private struct PartyProgress: View {
  var party: PartyView
  var duration: Double

  var body: some View {
    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
      let position = party.position(at: .now) ?? 0
      VStack(spacing: 6) {
        GeometryReader { geo in
          ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.18))
            Capsule().fill(.white)
              .frame(width: max(6, geo.size.width * min(1, position / duration)))
          }
        }
        .frame(height: 6)
        HStack {
          Text(Self.format(position))
          Spacer()
          Text("-" + Self.format(max(0, duration - position)))
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white.opacity(0.6))
      }
    }
    .accessibilityElement()
    .accessibilityLabel("Progress")
    .accessibilityValue("\(Self.format(party.position(at: .now) ?? 0)) of \(Self.format(duration))")
  }

  static func format(_ seconds: Double) -> String {
    let s = Int(seconds.rounded(.down))
    return String(format: "%d:%02d", s / 60, s % 60)
  }
}

/// Play, pause and skip, sent straight to the speakers like the rest of the app. Hidden when this
/// app can't see the party's speakers (another household, or not found yet).
private struct HostTransport: View {
  @Environment(AppModel.self) private var model
  var party: PartyView

  var body: some View {
    let group = model.partyGroup
    let playing = group?.transportState.isActive ?? party.isPlaying
    GlassEffectContainer(spacing: 24) {
      HStack(spacing: 28) {
        Spacer()
        Button {
          if let group { model.previous(group) }
        } label: {
          Image(systemName: "backward.fill").font(.title2).frame(width: 48, height: 48)
        }
        .accessibilityLabel("Previous")
        Button {
          if let group { model.togglePlayPause(group) }
        } label: {
          Image(systemName: playing ? "pause.fill" : "play.fill")
            .font(.title)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 64, height: 64)
        }
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(playing ? "Pause" : "Play")
        Button {
          if let group { model.next(group) }
        } label: {
          Image(systemName: "forward.fill").font(.title2).frame(width: 48, height: 48)
        }
        .accessibilityLabel("Next")
        Spacer()
      }
    }
    .buttonStyle(.plain)
    .foregroundStyle(.white)
    .disabled(group == nil)
    .opacity(group == nil ? 0.4 : 1)
  }
}

/// How far a song row's highlight reaches past its contents.
private enum PartyRowInset {
  static let value: CGFloat = 8
}

private struct PlayedRow: View {
  var track: PartyTrack
  var artURL: URL?

  var body: some View {
    HStack(spacing: 12) {
      ArtworkImage(url: artURL, cornerRadius: 8).frame(width: 40, height: 40)
      TrackText(track: track, compact: true)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, PartyRowInset.value)
    .opacity(0.45)
    .accessibilityLabel("Played: \(track.title ?? "Unknown"), \(track.artist ?? "")")
  }
}

private struct UpcomingRow: View {
  var track: PartyTrack
  var artURL: URL?
  var busy: Bool
  var vote: () -> Void

  var body: some View {
    Button(action: vote) {
      HStack(spacing: 14) {
        ArtworkImage(url: artURL, cornerRadius: 10).frame(width: 52, height: 52)
        TrackText(track: track, compact: false)
        Spacer(minLength: 8)
        if track.locked {
          Label("Up next", systemImage: "lock.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white.opacity(0.8))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .capsule)
        } else {
          VoteBadge(votes: track.votes, voted: track.votedByMe)
        }
      }
      .padding(.horizontal, PartyRowInset.value)
      .padding(.vertical, 8)
      .background(
        .white.opacity(track.votedByMe ? 0.10 : 0), in: .rect(cornerRadius: 18, style: .continuous)
      )
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .foregroundStyle(.white)
    .disabled(track.locked || busy)
    .accessibilityLabel("\(track.title ?? "Unknown"), \(track.artist ?? "")")
    .accessibilityValue(
      track.locked
        ? "Up next" : "\(track.votes) \(track.votes == 1 ? "vote" : "votes")\(track.votedByMe ? ", voted" : "")"
    )
    .accessibilityHint(track.locked ? "" : track.votedByMe ? "Takes back your vote" : "Votes for this song")
  }
}

private struct TrackText: View {
  var track: PartyTrack
  var compact: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(track.title ?? "Unknown")
        .font(compact ? .subheadline.weight(.medium) : .body.weight(.semibold))
        .lineLimit(1)
      HStack(spacing: 4) {
        if track.addedByGuest && !compact {
          Image(systemName: "person.fill.badge.plus")
            .accessibilityLabel("Added by a guest")
        }
        Text(track.artist ?? "")
          .lineLimit(1)
      }
      .font(compact ? .caption : .subheadline)
      .foregroundStyle(.white.opacity(0.65))
    }
  }
}

private struct VoteBadge: View {
  var votes: Int
  var voted: Bool

  var body: some View {
    HStack(spacing: 5) {
      Image(systemName: voted ? "heart.fill" : "heart")
        .contentTransition(.symbolEffect(.replace))
      Text("\(votes)")
        .monospacedDigit()
        .contentTransition(.numericText(value: Double(votes)))
    }
    .font(.subheadline.weight(.semibold))
    .foregroundStyle(voted ? .white : .white.opacity(0.85))
    .padding(.horizontal, 12)
    .padding(.vertical, 7)
    .glassEffect(voted ? .regular.tint(.pink.opacity(0.65)) : .regular, in: .capsule)
    .animation(.snappy, value: voted)
    .animation(.snappy, value: votes)
  }
}
