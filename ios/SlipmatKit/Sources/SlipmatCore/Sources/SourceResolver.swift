import Foundation
import SonosKit

/// A preset source turned into something Sonos can be handed.
public struct ResolvedSource: Sendable {
  public enum Mode: Sendable {
    /// Individual tracks, each its own `addToQueue`: single tracks, and favourites that point at
    /// a folder of them.
    case tracks([PlayableItem])
    /// A container Sonos expands itself with one `addToQueue`: a Sonos playlist, a music-library
    /// album/artist/genre, a service album or playlist.
    case container(PlayableItem)
    /// Radio: one non-skippable URI, played with `playURI`. No queue.
    case stream(PlayableItem)
  }

  public var source: PresetSource
  public var mode: Mode
  /// Known for track lists, Sonos playlists and library albums; nil for service containers and
  /// library containers of containers (Sonos only says once it has expanded them).
  public var trackCount: Int?

  public init(source: PresetSource, mode: Mode, trackCount: Int?) {
    self.source = source
    self.mode = mode
    self.trackCount = trackCount
  }
}

public enum SourceResolutionError: Error, Sendable, Equatable, LocalizedError {
  case unsupportedURL(String)
  /// Sonos has no URI shape for this (e.g. an artist link).
  case unsupportedServiceItem(service: String, kind: String)
  /// No Apple Music account has been seen on this household (nothing to read `sn=` from).
  case serviceNotConnected(String)
  case favoriteMissing(String)
  case empty(String)

  public var errorDescription: String? {
    switch self {
    case .unsupportedURL(let url):
      "Couldn't recognise “\(url)”. \(ServiceURLParser.unsupportedMessage)"
    case .unsupportedServiceItem(let service, let kind):
      "Sonos can't play a \(service) \(kind) link. Add it as a Sonos favourite instead, then pick it from Favourites."
    case .serviceNotConnected(let service):
      "Couldn't find your \(service) account on this Sonos system. Add \(service) in the Sonos app (and play or favourite something from it once), then try again."
    case .favoriteMissing(let ref): "Favourite \(ref) no longer exists."
    case .empty(let label): "“\(label)” has nothing to play."
    }
  }
}

/// Resolves preset sources only as far as Sonos needs them: hands Sonos playlists, library
/// containers and service containers over whole (one `AddURIToQueue` each), and never borrows a
/// speaker's queue to expand anything. Blocked and duplicate tracks are pruned from the queue
/// afterwards, so nothing needs track-level detail up front. Based on
/// `packages/server/src/sources/resolver.ts` in its `containerOnly` mode, which is what
/// activation uses; unlike the server, Sonos playlists and the library aren't enqueued track by
/// track.
public struct SourceResolver: Sendable {
  public static let favoritesRoot = "FV:2"

  private let household: any SonosHousehold

  public init(household: any SonosHousehold) {
    self.household = household
  }

  public func resolve(_ source: PresetSource) async throws -> ResolvedSource {
    switch source.kind {
    case .sonosPlaylist, .libraryContainer:
      return try await resolveContainerObject(source)
    case .sonosFavorite:
      return try await resolveFavorite(source)
    case .serviceURL:
      return try await resolveServiceURL(source)
    case .rawURI:
      return single(
        source, PlayableItem(uri: source.ref, metadata: Self.minimalMetadata(title: source.label)))
    }
  }

  /// A Sonos playlist (`SQ:n`) or library container (`A:ALBUM/…`), as the container URI Sonos
  /// itself uses: the object's own `res` when Sonos describes it, otherwise
  /// `file:///jffs/settings/savedqueues.rsq#n` / `x-rincon-playlist:<device>#<id>` with matching
  /// DIDL. One child is browsed to make sure there's something in it and to learn the size.
  private func resolveContainerObject(_ source: PresetSource) async throws -> ResolvedSource {
    let page = try await household.browse(source.ref, start: 0, count: 1)
    guard page.totalMatches > 0, let first = page.items.first else {
      throw SourceResolutionError.empty(source.label)
    }
    let item: PlayableItem
    if let described = try? await household.browseMetadata(source.ref),
      let playable = described.playable, SonosURIs.isContainer(playable.uri)
    {
      item = playable
    } else if let built = containerItem(for: source) {
      item = built
    } else {
      // Not a shape Sonos enqueues whole; fall back to its tracks.
      return try await resolveBrowsable(source, objectID: source.ref)
    }
    return ResolvedSource(
      source: source, mode: .container(item), trackCount: first.isContainer ? nil : page.totalMatches)
  }

  private func containerItem(for source: PresetSource) -> PlayableItem? {
    let uri: String
    let upnpClass: String
    if let savedQueue = SonosURIs.savedQueueURI(objectID: source.ref) {
      uri = savedQueue
      upnpClass = "object.container.playlistContainer"
    } else if source.ref.hasPrefix("A:"),
      let device = household.currentSnapshot.zones.first(where: { !$0.unreachable })?.id
    {
      uri = SonosURIs.libraryContainerURI(deviceID: device, objectID: source.ref)
      upnpClass = Self.libraryClass(source.ref)
    } else {
      return nil
    }
    let parent = source.ref.lastIndex(of: "/").map { String(source.ref[..<$0]) } ?? "SQ:"
    let element =
      #"<container id="\#(TrackIdentity.escapeXML(source.ref))" parentID="\#(TrackIdentity.escapeXML(parent))" restricted="true">"#
      + "<dc:title>\(TrackIdentity.escapeXML(source.label))</dc:title><upnp:class>\(upnpClass)</upnp:class>"
      + #"<desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">RINCON_AssociatedZPUDN</desc>"#
      + "</container>"
    return PlayableItem(uri: uri, metadata: DIDL.document(wrapping: element))
  }

