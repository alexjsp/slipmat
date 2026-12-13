import Foundation
import Testing

@testable import SonosKit

func fixture(_ name: String) throws -> Data {
  let url = try #require(
    Bundle.module.url(forResource: name, withExtension: "xml", subdirectory: "Fixtures"))
  return try Data(contentsOf: url)
}

private let kitchenURL = URL(string: "http://10.10.10.20:1400")!

@Suite struct DIDLTests {
  func favourites() throws -> [DIDLEntry] {
    let out = try SOAPClient.parseResponse(fixture("BrowseFavourites"), status: 200, action: "Browse")
    return DIDL.parse(try #require(out["Result"]))
  }

  @Test func keepsResPercentEncodedAndEntityDecoded() throws {
    let entries = try favourites()
    #expect(entries.map(\.id) == ["FV:2/31", "FV:2/27"])
    #expect(
      entries[0].res
        == "x-rincon-cpcontainer:1006206clibraryplaylist%3ap.ODDB4sx0v5W?sid=204&flags=8300&sn=2")
    #expect(entries[1].res == "x-sonosapi-stream:s24940?sid=333&flags=8224&sn=19")
    #expect(entries[0].title == "Sunday's Chill Mix")
  }

  @Test func keepsResMDXMLEncoded() throws {
    let entries = try favourites()
    let resMD = try #require(entries[0].resMD)
    #expect(resMD.hasPrefix("&lt;DIDL-Lite"))
    #expect(resMD.contains("Sunday&amp;apos;s Chill Mix"))
    #expect(DIDL.cdudn(in: resMD) == "SA_RINCON52231_X_#Svc52231-0-Token")
    #expect(entries[1].resMD == nil)
  }

  @Test func aFavouritePutsItsResMDBackOnTheWireUnchanged() throws {
    let entry = try favourites()[0]
    let item = BrowseItem(entry: entry, baseURL: kitchenURL)
    let playable = try #require(item.playable)
    #expect(playable.metadata.hasPrefix("<DIDL-Lite"))
    #expect(
      SOAPArgument("EnqueuedURIMetaData", playable.metadata).encoded
        == "<EnqueuedURIMetaData>\(entry.resMD!)</EnqueuedURIMetaData>")
  }

  @Test func browseItemsResolveRelativeArtAgainstTheSpeaker() throws {
    let page = HouseholdEngine.browsePage(
      try SOAPClient.parseResponse(fixture("BrowseFavourites"), status: 200, action: "Browse"),
      baseURL: kitchenURL)
    #expect(page.totalMatches == 2)
    #expect(
      page.items[1].artURL?.absoluteString
        == "http://10.10.10.20:1400/getaa?s=1&u=x-sonosapi-stream%3as24940%3fsid%3d333")
    #expect(page.items[0].artURL?.host() == "is1-ssl.mzstatic.com")
    #expect(page.items[0].isContainer == false)
    #expect(page.items[0].upnpClass == "object.itemobject.item.sonos-favorite")
  }

  @Test func queueEntriesBecomeTracks() throws {
    let out = try SOAPClient.parseResponse(fixture("BrowseQueue"), status: 200, action: "Browse")
    let items = HouseholdEngine.queueItems(DIDL.parse(out["Result"]!), baseURL: kitchenURL)
    #expect(items.map(\.position) == [1, 2])
    #expect(items[0].track.uri == "x-sonos-http:librarytrack%3aa.1440913387.mp4?sid=204&flags=8232&sn=2")
    #expect(items[0].track.title == "A Comet Appears")
    #expect(items[0].track.artist == "The Shins")
    #expect(items[0].track.album == "Wincing the Night Away")
    #expect(items[0].track.duration == 201)
    #expect(
      items[0].track.artURL?.absoluteString
        == "http://10.10.10.20:1400/getaa?s=1&u=x-sonos-http%3alibrarytrack%253aa.1440913387.mp4%3fsid%3d204%26flags%3d8232%26sn%3d2"
    )
    #expect(items[1].track.title == "Sea Legs & Salt")
    #expect(items[1].track.uri == "x-sonosapi-hls-static:song:1440913395?sid=204&flags=8232&sn=2")
  }

  @Test func aQueueEntryWithoutResMDWrapsItsOwnElement() throws {
    let out = try SOAPClient.parseResponse(fixture("BrowseQueue"), status: 200, action: "Browse")
    let entry = try #require(DIDL.parse(out["Result"]!).first)
    let item = BrowseItem(entry: entry, baseURL: kitchenURL)
    #expect(item.metadata == DIDL.document(wrapping: entry.raw))
    #expect(entry.raw.hasPrefix(#"<item id="Q:0/1""#))
    #expect(entry.raw.hasSuffix("</item>"))
  }

  @Test func radioStreamContentBecomesTheTitle() {
    let didl =
      DIDL.documentOpen
      + #"<item id="-1" parentID="-1"><res>x-sonosapi-stream:s24940?sid=333</res><r:streamContent>Elbow - One Day Like This</r:streamContent><dc:title>BBC Radio 2</dc:title><upnp:class>object.item</upnp:class></item></DIDL-Lite>"#
    let track = Track(entry: DIDL.parse(didl).first, uri: nil, baseURL: nil)
    #expect(track?.title == "One Day Like This")
    #expect(track?.artist == "Elbow")
    #expect(track?.album == "BBC Radio 2")
  }
}

