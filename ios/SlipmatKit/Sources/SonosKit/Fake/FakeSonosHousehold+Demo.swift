import Foundation

extension FakeSonosHousehold {
  /// The household previews and tests start from, mirroring the server's fake:
  ///
  /// - **Kitchen + Dining Room**, grouped (Kitchen coordinates), playing "Sunday Morning" from the
  ///   queue, on track 2 at 1:34.
  /// - **Living Room**, a home-theatre soundbar with sub and surrounds, on TV audio.
  /// - **Bedroom**, idle with an empty queue.
  /// - Favourites (`FV:2`): a radio station, an Apple Music playlist, an Apple Music album.
  /// - Sonos playlists (`SQ:`), and a small music library under `A:` (`A:ARTIST`, `A:ALBUM`,
  ///   `A:GENRE`, `A:TRACKS`).
  ///
  /// Every name is invented. Artwork is `picsum.photos`, seeded so it is stable.
  public static func demo(clock: @escaping @Sendable () -> Date = { Date() }) -> FakeSonosHousehold {
    let house = FakeSonosHousehold(householdID: "Sonos_FakeDemoHousehold", clock: clock)
    house.addZone(id: ZoneID.bedroom, name: "Bedroom", volume: 12)
    house.addZone(id: ZoneID.diningRoom, name: "Dining Room", volume: 24)
    house.addZone(id: ZoneID.kitchen, name: "Kitchen", volume: 32)
    house.addZone(
      id: ZoneID.livingRoom, name: "Living Room", volume: 18, bondedDeviceCount: 4,
      isHomeTheater: true)
    house.setGroup(coordinator: ZoneID.kitchen, members: [ZoneID.kitchen, ZoneID.diningRoom])

    let library = Demo.library
    for (id, items) in library.browse { house.setBrowse(id, items) }
    for (uri, tracks) in library.containers { house.setContainer(uri, tracks: tracks) }

    house.setQueue(Demo.playlists[0].tracks.map(\.track), for: ZoneID.kitchen)
    house.setPlayingQueue(group: ZoneID.kitchen, trackNumber: 2, position: 94)
    house.setPlayingDirect(
      group: ZoneID.livingRoom, uri: "x-sonos-htastream:\(ZoneID.livingRoom):spdif",
      track: Track(uri: "x-sonos-htastream:\(ZoneID.livingRoom):spdif", title: "TV"))
    house.clearCalls()
    return house
  }

  enum Demo {
    struct DemoTrack {
      var title: String
      var artist: String
      var album: String
      var genre: String
      var number: Int
      var duration: TimeInterval

      var uri: String {
        let path = "\(artist)/\(album)/\(String(format: "%02d", number)) \(title).flac"
        return "x-file-cifs://nas/Music/"
          + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path)
      }
      var artURL: URL { Demo.art(album) }
      var track: Track {
        Track(uri: uri, title: title, artist: artist, album: album, artURL: artURL, duration: duration)
      }
      func browseItem(id: String, parentID: String) -> BrowseItem {
        let element =
          #"<item id="\#(XMLEntities.encode(id))" parentID="\#(XMLEntities.encode(parentID))" restricted="true">"#
          + #"<res protocolInfo="x-file-cifs:*:audio/flac:*" duration="\#(SonosTime.format(duration))">\#(XMLEntities.encode(uri))</res>"#
          + "<dc:title>\(XMLEntities.encode(title))</dc:title>"
          + "<upnp:class>object.item.audioItem.musicTrack</upnp:class>"
          + "<dc:creator>\(XMLEntities.encode(artist))</dc:creator>"
          + "<upnp:album>\(XMLEntities.encode(album))</upnp:album>"
          + "<upnp:albumArtURI>\(XMLEntities.encode(artURL.absoluteString))</upnp:albumArtURI></item>"
        return BrowseItem(
          id: id, parentID: parentID, title: title, subtitle: artist, artURL: artURL, uri: uri,
          upnpClass: "object.item.audioItem.musicTrack", isContainer: false,
          metadata: DIDL.document(wrapping: element))
      }
    }

    static func art(_ seed: String) -> URL {
      let slug = seed.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
      return URL(string: "https://picsum.photos/seed/\(slug)/600")!
    }

