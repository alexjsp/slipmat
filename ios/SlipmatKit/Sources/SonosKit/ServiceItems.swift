import Foundation

/// Builders for music-service items Sonos can enqueue or play, from a catalogue id.
///
/// ## Apple Music (service id 204)
///
/// What this household's own favourites and queues hold (captured from the real system during
/// the server's M3 spike; see `packages/server/src/sonos/*.test.ts`):
///
/// - Account serial `sn=2`. It differs per household and per account, so it is never hard-coded:
///   `SonosHousehold.appleMusicAccountSerial()` reads it off existing `sid=204` URIs.
/// - Tracks are enqueued as `x-sonos-http:<kind>%3a<id>.mp4?sid=204&flags=8232&sn=<N>`, where
///   `<kind>` is `song` for the catalogue and `librarytrack` (ids like `a.1440913387`) for the
///   user's library. The DIDL item id is `10032020` + `<kind>%3a<id>`.
/// - Once Sonos has resolved a track against the service, the queue reports it back as
///   `x-sonosapi-hls-static:<kind>:<id>?sid=204&flags=8232&sn=<N>`. Same track, different scheme;
///   it is a fixed-length track, not radio.
/// - Containers use `flags=8300`: albums `x-rincon-cpcontainer:1004206calbum%3a<id>?…`, playlists
///   `x-rincon-cpcontainer:1006206cplaylist%3a<id>?…` (catalogue ids look like `pl.…`), and the
///   library forms `1004206clibraryalbum%3al.…` / `1006206clibraryplaylist%3ap.…`. The DIDL id is
///   the URI path without the scheme or query.
/// - Every item carries `<desc id="cdudn">SA_RINCON52231_X_#Svc52231-0-Token</desc>` (52231 is
///   Apple Music's service type, `204 * 256 + 7`). Without it a container fails with UPnP 800.
/// - The `%3a` stays encoded everywhere. Percent-decoding it makes Sonos answer UPnP 402.
///
/// Confirmed on a real S2 speaker (December 2026): a catalogue song enqueued in the `x-sonos-http`
/// form above with `sn=2` played, and the queue reported it back as
/// `x-sonosapi-hls-static:song%3a<id>?sid=204&flags=8232&sn=1`.
///
/// The catalogue song id is the iTunes Search API `trackId`, the album id its `collectionId`,
/// and both are MusicKit's `Song.id` / `Album.id` for catalogue items.
///
/// ## Spotify (service id 9)
///
/// Templates from @svrooij/sonos's `metadata-helper`. The household's own serial and descriptor
/// are read off existing `sid=9` favourites and queue items
/// (`SonosHousehold.serviceAccount(serviceID:)`) and passed in as a `ServiceAccount`; without
/// one, the library's defaults apply: `sn=7` and region 2311 (EU; US accounts are 3079), giving
/// `SA_RINCON2311_X_#Svc2311-0-Token`.
public enum ServiceItems {
  public enum AppleMusic {
    public static let serviceID = 204
    public static let serviceType = 52231
    public static var cdudn: String { "SA_RINCON\(serviceType)_X_#Svc\(serviceType)-0-Token" }

    /// A catalogue song. `id` is the numeric catalogue id (MusicKit `Song.id`, iTunes `trackId`).
    public static func song(
      id: String, serial: Int, title: String? = nil, artist: String? = nil, album: String? = nil,
      artURL: URL? = nil
    ) -> PlayableItem {
      track(kind: "song", id: id, serial: serial, title: title, artist: artist, album: album, artURL: artURL)
    }

    /// A song from the user's library (`i.…` / `a.…` ids).
    public static func librarySong(
      id: String, serial: Int, title: String? = nil, artist: String? = nil, album: String? = nil,
      artURL: URL? = nil
    ) -> PlayableItem {
      track(kind: "librarytrack", id: id, serial: serial, title: title, artist: artist, album: album, artURL: artURL)
    }

    public static func album(
      id: String, serial: Int, title: String? = nil, artist: String? = nil, artURL: URL? = nil
    ) -> PlayableItem {
      container(
        prefix: "1004206c", kind: "album", id: id, serial: serial,
        upnpClass: "object.container.album.musicAlbum", title: title, artist: artist, artURL: artURL)
    }