@Suite struct SOAPTests {
  @Test func faultsBecomeUPnPErrors() throws {
    #expect(throws: SonosError.upnp(code: 800, action: "AddURIToQueue")) {
      try SOAPClient.parseResponse(fixture("SOAPFault"), status: 500, action: "AddURIToQueue")
    }
    #expect(throws: SonosError.http(status: 404, action: "Play")) {
      try SOAPClient.parseResponse(Data(), status: 404, action: "Play")
    }
    #expect(throws: SonosError.invalidResponse("Play")) {
      try SOAPClient.parseResponse(Data("nonsense".utf8), status: 200, action: "Play")
    }
  }

  @Test func envelopeEscapesArgumentsOnce() {
    let envelope = SOAPClient.envelope(
      service: .avTransport, action: "AddURIToQueue",
      arguments: [
        .init("InstanceID", 0),
        .init("EnqueuedURI", "x-sonos-http:song%3a1440913395.mp4?sid=204&flags=8232&sn=2", isURI: true),
        .init("EnqueuedURIMetaData", #"<DIDL-Lite><item id="a&b"/></DIDL-Lite>"#),
        .init("EnqueueAsNext", true),
      ])
    #expect(envelope.contains(#"<u:AddURIToQueue xmlns:u="urn:schemas-upnp-org:service:AVTransport:1">"#))
    #expect(
      envelope.contains(
        "<EnqueuedURI>x-sonos-http:song%3a1440913395.mp4?sid=204&amp;flags=8232&amp;sn=2</EnqueuedURI>"))
    #expect(
      envelope.contains(
        "<EnqueuedURIMetaData>&lt;DIDL-Lite&gt;&lt;item id=&quot;a&amp;b&quot;/&gt;&lt;/DIDL-Lite&gt;</EnqueuedURIMetaData>"
      ))
    #expect(envelope.contains("<EnqueueAsNext>1</EnqueueAsNext>"))
  }

  @Test func uriArgumentsEncodeColonsAfterTheScheme() {
    #expect(
      SonosURIs.encodeForSOAP("x-sonosapi-hls-static:librarytrack:a.123?sid=204&sn=2")
        == "x-sonosapi-hls-static:librarytrack%3aa.123?sid=204&amp;sn=2")
    #expect(SonosURIs.encodeForSOAP("x-rincon:RINCON_1") == "x-rincon:RINCON_1")
    #expect(
      SonosURIs.encodeForSOAP("x-sonos-htastream:RINCON_1:spdif") == "x-sonos-htastream:RINCON_1:spdif")
  }
}

