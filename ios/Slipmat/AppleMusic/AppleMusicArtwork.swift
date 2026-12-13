import Foundation
import MusicKit
import SonosKit

/// Apple Music's own artwork for a song a speaker is playing. The speaker serves artwork too, but
/// fetches it from Apple on every request (well over a second each time) and at only 400 pixels;
/// Apple's image servers answer far sooner and at any size.
@MainActor
enum AppleMusicArtwork {
  private static var urls: [String: URL?] = [:]

  static func url(for track: SonosKit.Track, side: Int = 1000) async -> URL? {
    guard MusicAuthorization.currentStatus == .authorized,
      let song = SonosURIs.appleMusicSong(in: track.uri),
      let id = await AppleMusicIDs.catalogID(for: song)
    else { return nil }
    if let hit = urls[id] { return hit }
    let request = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(id))
    let url = (try? await request.response())?.items.first?.artwork?.url(width: side, height: side)
    urls[id] = url
    return url
  }
}
