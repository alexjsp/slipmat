import Foundation
import MusicKit
import SonosKit

/// Favouriting an Apple Music song, as the star in the Music app does: a "love" rating through the
/// Apple Music API, plus adding the song to the library. MusicKit has no call for either rating,
/// so this goes through `MusicDataRequest`, which signs requests with the user's token.
@MainActor
enum AppleMusicFavorites {
  enum Failure: LocalizedError {
    case notAuthorized
    var errorDescription: String? { "Allow Slipmat to use Apple Music in Settings to favourite songs." }
  }

  static var isAuthorized: Bool { MusicAuthorization.currentStatus == .authorized }

  /// Library songs are rated through their catalogue song when they have one, so the star matches
  /// the Music app's; a song only in the library (an upload, say) is rated as itself.
  private static func ratingURL(for song: AppleMusicSongID) async -> URL {
    if let catalogID = await AppleMusicIDs.catalogID(for: song) {
      return URL(string: "https://api.music.apple.com/v1/me/ratings/songs/\(catalogID)")!
    }
    guard case .library(let id) = song else { preconditionFailure("catalogue songs always resolve") }
    return URL(string: "https://api.music.apple.com/v1/me/ratings/library-songs/\(id)")!
  }

  static func isFavorite(_ song: AppleMusicSongID) async throws -> Bool {
    guard isAuthorized else { throw Failure.notAuthorized }
    do {
      let url = await ratingURL(for: song)
      let response = try await MusicDataRequest(urlRequest: URLRequest(url: url)).response()
      struct Body: Decodable {
        struct Item: Decodable {
          struct Attributes: Decodable { var value: Int }
          var attributes: Attributes
        }
        var data: [Item]
      }
      return try JSONDecoder().decode(Body.self, from: response.data).data.first?.attributes.value == 1
    } catch let error as MusicDataRequest.Error where error.status == 404 {
      return false
    }
  }

  static func setFavorite(_ favorite: Bool, _ song: AppleMusicSongID) async throws {
    if MusicAuthorization.currentStatus == .notDetermined { _ = await MusicAuthorization.request() }
    guard isAuthorized else { throw Failure.notAuthorized }
    var request = URLRequest(url: await ratingURL(for: song))
    if favorite {
      request.httpMethod = "PUT"
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = Data(#"{"type":"rating","attributes":{"value":1}}"#.utf8)
    } else {
      request.httpMethod = "DELETE"
    }
    do {
      _ = try await MusicDataRequest(urlRequest: request).response()
    } catch let error as MusicDataRequest.Error where !favorite && error.status == 404 {
      // Already not rated.
    }
    if favorite, case .catalog(let id) = song { await addToLibrary(catalogID: id) }
  }

  /// Best effort: the favourite stands even if the library add fails (no subscription, say).
  /// Library songs are, by definition, already there.
  private static func addToLibrary(catalogID: String) async {
    let request = MusicCatalogResourceRequest<Song>(matching: \.id, equalTo: MusicItemID(catalogID))
    guard let song = try? await request.response().items.first else { return }
    try? await MusicLibrary.shared.add(song)
  }
}

/// Maps the user's library songs to catalogue songs, which is what lyrics and ratings are keyed by.
@MainActor
enum AppleMusicIDs {
  private static var resolved: [String: String?] = [:]

  static func catalogID(for song: AppleMusicSongID) async -> String? {
    switch song {
    case .catalog(let id): return id
    case .library(let id):
      if let hit = resolved[id] { return hit }
      guard MusicAuthorization.currentStatus == .authorized else { return nil }
      let url = URL(string: "https://api.music.apple.com/v1/me/library/songs/\(id)/catalog")!
      struct Body: Decodable {
        struct Item: Decodable { var id: String }
        var data: [Item]
      }
      let catalogID =
        (try? await MusicDataRequest(urlRequest: URLRequest(url: url)).response())
        .flatMap { try? JSONDecoder().decode(Body.self, from: $0.data).data.first?.id }
      resolved[id] = catalogID
      return catalogID
    }
  }
}