@Suite struct TopologyTests {
  func topology() throws -> Topology {
    let out = try SOAPClient.parseResponse(
      fixture("GetZoneGroupState"), status: 200, action: "GetZoneGroupState")
    let xml = try #require(out["ZoneGroupState"])
    return try #require(Topology.parse(xml))
  }

  @Test func foldsBondedDevicesIntoZonesAndSkipsBridges() throws {
    let topology = try topology()
    #expect(
      topology.zones.values.map(\.name).sorted() == [
        "Alex’s Office", "Bedroom", "Dining Room", "Duncan’s Office", "Kitchen", "Landing",
        "Living Room",
      ])
    let living = try #require(topology.zones["RINCON_949F3E144A1601400"])
    #expect(living.bondedDeviceCount == 4)
    #expect(living.isHomeTheater)
    #expect(living.baseURL.absoluteString == "http://10.10.10.150:1400")

    let bedroom = try #require(topology.zones["RINCON_7828CA106FEC01400"])
    #expect(bedroom.bondedDeviceCount == 2)
    #expect(!bedroom.isHomeTheater)
    #expect(topology.zones["RINCON_7828CA0BED0001400"] == nil)
    #expect(topology.zones["RINCON_B00570000000001400"] == nil)
    #expect(topology.zones["RINCON_542A1BD2C55001400"]?.bondedDeviceCount == 1)
  }

  @Test func groupsListCoordinatorFirstThenMembersByName() throws {
    let topology = try topology()
    #expect(topology.groups.count == 6)
    let kitchen = try #require(topology.group("RINCON_5CAAFD9DD59001400"))
    #expect(kitchen.memberZoneIDs == ["RINCON_5CAAFD9DD59001400", "RINCON_5CAAFD0C816201400"])
    #expect(topology.group(containing: "RINCON_5CAAFD0C816201400")?.coordinatorZoneID == kitchen.coordinatorZoneID)
  }

  @Test func aBondedPartnerCoordinatingBelongsToItsZone() throws {
    let topology = try topology()
    let duncan = try #require(topology.group("RINCON_804AF289CF7401400"))
    #expect(duncan.coordinatorDeviceID == "RINCON_804AF2PAIR001400")
    #expect(duncan.coordinatorURL.absoluteString == "http://10.10.10.181:1400")
    #expect(duncan.memberZoneIDs == ["RINCON_804AF289CF7401400"])
  }

  @Test func optimisticJoinAndLeave() throws {
    var topology = try topology()
    let kitchen = "RINCON_5CAAFD9DD59001400"
    let dining = "RINCON_5CAAFD0C816201400"
    let office = "RINCON_542A1BD2C55001400"
    HouseholdEngine.move(office, into: kitchen, topology: &topology)
    #expect(topology.group(kitchen)?.memberZoneIDs == [kitchen, office, dining])
    #expect(topology.group(office) == nil)

    HouseholdEngine.detach(kitchen, topology: &topology)
    #expect(topology.group(office)?.memberZoneIDs == [office, dining])
    #expect(topology.group(kitchen)?.memberZoneIDs == [kitchen])
  }

  @Test func locationsCoverEveryVisibleSpeaker() throws {
    let locations = try topology().locations
    #expect(locations.count == 7)
    #expect(locations.contains(SpeakerLocation(uuid: "RINCON_542A1BD2C55001400", baseURL: URL(string: "http://10.10.10.170:1400")!)))
  }
}