    static let albums: [(artist: String, album: String, genre: String, tracks: [(String, TimeInterval)])] = [
      ("The Hollow Pines", "Kettle Weather", "Folk", [
        ("Slow Light", 212), ("Paper Boats", 198), ("Kettle Weather", 251), ("Frost Hollow", 187),
      ]),
      ("June Arbour", "Second Breakfast", "Indie", [
        ("Marmalade Sky", 244), ("Crossword", 205), ("Toast & Honey", 176), ("Sunday Papers", 233),
      ]),
      ("Field Notes", "Open Windows", "Indie", [
        ("Open Windows", 229), ("Window Box", 191), ("Allotment", 264),
      ]),
      ("Mara Quill", "Lie In", "Folk", [("Late Riser", 238), ("Duvet Day", 201), ("Lamplight", 255)]),
      ("Coastal Drift", "Shoreline", "Electronic", [
        ("Low Tide", 301), ("Halfway Home", 276), ("Sea Glass", 289),
      ]),
      ("Velvet Static", "Afterglow", "Electronic", [("Neon Rain", 262), ("Afterglow", 318)]),
      ("Ella Vance Trio", "After Hours", "Jazz", [
        ("Corkscrew", 284), ("Velvet Hour", 342), ("Blue Room", 297),
      ]),
    ]

    static let allTracks: [DemoTrack] = albums.flatMap { album in
      album.tracks.enumerated().map { index, track in
        DemoTrack(
          title: track.0, artist: album.artist, album: album.album, genre: album.genre,
          number: index + 1, duration: track.1)
      }
    }

    static func tracks(_ titles: [String]) -> [DemoTrack] {
      titles.compactMap { title in allTracks.first { $0.title == title } }
    }

    static let playlists: [(id: String, title: String, tracks: [DemoTrack])] = [
      ("SQ:1", "Sunday Morning", tracks([
        "Slow Light", "Marmalade Sky", "Open Windows", "Paper Boats", "Late Riser", "Crossword",
        "Window Box", "Duvet Day",
      ])),
      ("SQ:2", "Chill Out", tracks(["Low Tide", "Neon Rain", "Halfway Home", "Sea Glass"])),
      ("SQ:3", "Dinner Party", tracks(["Corkscrew", "Velvet Hour", "Blue Room", "Toast & Honey"])),
    ]

    static let radioURI = "x-sonosapi-stream:s1000?sid=254&flags=8224&sn=0"
    static let applePlaylist = ServiceItems.AppleMusic.playlist(
      id: "pl.f4d106fed2bd41149aaacabb233eb5eb", serial: 2, title: "Late Night Jazz",
      artURL: art("Late Night Jazz"))
    static let appleAlbum = ServiceItems.AppleMusic.album(
      id: "1440913387", serial: 2, title: "Shoreline", artist: "Coastal Drift",
      artURL: art("Shoreline"))

