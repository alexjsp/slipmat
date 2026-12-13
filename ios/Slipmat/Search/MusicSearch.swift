import Foundation
import MusicKit

/// One Apple Music catalogue result. Ids are catalogue ids, which is what Sonos' Apple Music
/// service (sid 204) addresses tracks, albums and playlists by.
struct CatalogItem: Identifiable, Hashable, Sendable, Codable {
  enum Kind: String, Sendable, Codable { case song, album, playlist, artist }
  var kind: Kind
  var catalogID: String
  var title: String
  var subtitle: String?
  var artworkURL: URL?
  var duration: TimeInterval?
  var albumTitle: String?
  var artistName: String?
  var id: String { "\(kind.rawValue):\(catalogID)" }
}

struct SearchResults: Sendable, Equatable {
  var songs: [CatalogItem] = []
  var albums: [CatalogItem] = []
  var playlists: [CatalogItem] = []
  var artists: [CatalogItem] = []
  var isEmpty: Bool { songs.isEmpty && albums.isEmpty && playlists.isEmpty && artists.isEmpty }
}

protocol MusicCatalog: Sendable {
  func search(_ term: String) async throws -> SearchResults
  /// Songs of an album or playlist, in order.
  func tracks(of container: CatalogItem) async throws -> [CatalogItem]
  /// Top songs and albums for an artist.
  func artist(_ artist: CatalogItem) async throws -> (songs: [CatalogItem], albums: [CatalogItem])
}

/// MusicKit when it's authorised and the App ID has the MusicKit service, otherwise the public
/// iTunes Search API, which returns the same catalogue ids (but no playlists).
struct AppleMusicCatalog: MusicCatalog {
  /// Once MusicKit has failed (no developer token: simulator, or the App ID lacks the MusicKit
  /// service) every later request would fail the same slow way, so skip it for the session.
  @MainActor private static var musicKitFailed = false

  @MainActor private static var useMusicKit: Bool {
    get async { !musicKitFailed ? await MusicKitCatalog.isUsable : false }
  }

  /// Runs `work` on MusicKit, or returns nil to use the iTunes catalogue instead. A cancelled
  /// search (the user typed again) is passed on as a cancellation, never counted as a failure, and
  /// a network blip falls back for that one request only. Anything else means MusicKit itself
  /// can't work here, so it's skipped from then on.
  @MainActor private static func attempt<T>(_ work: () async throws -> T) async throws -> T? {
    guard await useMusicKit else { return nil }
    do {
      return try await work()
    } catch {
      if Task.isCancelled || error is CancellationError { throw CancellationError() }
      if let urlError = error as? URLError {
        if urlError.code == .cancelled { throw CancellationError() }
        print("[search] MusicKit request failed, using the iTunes catalogue this time: \(error)")
        return nil
      }
      print("[search] MusicKit failed, using the iTunes catalogue from now on: \(error)")
      musicKitFailed = true
      return nil
    }
  }

  func search(_ term: String) async throws -> SearchResults {
    if let results = try await Self.attempt({ try await MusicKitCatalog().search(term) }) { return results }
    return try await ITunesCatalog().search(term)
  }

  func tracks(of container: CatalogItem) async throws -> [CatalogItem] {
    if let tracks = try await Self.attempt({ try await MusicKitCatalog().tracks(of: container) }) { return tracks }
    return try await ITunesCatalog().tracks(of: container)
  }

  func artist(_ artist: CatalogItem) async throws -> (songs: [CatalogItem], albums: [CatalogItem]) {
    if let result = try await Self.attempt({ try await MusicKitCatalog().artist(artist) }) { return result }
    return try await ITunesCatalog().artist(artist)
  }
}

struct MusicKitCatalog: MusicCatalog {
  static var isUsable: Bool {
    get async {
      switch MusicAuthorization.currentStatus {
      case .authorized: return true
      case .notDetermined: return await MusicAuthorization.request() == .authorized
      default: return false
      }
    }
  }

  func search(_ term: String) async throws -> SearchResults {
    var request = MusicCatalogSearchRequest(
      term: term, types: [Song.self, Album.self, Playlist.self, Artist.self])
    request.limit = 15
    let response = try await request.response()
    return SearchResults(
      songs: response.songs.map(Self.item),
      albums: response.albums.map(Self.item),
      playlists: response.playlists.map(Self.item),
      artists: response.artists.map(Self.item))
  }

  func tracks(of container: CatalogItem) async throws -> [CatalogItem] {
    switch container.kind {
    case .album:
      let request = MusicCatalogResourceRequest<Album>(matching: \.id, equalTo: MusicItemID(container.catalogID))
      guard let album = try await request.response().items.first else { return [] }
      let detailed = try await album.with([.tracks])
      return detailed.tracks?.compactMap { track in
        if case .song(let song) = track { return Self.item(song) }
        return nil
      } ?? []
    case .playlist:
      let request = MusicCatalogResourceRequest<Playlist>(matching: \.id, equalTo: MusicItemID(container.catalogID))
      guard let playlist = try await request.response().items.first else { return [] }
      let detailed = try await playlist.with([.tracks])
      return detailed.tracks?.compactMap { track in
        if case .song(let song) = track { return Self.item(song) }
        return nil
      } ?? []
    default:
      return []
    }
  }

  func artist(_ artist: CatalogItem) async throws -> (songs: [CatalogItem], albums: [CatalogItem]) {
    let request = MusicCatalogResourceRequest<Artist>(matching: \.id, equalTo: MusicItemID(artist.catalogID))
    guard let found = try await request.response().items.first else { return ([], []) }
    let detailed = try await found.with([.topSongs, .albums])
    return (detailed.topSongs?.map(Self.item) ?? [], detailed.albums?.map(Self.item) ?? [])
  }