@Suite struct EventTests {
  @Test func avTransportLastChange() throws {
    let properties = GENA.properties(try fixture("NotifyAVTransport"))
    let values = GENA.lastChange(try #require(properties["LastChange"]))
    #expect(values["TransportState"] == "PLAYING")
    #expect(values["AVTransportURI"] == "x-rincon-queue:RINCON_5CAAFD9DD59001400#0")
    #expect(values["NextTrackURI"] == "x-sonosapi-hls-static:song:1440913395?sid=204&flags=8232&sn=2")

    var runtime = GroupRuntime()
    let moved = HouseholdEngine.applyAVTransport(values, to: &runtime, baseURL: kitchenURL)
    #expect(moved)
    #expect(runtime.transportState == .playing)
    #expect(runtime.playMode == .shuffleNoRepeat)
    #expect(runtime.crossfade)
    #expect(runtime.queueTrackNumber == 1)
    #expect(runtime.position == 0)
    #expect(runtime.track?.title == "A Comet Appears")
    #expect(runtime.track?.duration == 201)
    #expect(runtime.track?.artURL?.host() == "10.10.10.20")
    #expect(SonosURIs.classify(transportURI: runtime.transportURI, trackURI: runtime.trackURI) == .queue)

    // The same track again (Sonos re-sends metadata on pause) doesn't reset the position.
    runtime.position = 42
    let again = HouseholdEngine.applyAVTransport(
      ["CurrentTrackURI": runtime.trackURI!, "CurrentTrackMetaData": values["CurrentTrackMetaData"]!],
      to: &runtime, baseURL: kitchenURL)
    #expect(!again)
    #expect(runtime.position == 42)
  }

  @Test func renderingControlKeepsOnlyTheMasterChannel() throws {
    let properties = GENA.properties(try fixture("NotifyRenderingControl"))
    let values = GENA.lastChange(try #require(properties["LastChange"]))
    #expect(values["Volume"] == "23")
    #expect(values["Mute"] == "1")
  }

  @Test func groupRenderingControlProperties() throws {
    let properties = GENA.properties(try fixture("NotifyGroupRenderingControl"))
    #expect(properties["GroupVolume"] == "31")
    #expect(properties["GroupMute"] == "0")
  }

  @Test func notifyRequestsAreParsedWhenComplete() throws {
    let body = "<e:propertyset/>"
    let head =
      "NOTIFY /RINCON_1/AVTransport HTTP/1.1\r\nHOST: 10.0.0.2:4000\r\nCONTENT-TYPE: text/xml\r\n"
      + "SID: uuid:RINCON_1_sub0000001\r\nCONTENT-LENGTH: \(body.utf8.count)\r\n\r\n"
    #expect(EventServer.parseRequest(Data((head + "<e:prop").utf8)) == nil)
    let request = try #require(EventServer.parseRequest(Data((head + body).utf8)))
    #expect(request.method == "NOTIFY")
    #expect(request.headers["sid"] == "uuid:RINCON_1_sub0000001")
    #expect(String(decoding: request.body, as: UTF8.self) == body)

    let notification = EventNotification(path: request.path, sid: nil, body: request.body)
    #expect(notification.target?.deviceID == "RINCON_1")
    #expect(notification.target?.service == .avTransport)
  }
}

@Suite struct URITests {
  @Test(arguments: [
    ("x-rincon-queue:RINCON_1#0", "x-sonos-http:librarytrack%3aa.1.mp4?sid=204", PlaybackKind.queue),
    ("x-rincon-queue:RINCON_1#0", "x-sonosapi-hls-static:song:1?sid=204", .queue),
    ("x-sonos-htastream:RINCON_1:spdif", "x-sonos-htastream:RINCON_1:spdif", .tv),
    ("x-rincon-queue:RINCON_1#0", "x-sonos-htastream:RINCON_1:spdif", .tv),
    ("x-rincon-stream:RINCON_1", "x-rincon-stream:RINCON_1", .lineIn),
    ("x-sonosapi-stream:s24940?sid=333", "x-sonosapi-stream:s24940?sid=333", .stream),
    ("x-sonosapi-radio:ra%3a123?sid=204", nil, .stream),
    ("x-rincon-mp3radio:http://example.com/stream", nil, .stream),
    (nil, nil, .idle),
    ("", "", .idle),
    ("x-sonos-http:song%3a1.mp4?sid=204", nil, .unknown),
  ] as [(String?, String?, PlaybackKind)])
  func classify(transport: String?, track: String?, expected: PlaybackKind) {
    #expect(SonosURIs.classify(transportURI: transport, trackURI: track) == expected)
  }

  @Test func queueAndFollowURIs() {
    #expect(SonosURIs.queueURI(coordinator: "RINCON_1") == "x-rincon-queue:RINCON_1#0")
    #expect(SonosURIs.isOwnQueue("x-rincon-queue:RINCON_1#7", coordinator: "RINCON_1"))
    #expect(!SonosURIs.isOwnQueue("x-rincon-queue:RINCON_2#0", coordinator: "RINCON_1"))
    #expect(SonosURIs.followURI(coordinator: "RINCON_1") == "x-rincon:RINCON_1")
    #expect(SonosURIs.isFollower("x-rincon:RINCON_1"))
    #expect(!SonosURIs.isFollower("x-rincon-queue:RINCON_1#0"))
  }

  @Test func accountSerial() {
    #expect(SonosURIs.accountSerial(in: "x-sonos-http:song%3a1.mp4?sid=204&flags=8232&sn=2", serviceID: 204) == 2)
    #expect(SonosURIs.accountSerial(in: "x-sonosapi-stream:s1?sid=333&flags=8224&sn=19", serviceID: 204) == nil)
    #expect(SonosURIs.accountSerial(in: "x-rincon-cpcontainer:1006206cplaylist%3apl.1?sid=204&amp;flags=8300&amp;sn=5", serviceID: 204) == 5)
  }

  @Test func appleMusicSong() {
    #expect(SonosURIs.appleMusicSong(in: "x-sonos-http:song%3a611171963.mp4?sid=204&flags=8232&sn=2") == .catalog("611171963"))
    #expect(SonosURIs.appleMusicSong(in: "x-sonosapi-hls-static:song%3a611171963?sid=204&flags=8232&sn=1") == .catalog("611171963"))
    #expect(
      SonosURIs.appleMusicSong(in: "x-sonos-http:librarytrack%3ai.zQD3PcXGxK0.mp4?sid=204&amp;flags=8232&amp;sn=2")
        == .library("i.zQD3PcXGxK0"))
    #expect(
      SonosURIs.appleMusicSong(in: "x-sonos-http:librarytrack%3aa.1721023806.mp4?sid=204&flags=8232&sn=2")
        == .catalog("1721023806"))
    #expect(SonosURIs.appleMusicSong(in: "x-sonos-spotify:spotify%3atrack%3a1?sid=12&flags=8224&sn=3") == nil)
    #expect(SonosURIs.appleMusicSong(in: "x-file-cifs://nas/music/song:1.mp3") == nil)
  }