    static var library: (browse: [String: [BrowseItem]], containers: [String: [Track]]) {
      var browse: [String: [BrowseItem]] = [:]
      var containers: [String: [Track]] = [:]

      func container(
        id: String, parentID: String, title: String, subtitle: String?, upnpClass: String,
        uri: String?, art: URL?
      ) -> BrowseItem {
        var element =
          #"<container id="\#(XMLEntities.encode(id))" parentID="\#(XMLEntities.encode(parentID))" restricted="true">"#
        if let uri { element += #"<res protocolInfo="x-rincon-playlist:*:*:*">\#(XMLEntities.encode(uri))</res>"# }
        element += "<dc:title>\(XMLEntities.encode(title))</dc:title><upnp:class>\(upnpClass)</upnp:class></container>"
        return BrowseItem(
          id: id, parentID: parentID, title: title, subtitle: subtitle, artURL: art, uri: uri,
          upnpClass: upnpClass, isContainer: true,
          metadata: uri == nil ? nil : DIDL.document(wrapping: element))
      }

      func albumURI(_ id: String) -> String {
        "x-rincon-playlist:\(ZoneID.kitchen)#"
          + (id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id)
      }

      // Favourites.
      let radioMetadata = DIDL.document(
        wrapping:
          #"<item id="F00092020s1000" parentID="F00082064y1%3apopular" restricted="true"><dc:title>Riverside Radio</dc:title><upnp:class>object.item.audioItem.audioBroadcast</upnp:class><desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">SA_RINCON65031_</desc></item>"#
      )
      browse["FV:2"] = [
        BrowseItem(
          id: "FV:2/1", parentID: "FV:2", title: "Riverside Radio", subtitle: "Internet radio",
          artURL: art("Riverside Radio"), uri: radioURI, resMD: XMLEntities.encode(radioMetadata),
          upnpClass: "object.itemobject.item.sonos-favorite", isContainer: false,
          metadata: radioMetadata),
        BrowseItem(
          id: "FV:2/2", parentID: "FV:2", title: "Late Night Jazz", subtitle: "Apple Music",
          artURL: art("Late Night Jazz"), uri: applePlaylist.uri,
          resMD: XMLEntities.encode(applePlaylist.metadata),
          upnpClass: "object.itemobject.item.sonos-favorite", isContainer: false,
          metadata: applePlaylist.metadata),
        BrowseItem(
          id: "FV:2/3", parentID: "FV:2", title: "Shoreline", subtitle: "Coastal Drift",
          artURL: art("Shoreline"), uri: appleAlbum.uri, resMD: XMLEntities.encode(appleAlbum.metadata),
          upnpClass: "object.itemobject.item.sonos-favorite", isContainer: false,
          metadata: appleAlbum.metadata),
      ]
      containers[applePlaylist.uri] = tracks(["Corkscrew", "Velvet Hour", "Blue Room", "Neon Rain"])
        .enumerated().map { index, track in
          var service = track.track
          service.uri = "x-sonosapi-hls-static:song:\(1_440_000_100 + index)?sid=204&flags=8232&sn=2"
          return service
        }
      containers[appleAlbum.uri] = tracks(["Low Tide", "Halfway Home", "Sea Glass"]).map(\.track)

      // Sonos playlists.
      browse["SQ:"] = playlists.map { playlist in
        let number = playlist.id.dropFirst(3)
        let uri = "file:///jffs/settings/savedqueues.rsq#\(number)"
        containers[uri] = playlist.tracks.map(\.track)
        browse[playlist.id] = playlist.tracks.enumerated().map { index, track in
          track.browseItem(id: "\(playlist.id)/\(index)", parentID: playlist.id)
        }
        return container(
          id: playlist.id, parentID: "SQ:", title: playlist.title,
          subtitle: "\(playlist.tracks.count) tracks", upnpClass: "object.container.playlistContainer",
          uri: uri, art: playlist.tracks.first?.artURL)
      }

      // Library.
      browse["A:"] = [
        container(id: "A:ARTIST", parentID: "A:", title: "Artists", subtitle: nil, upnpClass: "object.container", uri: nil, art: nil),
        container(id: "A:ALBUM", parentID: "A:", title: "Albums", subtitle: nil, upnpClass: "object.container", uri: nil, art: nil),
        container(id: "A:GENRE", parentID: "A:", title: "Genres", subtitle: nil, upnpClass: "object.container", uri: nil, art: nil),
        container(id: "A:TRACKS", parentID: "A:", title: "Tracks", subtitle: nil, upnpClass: "object.container", uri: nil, art: nil),
      ]

      func albumItem(id: String, parentID: String, album: (artist: String, album: String)) -> BrowseItem {
        let uri = albumURI(id)
        let tracks = allTracks.filter { $0.album == album.album }
        containers[uri] = tracks.map(\.track)
        browse[id] = tracks.map { $0.browseItem(id: "\(id)/\($0.number)", parentID: id) }
        return container(
          id: id, parentID: parentID, title: album.album, subtitle: album.artist,
          upnpClass: "object.container.album.musicAlbum", uri: uri, art: art(album.album))
      }

      browse["A:ALBUM"] = albums.sorted { $0.album < $1.album }.map {
        albumItem(id: "A:ALBUM/\($0.album)", parentID: "A:ALBUM", album: ($0.artist, $0.album))
      }

      let artists = Array(Set(albums.map(\.artist))).sorted()
      browse["A:ARTIST"] = artists.map { artist in
        let id = "A:ARTIST/\(artist)"
        containers[albumURI(id)] = allTracks.filter { $0.artist == artist }.map(\.track)
        browse[id] = albums.filter { $0.artist == artist }.map {
          albumItem(id: "\(id)/\($0.album)", parentID: id, album: ($0.artist, $0.album))
        }
        return container(
          id: id, parentID: "A:ARTIST", title: artist, subtitle: nil,
          upnpClass: "object.container.person.musicArtist", uri: albumURI(id),
          art: art(albums.first { $0.artist == artist }!.album))
      }

      let genres = Array(Set(albums.map(\.genre))).sorted()
      browse["A:GENRE"] = genres.map { genre in
        let id = "A:GENRE/\(genre)"
        containers[albumURI(id)] = allTracks.filter { $0.genre == genre }.map(\.track)
        let genreArtists = Array(Set(albums.filter { $0.genre == genre }.map(\.artist))).sorted()
        browse[id] = genreArtists.map { artist in
          let artistID = "\(id)/\(artist)"
          containers[albumURI(artistID)] = allTracks.filter { $0.artist == artist && $0.genre == genre }
            .map(\.track)
          browse[artistID] = albums.filter { $0.artist == artist }.map {
            albumItem(id: "\(artistID)/\($0.album)", parentID: artistID, album: ($0.artist, $0.album))
          }
          return container(
            id: artistID, parentID: id, title: artist, subtitle: nil,
            upnpClass: "object.container.person.musicArtist", uri: albumURI(artistID), art: nil)
        }
        return container(
          id: id, parentID: "A:GENRE", title: genre, subtitle: nil,
          upnpClass: "object.container.genre.musicGenre", uri: albumURI(id), art: nil)
      }

      browse["A:TRACKS"] = allTracks.sorted { $0.title < $1.title }.enumerated().map {
        $0.element.browseItem(id: "A:TRACKS/\($0.offset)", parentID: "A:TRACKS")
      }
      return (browse, containers)
    }
  }
}