    public static func libraryAlbum(
      id: String, serial: Int, title: String? = nil, artist: String? = nil, artURL: URL? = nil
    ) -> PlayableItem {
      container(
        prefix: "1004206c", kind: "libraryalbum", id: id, serial: serial,
        upnpClass: "object.container.album.musicAlbum", title: title, artist: artist, artURL: artURL)
    }

    /// A catalogue playlist (`pl.…`).
    public static func playlist(
      id: String, serial: Int, title: String? = nil, artURL: URL? = nil
    ) -> PlayableItem {
      container(
        prefix: "1006206c", kind: "playlist", id: id, serial: serial,
        upnpClass: "object.container.playlistContainer", title: title, artist: nil, artURL: artURL)
    }

    public static func libraryPlaylist(
      id: String, serial: Int, title: String? = nil, artURL: URL? = nil
    ) -> PlayableItem {
      container(
        prefix: "1006206c", kind: "libraryplaylist", id: id, serial: serial,
        upnpClass: "object.container.playlistContainer", title: title, artist: nil, artURL: artURL)
    }

    static func track(
      kind: String, id: String, serial: Int, title: String?, artist: String?, album: String?,
      artURL: URL?
    ) -> PlayableItem {
      let token = "\(kind)%3a\(id)"
      return PlayableItem(
        uri: "x-sonos-http:\(token).mp4?sid=\(serviceID)&flags=8232&sn=\(serial)",
        metadata: ServiceItems.didl(
          itemID: "10032020\(token)", parentID: "1004206calbum%3a", isContainer: false,
          upnpClass: "object.item.audioItem.musicTrack", title: title, artist: artist,
          album: album, artURL: artURL, cdudn: cdudn))
    }

    static func container(
      prefix: String, kind: String, id: String, serial: Int, upnpClass: String, title: String?,
      artist: String?, artURL: URL?
    ) -> PlayableItem {
      let itemID = "\(prefix)\(kind)%3a\(id)"
      return PlayableItem(
        uri: "x-rincon-cpcontainer:\(itemID)?sid=\(serviceID)&flags=8300&sn=\(serial)",
        metadata: ServiceItems.didl(
          itemID: itemID, parentID: "-1", isContainer: true, upnpClass: upnpClass, title: title,
          artist: artist, album: nil, artURL: artURL, cdudn: cdudn))
    }
  }

  public enum Spotify {
    public static let serviceID = 9
    /// @svrooij/sonos's defaults, for a household whose account hasn't been seen.
    public static let defaultSerial = 7
    public static let defaultRegion = 2311

    public static func cdudn(region: Int) -> String { "SA_RINCON\(region)_X_#Svc\(region)-0-Token" }

    /// `id` is the bare id or a `spotify:track:…` URI.
    public static func track(
      id: String, serial: Int = defaultSerial, region: Int = defaultRegion, title: String? = nil,
      artist: String? = nil, album: String? = nil, artURL: URL? = nil
    ) -> PlayableItem {
      track(
        id: id, serial: serial, cdudn: cdudn(region: region), title: title, artist: artist,
        album: album, artURL: artURL)
    }

    public static func album(
      id: String, serial: Int = defaultSerial, region: Int = defaultRegion, title: String? = nil,
      artist: String? = nil, artURL: URL? = nil
    ) -> PlayableItem {
      album(id: id, serial: serial, cdudn: cdudn(region: region), title: title, artist: artist, artURL: artURL)
    }

    public static func playlist(
      id: String, serial: Int = defaultSerial, region: Int = defaultRegion, title: String? = nil,
      artURL: URL? = nil
    ) -> PlayableItem {
      playlist(id: id, serial: serial, cdudn: cdudn(region: region), title: title, artURL: artURL)
    }

    /// With the household's account (`nil` falls back to the defaults).
    public static func track(
      id: String, account: ServiceAccount?, title: String? = nil, artist: String? = nil,
      album: String? = nil, artURL: URL? = nil
    ) -> PlayableItem {
      track(
        id: id, serial: serial(account), cdudn: cdudn(account), title: title, artist: artist,
        album: album, artURL: artURL)
    }