  @Test func containerURIs() {
    #expect(SonosURIs.savedQueueURI(objectID: "SQ:12") == "file:///jffs/settings/savedqueues.rsq#12")
    #expect(SonosURIs.savedQueueURI(objectID: "SQ:") == nil)
    #expect(SonosURIs.savedQueueURI(objectID: "A:ALBUM/x") == nil)
    #expect(
      SonosURIs.libraryContainerURI(deviceID: "RINCON_1", objectID: "A:ALBUM/Some%20Album")
        == "x-rincon-playlist:RINCON_1#A:ALBUM/Some%20Album")
  }

  @Test func learnsAServiceAccountFromItsItems() {
    let favourite = ServiceItems.Spotify.playlist(id: "37i9dQZF1DXcBWIGoYBM5M", serial: 3, region: 3079)
    let account = ServiceAccount.learn(
      serviceID: 9,
      from: [
        ("x-sonos-http:song%3a1.mp4?sid=204&flags=8232&sn=2", nil),
        ("x-sonos-spotify:spotify%3atrack%3a1?sid=9&flags=8224&sn=3", nil),
        (favourite.uri, XMLEntities.encode(favourite.metadata)),
      ])
    #expect(account == ServiceAccount(serviceID: 9, serial: 3, descriptor: "SA_RINCON3079_X_#Svc3079-0-Token"))
    #expect(account?.serviceType == 3079)
    #expect(ServiceAccount.learn(serviceID: 9, from: [("x-file-cifs://nas/a.flac", nil)]) == nil)
  }

  @Test func time() {
    #expect(SonosTime.parse("0:03:21") == 201)
    #expect(SonosTime.parse("1:00:00") == 3600)
    #expect(SonosTime.parse("NOT_IMPLEMENTED") == nil)
    #expect(SonosTime.format(201.7) == "0:03:21")
  }

  @Test func manualHosts() {
    #expect(SpeakerLocation(host: "10.0.0.5")?.baseURL.absoluteString == "http://10.0.0.5:1400")
    #expect(SpeakerLocation(host: " 10.0.0.5:1401 ")?.baseURL.absoluteString == "http://10.0.0.5:1401")
    #expect(
      SpeakerLocation(host: "http://10.0.0.5:1400/xml/device_description.xml")?.baseURL.absoluteString
        == "http://10.0.0.5:1400")
  }

  @Test func bonjourTXTRecord() {
    let location = SonosDiscovery.location(
      txt: [
        "location": "http://10.10.10.170:1400/xml/device_description.xml",
        "uuid": "RINCON_542A1BD2C55001400", "hhid": "Sonos_abc",
      ], serviceName: "RINCON_542A1BD2C55001400@Alex’s Office")
    #expect(location?.baseURL.absoluteString == "http://10.10.10.170:1400")
    #expect(location?.uuid == "RINCON_542A1BD2C55001400")
    #expect(location?.householdID == "Sonos_abc")
  }
}

