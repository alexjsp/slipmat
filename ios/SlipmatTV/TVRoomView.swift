import SonosKit
import SwiftUI

/// What a room is playing, big: the artwork on one side, the song and what's next in its queue on
/// the other. Radio and TV audio have no queue, so just the song.
struct TVRoomView: View {
  @Environment(TVModel.self) private var model
  var group: SonosKit.Group
  var swapped: Bool

  private let upNextShown = 4

  var body: some View {
    let track = group.currentTrack
    SwappableSplit(swapped: swapped, leadingFraction: 0.45) {
      TVArtwork(url: track?.artURL, cornerRadius: 28)
        .shadow(color: .black.opacity(0.5), radius: 40, y: 16)
        .padding(90)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    } trailing: {
      VStack(alignment: .leading, spacing: 14) {
        Spacer(minLength: 0)
        Text(model.name(of: group))
          .font(.system(size: 24, weight: .semibold))
          .textCase(.uppercase)
          .tracking(3)
          .foregroundStyle(.white.opacity(0.55))
        Text(track?.title ?? "Unknown")
          .font(.system(size: 76, weight: .bold))
          .lineLimit(2)
        Text(track?.artist ?? "")
          .font(.system(size: 44))
          .foregroundStyle(.white.opacity(0.75))
          .lineLimit(1)
        if let album = track?.album, !album.isEmpty {
          Text(album)
            .font(.system(size: 30))
            .foregroundStyle(.white.opacity(0.5))
            .lineLimit(1)
        }
        TVProgress(
          position: group.position, at: group.positionUpdatedAt,
          playing: group.transportState.isActive, duration: track?.duration
        )
        .padding(.top, 24)
        let upNext = model.upNext(in: group, count: upNextShown)
        if !upNext.isEmpty {
          Text("Up next")
            .font(.system(size: 22, weight: .semibold))
            .textCase(.uppercase)
            .tracking(3)
            .foregroundStyle(.white.opacity(0.55))
            .padding(.top, 40)
          ForEach(upNext) { item in
            HStack(spacing: 24) {
              TVArtwork(url: item.track.artURL, cornerRadius: 10).frame(width: 64, height: 64)
              VStack(alignment: .leading, spacing: 2) {
                Text(item.track.title ?? "Unknown")
                  .font(.system(size: 28, weight: .semibold))
                  .lineLimit(1)
                Text(item.track.artist ?? "")
                  .font(.system(size: 22))
                  .foregroundStyle(.white.opacity(0.6))
                  .lineLimit(1)
              }
            }
          }
        }
        Spacer(minLength: 0)
      }
      // Wide on the screen's edge, narrow beside the artwork, whichever side that is.
      .padding(.leading, swapped ? 90 : 30)
      .padding(.trailing, swapped ? 30 : 90)
      .padding(.vertical, 70)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
    // A new song, a skip or a different room: the queue may have moved on.
    .task(id: QueueKey(group: group)) { await model.refreshQueue(for: group) }
  }

  private struct QueueKey: Hashable {
    var id: String
    var number: Int?
    var uri: String?

    init(group: SonosKit.Group) {
      id = group.id
      number = group.queueTrackNumber
      uri = group.currentTrack?.uri
    }
  }
}