    public static func album(
      id: String, account: ServiceAccount?, title: String? = nil, artist: String? = nil,
      artURL: URL? = nil
    ) -> PlayableItem {
      album(id: id, serial: serial(account), cdudn: cdudn(account), title: title, artist: artist, artURL: artURL)
    }

    public static func playlist(
      id: String, account: ServiceAccount?, title: String? = nil, artURL: URL? = nil
    ) -> PlayableItem {
      playlist(id: id, serial: serial(account), cdudn: cdudn(account), title: title, artURL: artURL)
    }

    static func serial(_ account: ServiceAccount?) -> Int { account?.serial ?? defaultSerial }

    static func cdudn(_ account: ServiceAccount?) -> String {
      account?.descriptor ?? cdudn(region: account?.serviceType ?? defaultRegion)
    }

    static func track(
      id: String, serial: Int, cdudn: String, title: String?, artist: String?, album: String?,
      artURL: URL?
    ) -> PlayableItem {
      let token = spotifyToken(kind: "track", id: id)
      return PlayableItem(
        uri: "x-sonos-spotify:\(token)?sid=\(serviceID)&flags=8224&sn=\(serial)",
        metadata: ServiceItems.didl(
          itemID: "00032020\(token)", parentID: "-1", isContainer: false,
          upnpClass: "object.item.audioItem.musicTrack", title: title, artist: artist,
          album: album, artURL: artURL, cdudn: cdudn))
    }

    static func album(
      id: String, serial: Int, cdudn: String, title: String?, artist: String?, artURL: URL?
    ) -> PlayableItem {
      let token = spotifyToken(kind: "album", id: id)
      return PlayableItem(
        uri: "x-rincon-cpcontainer:1004206c\(token)?sid=\(serviceID)&flags=8300&sn=\(serial)",
        metadata: ServiceItems.didl(
          itemID: "0004206c\(token)", parentID: "-1", isContainer: true,
          upnpClass: "object.container.album.musicAlbum", title: title, artist: artist,
          album: nil, artURL: artURL, cdudn: cdudn))
    }

    static func playlist(
      id: String, serial: Int, cdudn: String, title: String?, artURL: URL?
    ) -> PlayableItem {
      let token = spotifyToken(kind: "playlist", id: id)
      return PlayableItem(
        uri: "x-rincon-cpcontainer:1006206c\(token)?sid=\(serviceID)&flags=8300&sn=\(serial)",
        metadata: ServiceItems.didl(
          itemID: "1006206c\(token)", parentID: "10fe2664playlists", isContainer: true,
          upnpClass: "object.container.playlistContainer", title: title, artist: nil,
          album: nil, artURL: artURL, cdudn: cdudn))
    }

    static func spotifyToken(kind: String, id: String) -> String {
      let bare = id.hasPrefix("spotify:") ? String(id.split(separator: ":").last ?? "") : id
      return "spotify%3a\(kind)%3a\(bare)"
    }
  }

  /// A one-element DIDL-Lite document, unescaped (the SOAP layer escapes it once).
  static func didl(
    itemID: String, parentID: String, isContainer: Bool, upnpClass: String, title: String?,
    artist: String?, album: String?, artURL: URL?, cdudn: String
  ) -> String {
    let tag = isContainer ? "container" : "item"
    var body = "<dc:title>\(XMLEntities.encode(title ?? ""))</dc:title>"
    body += "<upnp:class>\(upnpClass)</upnp:class>"
    if let artist { body += "<dc:creator>\(XMLEntities.encode(artist))</dc:creator>" }
    if let album { body += "<upnp:album>\(XMLEntities.encode(album))</upnp:album>" }
    if let artURL {
      body += "<upnp:albumArtURI>\(XMLEntities.encode(artURL.absoluteString))</upnp:albumArtURI>"
    }
    body +=
      #"<desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">"#
      + "\(XMLEntities.encode(cdudn))</desc>"
    return DIDL.document(
      wrapping:
        #"<\#(tag) id="\#(itemID)" parentID="\#(parentID)" restricted="true">\#(body)</\#(tag)>"#)
  }
}