@Suite struct ServiceItemTests {
  @Test func appleMusicSong() throws {
    let item = ServiceItems.AppleMusic.song(
      id: "1440913395", serial: 2, title: "Sea Legs & Salt", artist: "Coastal Drift")
    #expect(item.uri == "x-sonos-http:song%3a1440913395.mp4?sid=204&flags=8232&sn=2")
    let entry = try #require(DIDL.parse(item.metadata).first)
    #expect(entry.id == "10032020song%3a1440913395")
    #expect(entry.upnpClass == "object.item.audioItem.musicTrack")
    #expect(entry.title == "Sea Legs & Salt")
    #expect(entry.creator == "Coastal Drift")
    #expect(!entry.isContainer)
    #expect(DIDL.cdudn(in: item.metadata) == "SA_RINCON52231_X_#Svc52231-0-Token")
  }

  @Test func appleMusicContainers() throws {
    let album = ServiceItems.AppleMusic.album(id: "1440913387", serial: 2, title: "Shoreline")
    #expect(album.uri == "x-rincon-cpcontainer:1004206calbum%3a1440913387?sid=204&flags=8300&sn=2")
    #expect(DIDL.parse(album.metadata).first?.id == "1004206calbum%3a1440913387")
    #expect(DIDL.parse(album.metadata).first?.isContainer == true)

    let playlist = ServiceItems.AppleMusic.playlist(id: "pl.f4d106fed2bd41149aaacabb233eb5eb", serial: 3)
    #expect(
      playlist.uri
        == "x-rincon-cpcontainer:1006206cplaylist%3apl.f4d106fed2bd41149aaacabb233eb5eb?sid=204&flags=8300&sn=3")
    #expect(DIDL.parse(playlist.metadata).first?.upnpClass == "object.container.playlistContainer")
    #expect(SonosURIs.isContainer(playlist.uri))