  private static func art(_ artwork: MusicKit.Artwork?) -> URL? { artwork?.url(width: 600, height: 600) }

  static func item(_ song: Song) -> CatalogItem {
    CatalogItem(
      kind: .song, catalogID: song.id.rawValue, title: song.title, subtitle: song.artistName,
      artworkURL: art(song.artwork), duration: song.duration, albumTitle: song.albumTitle,
      artistName: song.artistName)
  }

  static func item(_ album: Album) -> CatalogItem {
    CatalogItem(
      kind: .album, catalogID: album.id.rawValue, title: album.title, subtitle: album.artistName,
      artworkURL: art(album.artwork), artistName: album.artistName)
  }

  static func item(_ playlist: Playlist) -> CatalogItem {
    CatalogItem(
      kind: .playlist, catalogID: playlist.id.rawValue, title: playlist.name,
      subtitle: playlist.curatorName, artworkURL: art(playlist.artwork))
  }

  static func item(_ artist: Artist) -> CatalogItem {
    CatalogItem(kind: .artist, catalogID: artist.id.rawValue, title: artist.name, artworkURL: art(artist.artwork))
  }
}

/// https://itunes.apple.com/search — public, unauthenticated, catalogue ids.
struct ITunesCatalog: MusicCatalog {
  private struct Response: Decodable { var results: [Result] }
  private struct Result: Decodable {
    var wrapperType: String?
    var kind: String?
    var trackId: Int?
    var collectionId: Int?
    var artistId: Int?
    var trackName: String?
    var collectionName: String?
    var artistName: String?
    var artworkUrl100: String?
    var trackTimeMillis: Int?
  }

  private var storefront: String { Locale.current.region?.identifier.lowercased() ?? "us" }

  private func fetch(_ path: String, _ query: [String: String]) async throws -> [Result] {
    var components = URLComponents(string: "https://itunes.apple.com/\(path)")!
    components.queryItems =
      query.map { URLQueryItem(name: $0.key, value: $0.value) }
      + [URLQueryItem(name: "country", value: storefront)]
    let (data, _) = try await URLSession.shared.data(from: components.url!)
    return try JSONDecoder().decode(Response.self, from: data).results
  }

  private func art(_ string: String?) -> URL? {
    string.flatMap { URL(string: $0.replacingOccurrences(of: "100x100bb", with: "600x600bb")) }
  }

  private func song(_ r: Result) -> CatalogItem? {
    guard let id = r.trackId, let title = r.trackName else { return nil }
    return CatalogItem(
      kind: .song, catalogID: String(id), title: title, subtitle: r.artistName,
      artworkURL: art(r.artworkUrl100), duration: r.trackTimeMillis.map { Double($0) / 1000 },
      albumTitle: r.collectionName, artistName: r.artistName)
  }

  private func album(_ r: Result) -> CatalogItem? {
    guard let id = r.collectionId, let title = r.collectionName else { return nil }
    return CatalogItem(
      kind: .album, catalogID: String(id), title: title, subtitle: r.artistName,
      artworkURL: art(r.artworkUrl100), artistName: r.artistName)
  }

  func search(_ term: String) async throws -> SearchResults {
    async let songs = fetch("search", ["term": term, "media": "music", "entity": "song", "limit": "15"])
    async let albums = fetch("search", ["term": term, "media": "music", "entity": "album", "limit": "10"])
    async let artists = fetch("search", ["term": term, "media": "music", "entity": "musicArtist", "limit": "5"])
    return try await SearchResults(
      songs: songs.compactMap(song),
      albums: albums.compactMap(album),
      artists: artists.compactMap { r in
        guard let id = r.artistId, let name = r.artistName else { return nil }
        return CatalogItem(kind: .artist, catalogID: String(id), title: name)
      })
  }

  func tracks(of container: CatalogItem) async throws -> [CatalogItem] {
    guard container.kind == .album else { return [] }
    return try await fetch("lookup", ["id": container.catalogID, "entity": "song", "limit": "200"])
      .filter { $0.wrapperType == "track" }.compactMap(song)
  }

  func artist(_ artist: CatalogItem) async throws -> (songs: [CatalogItem], albums: [CatalogItem]) {
    async let songs = fetch("lookup", ["id": artist.catalogID, "entity": "song", "limit": "15"])
    async let albums = fetch("lookup", ["id": artist.catalogID, "entity": "album", "limit": "25"])
    return try await (
      songs.filter { $0.wrapperType == "track" }.compactMap(song),
      albums.filter { $0.wrapperType == "collection" }.compactMap(album)
    )
  }
}

import SonosKit

extension CatalogItem {
  /// What Sonos enqueues for this result. `serial` is the household's Apple Music account (`sn=`);
  /// before one has been seen, 0 is the best guess and Sonos usually still plays catalogue items.
  func playable(serial: Int?) -> PlayableItem {
    let sn = serial ?? 0
    switch kind {
    case .song:
      return ServiceItems.AppleMusic.song(
        id: catalogID, serial: sn, title: title, artist: artistName ?? subtitle, album: albumTitle,
        artURL: artworkURL)
    case .album:
      return ServiceItems.AppleMusic.album(id: catalogID, serial: sn, title: title, artist: subtitle, artURL: artworkURL)
    case .playlist, .artist:
      return ServiceItems.AppleMusic.playlist(id: catalogID, serial: sn, title: title, artURL: artworkURL)
    }
  }
}