  static func libraryClass(_ objectID: String) -> String {
    if objectID.hasPrefix("A:ALBUM") { return "object.container.album.musicAlbum" }
    if objectID.hasPrefix("A:ARTIST") || objectID.hasPrefix("A:ALBUMARTIST") {
      return objectID.split(separator: "/").count > 2
        ? "object.container.album.musicAlbum" : "object.container.person.musicArtist"
    }
    if objectID.hasPrefix("A:GENRE") { return "object.container.genre.musicGenre" }
    if objectID.hasPrefix("A:COMPOSER") { return "object.container.person.composer" }
    return "object.container"
  }

  /// Directly browsable, so this is exact and cheap.
  private func resolveBrowsable(_ source: PresetSource, objectID: String) async throws
    -> ResolvedSource
  {
    let items = try await household.browseAll(objectID)
    let tracks = items.filter { !$0.isContainer }.compactMap(\.playable)
    guard !tracks.isEmpty else { throw SourceResolutionError.empty(source.label) }
    return ResolvedSource(source: source, mode: .tracks(tracks), trackCount: tracks.count)
  }

  /// A favourite is a pointer: to a radio station, a container, or a single track.
  private func resolveFavorite(_ source: PresetSource) async throws -> ResolvedSource {
    let favorites = try await household.browseAll(Self.favoritesRoot)
    guard let favorite = favorites.first(where: { $0.id == source.ref }) else {
      throw SourceResolutionError.favoriteMissing(source.ref)
    }
    guard let uri = favorite.uri, !uri.isEmpty else {
      return try await resolveBrowsable(source, objectID: favorite.id)
    }
    let item = PlayableItem(
      uri: uri, metadata: favorite.metadata ?? Self.minimalMetadata(title: favorite.title))
    if SonosURIs.isStream(uri) {
      return ResolvedSource(source: source, mode: .stream(item), trackCount: nil)
    }
    if favorite.isContainer || SonosURIs.isContainer(uri) {
      return ResolvedSource(source: source, mode: .container(item), trackCount: nil)
    }
    return ResolvedSource(source: source, mode: .tracks([item]), trackCount: 1)
  }

  private func resolveServiceURL(_ source: PresetSource) async throws -> ResolvedSource {
    guard let ref = ServiceURLParser.parse(source.ref) else {
      throw SourceResolutionError.unsupportedURL(source.ref)
    }
    let item: PlayableItem
    switch ref.service {
    case .spotify:
      // The household's own serial and descriptor when it has played or saved Spotify before.
      let account = await household.serviceAccount(serviceID: ServiceItems.Spotify.serviceID)
      switch ref.kind {
      case .track: item = ServiceItems.Spotify.track(id: ref.id, account: account, title: source.label)
      case .album: item = ServiceItems.Spotify.album(id: ref.id, account: account, title: source.label)
      case .playlist:
        item = ServiceItems.Spotify.playlist(id: ref.id, account: account, title: source.label)
      case .artist:
        throw SourceResolutionError.unsupportedServiceItem(service: "Spotify", kind: "artist")
      }
    case .appleMusic:
      guard let serial = await household.appleMusicAccountSerial() else {
        throw SourceResolutionError.serviceNotConnected(ref.service.displayName)
      }
      switch ref.kind {
      case .track:
        item = ServiceItems.AppleMusic.song(id: ref.id, serial: serial, title: source.label)
      case .album:
        item = ServiceItems.AppleMusic.album(id: ref.id, serial: serial, title: source.label)
      case .playlist:
        item = ServiceItems.AppleMusic.playlist(id: ref.id, serial: serial, title: source.label)
      case .artist:
        throw SourceResolutionError.unsupportedServiceItem(service: "Apple Music", kind: "artist")
      }
    }
    if ref.isContainer {
      return ResolvedSource(source: source, mode: .container(item), trackCount: nil)
    }
    return ResolvedSource(source: source, mode: .tracks([item]), trackCount: 1)
  }

  private func single(_ source: PresetSource, _ item: PlayableItem) -> ResolvedSource {
    if SonosURIs.isStream(item.uri) {
      return ResolvedSource(source: source, mode: .stream(item), trackCount: nil)
    }
    if SonosURIs.isContainer(item.uri) {
      return ResolvedSource(source: source, mode: .container(item), trackCount: nil)
    }
    return ResolvedSource(source: source, mode: .tracks([item]), trackCount: 1)
  }

  /// Enough DIDL for Sonos to accept a bare URI.
  static func minimalMetadata(title: String) -> String {
    DIDL.document(
      wrapping:
        #"<item id="-1" parentID="-1" restricted="true"><dc:title>\#(TrackIdentity.escapeXML(title))</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class></item>"#
    )
  }
}
