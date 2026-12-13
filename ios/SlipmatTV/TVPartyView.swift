import SlipmatCore
import SwiftUI

/// The party across the room: a big code to join by, what's playing, and what's coming in the
/// order the votes put it. Nothing to press; nobody taps a TV.
struct TVPartyView: View {
  @Environment(TVModel.self) private var model
  var party: PartyView
  var swapped: Bool

  /// As many as fit on screen at a size you can read from the sofa. Six, with the song and the
  /// margins, came to more than the screen's 1080 points, and pushed everything off the top.
  private let upcomingShown = 5

  var body: some View {
    SwappableSplit(swapped: swapped, leadingFraction: 0.34) {
      invite
    } trailing: {
      queue
    }
  }

  private var invite: some View {
    let url = model.party.inviteURL
    return VStack(spacing: 36) {
      if let url, let code = TVQRCode.image(for: url.absoluteString) {
        Image(uiImage: code)
          .interpolation(.none)
          .resizable()
          .aspectRatio(1, contentMode: .fit)
          .padding(18)
          .background(.white, in: .rect(cornerRadius: 24))
          .frame(maxWidth: 440)
      }
      Text("Scan to vote")
        .font(.system(size: 60, weight: .semibold))
      if let url {
        Text(url.absoluteString.replacing(/^https?:\/\//, with: ""))
          .font(.system(size: 22, design: .monospaced))
          .foregroundStyle(.white.opacity(0.55))
          .lineLimit(1)
          .minimumScaleFactor(0.6)
      }
    }
    .padding(60)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    // Past the screen's edges, so drifting never shows a gap along them; not past the inner edge,
    // which would eat into the other column's margin.
    .background(
      (model.artBackdrop ? Color.black.opacity(0.35) : Color.white.opacity(0.04))
        .padding(.vertical, -40)
        .padding(swapped ? .trailing : .leading, -40)
    )
  }

  private var queue: some View {
    VStack(alignment: .leading, spacing: 48) {
      if let track = party.current {
        HStack(spacing: 48) {
          TVArtwork(url: model.party.artURL(track), cornerRadius: 22)
            .frame(width: 260, height: 260)
            .shadow(color: .black.opacity(0.5), radius: 30, y: 12)
          VStack(alignment: .leading, spacing: 12) {
            Text("Now playing · \(party.groupName)")
              .font(.system(size: 22, weight: .semibold))
              .textCase(.uppercase)
              .tracking(3)
              .foregroundStyle(.white.opacity(0.55))
            Text(track.title ?? "Unknown")
              .font(.system(size: 64, weight: .bold))
              .lineLimit(2)
            Text(track.artist ?? "")
              .font(.system(size: 38))
              .foregroundStyle(.white.opacity(0.7))
              .lineLimit(1)
            TVProgress(
              position: party.positionSeconds, at: party.positionAt,
              playing: party.transportState == "PLAYING", duration: track.durationSeconds
            )
            .padding(.top, 12)
          }
        }
      }
      VStack(alignment: .leading, spacing: 18) {
        Text("Up next")
          .font(.system(size: 22, weight: .semibold))
          .textCase(.uppercase)
          .tracking(3)
          .foregroundStyle(.white.opacity(0.55))
        if party.upcoming.isEmpty {
          Text("Nothing's coming up yet. Scan the code to add a song.")
            .font(.system(size: 32))
            .foregroundStyle(.white.opacity(0.6))
        }
        ForEach(party.upcoming.prefix(upcomingShown)) { track in
          TVPartyRow(track: track, artURL: model.party.artURL(track))
        }
      }
      .animation(.spring(response: 0.6, dampingFraction: 0.85), value: party.upcoming.map(\.id))
    }
    .padding(.horizontal, 80)
    .padding(.vertical, 70)
    // Centred top to bottom, like the QR code beside it.
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    .clipped()
  }
}

private struct TVPartyRow: View {
  var track: PartyTrack
  var artURL: URL?

  var body: some View {
    HStack(spacing: 28) {
      TVArtwork(url: artURL, cornerRadius: 12).frame(width: 84, height: 84)
      VStack(alignment: .leading, spacing: 4) {
        Text(track.title ?? "Unknown")
          .font(.system(size: 34, weight: .semibold))
          .lineLimit(1)
        Text(track.artist ?? "")
          .font(.system(size: 26))
          .foregroundStyle(.white.opacity(0.6))
          .lineLimit(1)
      }
      Spacer(minLength: 24)
      if track.locked {
        Label("Up next", systemImage: "lock.fill")
          .font(.system(size: 24, weight: .semibold))
          .foregroundStyle(.white.opacity(0.75))
      } else {
        Label("\(track.votes)", systemImage: track.votes > 0 ? "heart.fill" : "heart")
          .font(.system(size: 28, weight: .semibold).monospacedDigit())
          .foregroundStyle(.white.opacity(track.votes > 0 ? 0.95 : 0.5))
          .contentTransition(.numericText(value: Double(track.votes)))
      }
    }
  }
}

/// A song's progress, moving on by itself between updates while it plays.
struct TVProgress: View {
  var position: Double?
  var at: Date
  var playing: Bool
  var duration: Double?

  var body: some View {
    TimelineView(.periodic(from: .now, by: 1)) { context in
      let elapsed = position.map { $0 + (playing ? max(0, context.date.timeIntervalSince(at)) : 0) }
      let fraction = elapsed.flatMap { elapsed in
        duration.flatMap { $0 > 0 ? min(1, elapsed / $0) : nil }
      }
      VStack(alignment: .leading, spacing: 10) {
        GeometryReader { geo in
          ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.15))
            Capsule().fill(.white.opacity(0.85))
              .frame(width: geo.size.width * (fraction ?? 0))
          }
        }
        .frame(height: 8)
        if let elapsed, let duration {
          HStack {
            Text(Self.time(elapsed))
            Spacer()
            Text("-" + Self.time(max(0, duration - elapsed)))
          }
          .font(.system(size: 22).monospacedDigit())
          .foregroundStyle(.white.opacity(0.5))
        }
      }
      .opacity(fraction == nil ? 0 : 1)
    }
  }

  static func time(_ seconds: Double) -> String {
    let total = Int(seconds.rounded(.down))
    return String(format: "%d:%02d", total / 60, total % 60)
  }
}