    let library = ServiceItems.AppleMusic.libraryPlaylist(id: "p.ODDB4sx0v5W", serial: 2)
    #expect(library.uri == "x-rincon-cpcontainer:1006206clibraryplaylist%3ap.ODDB4sx0v5W?sid=204&flags=8300&sn=2")
  }

  @Test func spotify() throws {
    let track = ServiceItems.Spotify.track(id: "spotify:track:4uLU6hMCjMI75M1A2tKUQC")
    #expect(track.uri == "x-sonos-spotify:spotify%3atrack%3a4uLU6hMCjMI75M1A2tKUQC?sid=9&flags=8224&sn=7")
    #expect(DIDL.parse(track.metadata).first?.id == "00032020spotify%3atrack%3a4uLU6hMCjMI75M1A2tKUQC")
    #expect(DIDL.cdudn(in: track.metadata) == "SA_RINCON2311_X_#Svc2311-0-Token")

    let album = ServiceItems.Spotify.album(id: "1A2GTWGtFfWp7KSQTwWOyo", serial: 3, region: 3079)
    #expect(album.uri == "x-rincon-cpcontainer:1004206cspotify%3aalbum%3a1A2GTWGtFfWp7KSQTwWOyo?sid=9&flags=8300&sn=3")
    #expect(DIDL.cdudn(in: album.metadata) == "SA_RINCON3079_X_#Svc3079-0-Token")

    let playlist = ServiceItems.Spotify.playlist(id: "37i9dQZF1DXcBWIGoYBM5M")
    #expect(playlist.uri == "x-rincon-cpcontainer:1006206cspotify%3aplaylist%3a37i9dQZF1DXcBWIGoYBM5M?sid=9&flags=8300&sn=7")

    // The household's own account, descriptor and all.
    let account = ServiceAccount(serviceID: 9, serial: 4, descriptor: "SA_RINCON3079_X_#Svc3079-0-Token")
    let mine = ServiceItems.Spotify.track(id: "4uLU6hMCjMI75M1A2tKUQC", account: account)
    #expect(mine.uri.hasSuffix("sn=4"))
    #expect(DIDL.cdudn(in: mine.metadata) == "SA_RINCON3079_X_#Svc3079-0-Token")
    let unknown = ServiceItems.Spotify.album(id: "1A2GTWGtFfWp7KSQTwWOyo", account: nil)
    #expect(unknown.uri.hasSuffix("sn=7"))
    #expect(DIDL.cdudn(in: unknown.metadata) == "SA_RINCON2311_X_#Svc2311-0-Token")
  }

  @Test func xmlEntitiesRoundTrip() {
    let raw = #"Tom & Jerry's "<Best>""#
    #expect(XMLEntities.encode(raw) == "Tom &amp; Jerry&apos;s &quot;&lt;Best&gt;&quot;")
    #expect(XMLEntities.decode(XMLEntities.encode(raw)) == raw)
    #expect(XMLEntities.decode("&amp;lt;") == "&lt;")
    #expect(XMLEntities.decode("caf&#233; &#x2019;") == "café ’")
  }
}

@Suite struct PositionSmoothingTests {
  let smooth = HouseholdEngine.smoothedPosition

  @Test func keepsTheRunningClockWhenItFitsTheReport() {
    // The speaker truncates, so 42.6s of play reads as 42.
    #expect(smooth(42, 42.6) == 42.6)
  }

  @Test func nudgesTheClockIntoTheReportedSecond() {
    #expect(smooth(42, 41.7) == 42)
    #expect(smooth(42, 43.4) == 42.99)
  }

  @Test func takesTheReportAfterASeekOrWithoutAClock() {
    #expect(smooth(120, 42.6) == 120)
    #expect(smooth(10, 42.6) == 10)
    #expect(smooth(42, nil) == 42)
  }
}
