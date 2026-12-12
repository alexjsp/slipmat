import Foundation
import SonosKit
import Testing

@testable import SlipmatCore

private let kitchen = PresetZone(zoneId: Zones.kitchen, zoneName: "Kitchen", volume: 30, isCoordinator: true)
private let dining = PresetZone(zoneId: Zones.diningRoom, zoneName: "Dining Room", volume: 25)
private let bedroom = PresetZone(zoneId: Zones.bedroom, zoneName: "Bedroom", volume: 15)
private let living = PresetZone(zoneId: Zones.livingRoom, zoneName: "Living Room", volume: 40)

private func housePreset(
  zones: [PresetZone] = [kitchen, bedroom], sources: [PresetSource] = [source("SQ:2")],
  rules: [PresetRule] = [], shuffle: Bool = false, repeatAll: Bool = false, dedupe: Bool = true,
  pauseOthers: Bool = false, shrink: PresetShrink? = nil
) -> Preset {
  makePreset(
    zones: zones, sources: sources, rules: rules, shuffle: shuffle, repeatAll: repeatAll,
    dedupe: dedupe, pauseOthers: pauseOthers, shrink: shrink)
}

private func activator(_ house: FakeSonosHousehold, random: Double = 0) -> PresetActivator {
  PresetActivator(household: house, random: { random })
}

private final class ProgressLog: @unchecked Sendable {
  private let lock = NSLock()
  private var events: [ActivationProgress] = []
  func append(_ event: ActivationProgress) { lock.withLock { events.append(event) } }
  var all: [ActivationProgress] { lock.withLock { events } }
}

@Suite struct SourceResolverTests {
  let house = FakeSonosHousehold.demo()
  var resolver: SourceResolver { SourceResolver(household: house) }

  @Test func handsASonosPlaylistOverAsOneContainer() async throws {
    let resolved = try await resolver.resolve(source("SQ:2"))
    guard case .container(let item) = resolved.mode else { Issue.record("not a container"); return }
    #expect(item.uri == "file:///jffs/settings/savedqueues.rsq#2")
    #expect(DIDL.parse(item.metadata).first?.id == "SQ:2")
    #expect(resolved.trackCount == 4)
  }

  @Test func handsALibraryAlbumOverByItsContainerURI() async throws {
    let resolved = try await resolver.resolve(source("A:ALBUM/Shoreline", .libraryContainer))
    guard case .container(let item) = resolved.mode else { Issue.record("not a container"); return }
    // Exactly the res Sonos gives the album.
    let described = try #require(await house.browseMetadata("A:ALBUM/Shoreline"))
    #expect(item.uri.hasPrefix("x-rincon-playlist:\(Zones.kitchen)#"))
    #expect(item.uri == described.uri)
    #expect(resolved.trackCount == 3)
  }

  @Test func handsAGenreOverWholeThoughItHoldsArtistsNotTracks() async throws {
    let resolved = try await resolver.resolve(source("A:GENRE/Electronic", .libraryContainer))
    guard case .container(let item) = resolved.mode else { Issue.record("not a container"); return }
    #expect(item.uri.hasPrefix("x-rincon-playlist:"))
    #expect(resolved.trackCount == nil)
  }

  @Test func buildsTheContainerWhenSonosDoesNotDescribeIt() async throws {
    let house = FakeSonosHousehold()
    house.addZone(id: Zones.bedroom, name: "Bedroom")
    let track = FakeSonosHousehold.demo().queueSnapshot(for: Zones.kitchen)[0]
    house.setBrowse(
      "SQ:7",
      [BrowseItem(id: "SQ:7/0", title: track.title ?? "", uri: track.uri, upnpClass: "object.item.audioItem.musicTrack", isContainer: false)])
    house.setBrowse(
      "A:ALBUM/Some%20Album",
      [BrowseItem(id: "A:ALBUM/Some%20Album/1", title: "One", uri: track.uri, upnpClass: "object.item.audioItem.musicTrack", isContainer: false)])

    let playlist = try await SourceResolver(household: house).resolve(source("SQ:7", label: "Mine"))
    guard case .container(let saved) = playlist.mode else { Issue.record("not a container"); return }
    #expect(saved.uri == "file:///jffs/settings/savedqueues.rsq#7")
    let entry = try #require(DIDL.parse(saved.metadata).first)
    #expect(entry.id == "SQ:7")
    #expect(entry.title == "Mine")
    #expect(entry.upnpClass == "object.container.playlistContainer")

    let album = try await SourceResolver(household: house).resolve(
      source("A:ALBUM/Some%20Album", .libraryContainer))
    guard case .container(let library) = album.mode else { Issue.record("not a container"); return }
    #expect(library.uri == "x-rincon-playlist:\(Zones.bedroom)#A:ALBUM/Some%20Album")
    #expect(DIDL.parse(library.metadata).first?.upnpClass == "object.container.album.musicAlbum")
  }

  @Test func reportsAnEmptyPlaylist() async {
    house.setBrowse("SQ:9", [])
    await #expect(throws: SourceResolutionError.empty("Nothing")) {
      try await resolver.resolve(source("SQ:9", label: "Nothing"))
    }
  }

  @Test func playsARadioFavouriteAsAStream() async throws {
    let resolved = try await resolver.resolve(source("FV:2/1", .sonosFavorite))
    guard case .stream(let item) = resolved.mode else { Issue.record("not a stream"); return }
    #expect(item.uri.hasPrefix("x-sonosapi-stream:"))
  }

  @Test func handsAServiceFavouriteOverWhole() async throws {
    let resolved = try await resolver.resolve(source("FV:2/2", .sonosFavorite))
    guard case .container(let item) = resolved.mode else { Issue.record("not a container"); return }
    #expect(item.uri.hasPrefix("x-rincon-cpcontainer:"))
    #expect(resolved.trackCount == nil)
  }

  @Test func reportsAMissingFavourite() async {
    await #expect(throws: SourceResolutionError.favoriteMissing("FV:2/99")) {
      try await resolver.resolve(source("FV:2/99", .sonosFavorite))
    }
  }

  @Test func buildsAppleMusicItemsWithTheHouseholdsAccountSerial() async throws {
    let resolved = try await resolver.resolve(
      source("https://music.apple.com/gb/album/shoreline/1440913387", .serviceURL))
    guard case .container(let item) = resolved.mode else { Issue.record("not a container"); return }
    #expect(item.uri.contains("sid=204"))
    #expect(item.uri.hasSuffix("sn=2"))
  }

  @Test func needsAnAppleMusicAccountToHaveBeenSeen() async {
    let empty = FakeSonosHousehold()
    await #expect(throws: SourceResolutionError.serviceNotConnected("Apple Music")) {
      try await SourceResolver(household: empty).resolve(
        source("https://music.apple.com/gb/album/shoreline/1440913387", .serviceURL))
    }
  }

  @Test func buildsSpotifyItemsWithTheHouseholdsAccount() async throws {
    let favourite = ServiceItems.Spotify.playlist(
      id: "37i9dQZF1DXcBWIGoYBM5M", serial: 3, region: 3079, title: "Mine")
    house.setBrowse(
      "FV:2",
      [
        BrowseItem(
          id: "FV:2/1", title: "Mine", uri: favourite.uri, upnpClass: "object.itemobject.item.sonos-favorite",
          isContainer: false, metadata: favourite.metadata)
      ])
    house.clearCalls()
    let resolved = try await resolver.resolve(
      source("https://open.spotify.com/track/4uLU6hMCjMI75M1A2tKUQC", .serviceURL))
    guard case .tracks(let items) = resolved.mode else { Issue.record("not tracks"); return }
    let item = try #require(items.first)
    #expect(item.uri.hasPrefix("x-sonos-spotify:spotify%3atrack%3a"))
    #expect(item.uri.hasSuffix("sn=3"))
    #expect(item.metadata.contains("SA_RINCON3079_X_#Svc3079-0-Token"))
    // Read-only: nothing on a speaker changed.
    #expect(house.actions == ["serviceAccount"])
  }

  @Test func fallsBackToSpotifyDefaultsWithoutAnAccountSeen() async throws {
    let resolved = try await resolver.resolve(
      source("https://open.spotify.com/album/1A2GTWGtFfWp7KSQTwWOyo", .serviceURL))
    guard case .container(let item) = resolved.mode else { Issue.record("not a container"); return }
    #expect(item.uri.hasSuffix("sn=7"))
    #expect(item.metadata.contains("SA_RINCON2311_X_#Svc2311-0-Token"))
  }

  @Test func rejectsAnUnrecognisedLink() async {
    await #expect(throws: SourceResolutionError.unsupportedURL("https://example.com")) {
      try await resolver.resolve(source("https://example.com", .serviceURL))
    }
  }
}

@Suite struct PresetActivatorTests {
  @Test func groupsQueuesSetsVolumesAndPlays() async throws {
    let house = FakeSonosHousehold.demo()
    let outcome = try await activator(house).activate(housePreset(), blocklist: [])

    #expect(outcome.groupID == Zones.kitchen)
    #expect(outcome.warnings.isEmpty)
    let snapshot = house.currentSnapshot
    let group = try #require(snapshot.group(Zones.kitchen))
    #expect(Set(group.memberZoneIDs) == [Zones.kitchen, Zones.bedroom])
    #expect(group.transportState == .playing)
    #expect(group.playbackKind == .queue)
    #expect(group.playMode == .normal)
    #expect(group.queueTrackNumber == 1)
    #expect(house.queueSnapshot(for: Zones.kitchen).map(\.title) == ["Low Tide", "Neon Rain", "Halfway Home", "Sea Glass"])
    #expect(snapshot.zone(Zones.kitchen)?.volume == 30)
    #expect(snapshot.zone(Zones.bedroom)?.volume == 15)
    // The dining room was grouped with the kitchen and isn't in the preset.
    #expect(snapshot.group(containing: Zones.diningRoom)?.id == Zones.diningRoom)
  }

  @Test func setsVolumesAfterGroupingAndPlaysLast() async throws {
    let house = FakeSonosHousehold.demo()
    _ = try await activator(house).activate(housePreset(), blocklist: [])
    let actions = house.actions
    let lastGrouping = try #require(actions.lastIndex { $0 == "join" || $0 == "leave" })
    let firstVolume = try #require(actions.firstIndex(of: "setZoneVolume"))
    #expect(lastGrouping < firstVolume)
    #expect(actions.last == "playFromQueue")
  }

  @Test func leavesAGroupAloneWhenItIsAlreadyRight() async throws {
    let house = FakeSonosHousehold.demo()
    _ = try await activator(house).activate(housePreset(zones: [kitchen, dining]), blocklist: [])
    #expect(!house.actions.contains("join"))
    #expect(!house.actions.contains("leave"))
  }

  @Test func refusesBeforeTouchingASpeakerWhenNothingWillPlay() async throws {
    let house = FakeSonosHousehold.demo()
    await #expect(throws: ActivationError.self) {
      try await activator(house).activate(
        housePreset(sources: [source("FV:2/99", .sonosFavorite, label: "Gone")]), blocklist: [])
    }
    #expect(house.calls.allSatisfy { $0.action == "browse" })
  }

  @Test func queuesNothingWhenTheCoordinatorStillFollowsAnotherRoom() async throws {
    let house = FakeSonosHousehold.demo()
    // The dining room follows the kitchen; taking it out fails, so it can't lead.
    house.failNext("leave")
    await #expect(throws: ActivationError.groupingFailed(presetName: "Morning")) {
      try await activator(house).activate(
        housePreset(zones: [
          PresetZone(zoneId: Zones.diningRoom, zoneName: "Dining Room", volume: 25, isCoordinator: true),
          bedroom,
        ]), blocklist: [])
    }
    #expect(!house.actions.contains("clearQueue"))
    #expect(!house.actions.contains("addToQueue"))
    #expect(house.queueSnapshot(for: Zones.kitchen).count == 8)
  }

  @Test func refusesAPresetThatNeedsTheServer() async throws {
    let house = FakeSonosHousehold.demo()
    let preset = housePreset(shrink: PresetShrink(afterMinutes: 30, keepZoneIds: [Zones.kitchen]))
    await #expect(throws: ActivationError.requiresServer(presetName: "Morning")) {
      try await activator(house).activate(preset, blocklist: [])
    }
    #expect(house.calls.isEmpty)
  }

  @Test func queuesEverySourceUpFrontAndReportsProgress() async throws {
    let house = FakeSonosHousehold.demo()
    let log = ProgressLog()
    let preset = housePreset(sources: [
      source("SQ:2"), source("FV:2/2", .sonosFavorite, label: "Late Night Jazz"),
    ])
    _ = try await activator(house).activate(preset, blocklist: [], progress: { log.append($0) })

    // The Sonos playlist and the Apple Music playlist, each as one container.
    #expect(house.actions.filter { $0 == "addToQueue" }.count == 2)
    #expect(log.all.first == .grouping)
    #expect(log.all.contains(.queueing(done: 0, total: 2)))
    #expect(log.all.contains(.queueing(done: 2, total: 2)))
    #expect(log.all.last == .starting)
  }

  @Test func removesDuplicatesAndBlockedTracksBeforePlaying() async throws {
    let house = FakeSonosHousehold.demo()
    // SQ:3 and the Apple Music playlist share three songs, under different URIs.
    let preset = housePreset(sources: [
      source("SQ:3"), source("FV:2/2", .sonosFavorite, label: "Late Night Jazz"),
    ])
    let blocklist = [BlockRule(field: .title, match: .is, pattern: "Neon Rain")]
    _ = try await activator(house).activate(preset, blocklist: blocklist)

    let titles = house.queueSnapshot(for: Zones.kitchen).compactMap(\.title)
    #expect(titles == ["Corkscrew", "Velvet Hour", "Blue Room", "Toast & Honey"])
    let firstRemove = try #require(house.actions.firstIndex(of: "removeFromQueue"))
    #expect(firstRemove < house.actions.firstIndex(of: "playFromQueue")!)
  }

  @Test func keepsDuplicatesWhenDedupeIsOffButStillBlocks() async throws {
    let house = FakeSonosHousehold.demo()
    let preset = housePreset(
      sources: [source("SQ:3"), source("FV:2/2", .sonosFavorite, label: "Jazz")], dedupe: false)
    _ = try await activator(house).activate(
      preset, blocklist: [BlockRule(field: .title, match: .is, pattern: "Neon Rain")])
    #expect(house.queueSnapshot(for: Zones.kitchen).count == 7)
  }

  @Test func mapsShuffleAndRepeatAndStartsSomewhereRandom() async throws {
    let house = FakeSonosHousehold.demo()
    _ = try await activator(house, random: 0.99).activate(
      housePreset(shuffle: true, repeatAll: true), blocklist: [])
    let group = try #require(house.currentSnapshot.group(Zones.kitchen))
    #expect(group.playMode == .shuffle)
    #expect(group.queueTrackNumber == 4)
  }

  @Test func startsAtTheTopWhenTheQueueWontLoop() async throws {
    let house = FakeSonosHousehold.demo()
    _ = try await activator(house, random: 0.99).activate(
      housePreset(shuffle: true, repeatAll: false), blocklist: [])
    let group = try #require(house.currentSnapshot.group(Zones.kitchen))
    #expect(group.playMode == .shuffleNoRepeat)
    #expect(group.queueTrackNumber == 1)
  }

  @Test func opensOnASmallSourceUnderShuffle() async throws {
    let house = FakeSonosHousehold.demo()
    // The container's size is unknown, so the four-track playlist goes first.
    let preset = housePreset(
      sources: [source("FV:2/2", .sonosFavorite, label: "Jazz"), source("SQ:2")], shuffle: true,
      dedupe: false)
    _ = try await activator(house).activate(preset, blocklist: [])
    #expect(house.queueSnapshot(for: Zones.kitchen).first?.title == "Low Tide")
  }

  @Test func keepsSourceOrderWithShuffleOff() async throws {
    let house = FakeSonosHousehold.demo()
    let preset = housePreset(
      sources: [source("FV:2/2", .sonosFavorite, label: "Jazz"), source("SQ:2")], dedupe: false)
    _ = try await activator(house).activate(preset, blocklist: [])
    #expect(house.queueSnapshot(for: Zones.kitchen).first?.title == "Corkscrew")
  }

  @Test func playsOnTheRoomsThatAnswerAndWarnsAboutTheRest() async throws {
    let house = FakeSonosHousehold.demo()
    house.setUnreachable(zone: Zones.kitchen)
    let outcome = try await activator(house).activate(housePreset(), blocklist: [])
    #expect(outcome.groupID == Zones.bedroom)
    #expect(outcome.warnings == ["Kitchen is unavailable and was skipped"])
    #expect(house.currentSnapshot.group(Zones.bedroom)?.transportState == .playing)
  }

  @Test func pausesOtherMusicButNeverTheTV() async throws {
    let house = FakeSonosHousehold.demo()
    _ = try await activator(house).activate(
      housePreset(zones: [bedroom], pauseOthers: true), blocklist: [])
    let snapshot = house.currentSnapshot
    #expect(snapshot.group(Zones.kitchen)?.transportState == .paused)
    #expect(snapshot.group(Zones.livingRoom)?.transportState == .playing)
  }

  @Test func leavesOtherGroupsAloneByDefault() async throws {
    let house = FakeSonosHousehold.demo()
    _ = try await activator(house).activate(housePreset(zones: [bedroom]), blocklist: [])
    #expect(house.currentSnapshot.group(Zones.kitchen)?.transportState == .playing)
  }

  @Test func playsARadioFavouriteDirectlyWithNoQueue() async throws {
    let house = FakeSonosHousehold.demo()
    _ = try await activator(house).activate(
      housePreset(zones: [bedroom], sources: [source("FV:2/1", .sonosFavorite, label: "Radio")]),
      blocklist: [])
    let group = try #require(house.currentSnapshot.group(Zones.bedroom))
    #expect(group.playbackKind == .stream)
    #expect(group.transportState == .playing)
    #expect(!house.actions.contains("clearQueue"))
    #expect(house.currentSnapshot.zone(Zones.bedroom)?.volume == 15)
  }

  @Test func appliesRulesAtActivationTime() async throws {
    let house = FakeSonosHousehold.demo()
    let windDown = PresetRule(
      label: "Late", condition: .init(timeOfDay: .init(from: "21:00", to: "05:00")),
      effect: .init(replaceSources: [source("SQ:3")], volumeDelta: -10))
    let lateEvening = Date(slipmatISOString: "2026-06-18T22:00:00.000Z")!
    _ = try await activator(house).activate(
      housePreset(rules: [windDown]), blocklist: [], at: lateEvening,
      timeZone: TimeZone(identifier: "UTC")!)
    #expect(house.queueSnapshot(for: Zones.kitchen).first?.title == "Corkscrew")
    #expect(house.currentSnapshot.zone(Zones.kitchen)?.volume == 20)
  }

  @Test func warnsAboutASourceThatFailsAndPlaysTheRest() async throws {
    let house = FakeSonosHousehold.demo()
    let outcome = try await activator(house).activate(
      housePreset(sources: [source("SQ:2"), source("FV:2/99", .sonosFavorite, label: "Gone")]),
      blocklist: [])
    #expect(outcome.warnings.count == 1)
    #expect(outcome.warnings[0].hasPrefix("“Gone” could not be loaded"))
  }

  @Test func stopPausesTheGroupAndLeavesItIntact() async throws {
    let house = FakeSonosHousehold.demo()
    let preset = housePreset()
    let activator = activator(house)
    _ = try await activator.activate(preset, blocklist: [])
    try await activator.stop(preset)
    let group = try #require(house.currentSnapshot.group(Zones.kitchen))
    #expect(group.transportState == .paused)
    #expect(Set(group.memberZoneIDs) == [Zones.kitchen, Zones.bedroom])
    #expect(house.queueSnapshot(for: Zones.kitchen).count == 4)
  }

  @Test func readsActiveFromTheSnapshot() async throws {
    let house = FakeSonosHousehold.demo()
    let preset = housePreset()
    #expect(!PresetActivator.isActive(preset, in: house.currentSnapshot))
    _ = try await activator(house).activate(preset, blocklist: [])
    #expect(PresetActivator.isActive(preset, in: house.currentSnapshot))

    // A room leaving doesn't stop the music; a stranger joining means it's something else now.
    try await house.leave(zone: Zones.bedroom)
    #expect(PresetActivator.isActive(preset, in: house.currentSnapshot))
    try await house.join(zone: Zones.diningRoom, to: Zones.kitchen)
    #expect(!PresetActivator.isActive(preset, in: house.currentSnapshot))
    try await house.leave(zone: Zones.diningRoom)
    try await house.pause(group: Zones.kitchen)
    #expect(!PresetActivator.isActive(preset, in: house.currentSnapshot))
  }
}

@Suite struct DefaultGroupPickerTests {
  /// The demo house has Kitchen playing music and the Living Room on TV audio.
  @Test func picksTheOnlyGroupPlayingMusicIgnoringTV() {
    let house = FakeSonosHousehold.demo()
    #expect(DefaultGroupPicker.pick(snapshot: house.currentSnapshot, lastGroupZoneID: nil) == Zones.kitchen)
    #expect(DefaultGroupPicker.pick(snapshot: house.currentSnapshot, lastGroupZoneID: Zones.bedroom) == Zones.kitchen)
  }

  @Test func prefersTheLastControlledGroupWhenSeveralPlayMusic() {
    let house = FakeSonosHousehold.demo()
    house.setPlayingDirect(group: Zones.bedroom, uri: "x-sonosapi-stream:s1?sid=254&sn=0", track: nil, state: .playing)
    #expect(DefaultGroupPicker.pick(snapshot: house.currentSnapshot, lastGroupZoneID: Zones.diningRoom) == Zones.kitchen)
    #expect(DefaultGroupPicker.pick(snapshot: house.currentSnapshot, lastGroupZoneID: Zones.bedroom) == Zones.bedroom)
  }

  @Test func showsThePickerWhenSeveralPlayMusicAndTheLastIsNotOne() {
    let house = FakeSonosHousehold.demo()
    house.setPlayingDirect(group: Zones.bedroom, uri: "x-sonosapi-stream:s1?sid=254&sn=0", track: nil, state: .playing)
    #expect(DefaultGroupPicker.pick(snapshot: house.currentSnapshot, lastGroupZoneID: Zones.livingRoom) == nil)
    #expect(DefaultGroupPicker.pick(snapshot: house.currentSnapshot, lastGroupZoneID: nil) == nil)
  }

  @Test func returnsToTheLastGroupWhenNothingPlays() async throws {
    let house = FakeSonosHousehold.demo()
    try await house.pause(group: Zones.kitchen)
    try await house.pause(group: Zones.livingRoom)
    #expect(DefaultGroupPicker.pick(snapshot: house.currentSnapshot, lastGroupZoneID: Zones.bedroom) == Zones.bedroom)
    #expect(DefaultGroupPicker.pick(snapshot: house.currentSnapshot, lastGroupZoneID: nil) == nil)
    #expect(DefaultGroupPicker.pick(snapshot: house.currentSnapshot, lastGroupZoneID: "RINCON_GONE") == nil)
  }

  @Test func remembersTheLastZone() {
    let defaults = UserDefaults(suiteName: "slipmat-tests-\(UUID().uuidString)")!
    let memory = LastGroupMemory(defaults: defaults)
    #expect(memory.zoneID == nil)
    memory.remember(Zones.bedroom)
    #expect(LastGroupMemory(defaults: defaults).zoneID == Zones.bedroom)
    memory.forget()
    #expect(memory.zoneID == nil)
  }
}

@MainActor
@Suite struct PlayNextQueueTests {
  let song = { (title: String) in
    PlayableItem(uri: "x-file-cifs://nas/\(title).flac", metadata: SourceResolver.minimalMetadata(title: title))
  }

  @Test func insertsAfterTheCurrentTrackAndAnyAlreadyStacked() {
    #expect(PlayNextQueue.insertPosition(currentTrackNumber: 2, alreadyStacked: 0) == 3)
    #expect(PlayNextQueue.insertPosition(currentTrackNumber: 2, alreadyStacked: 2) == 5)
  }

  @Test func stacksRepeatedTapsInOrder() async throws {
    let house = FakeSonosHousehold.demo()
    let queue = PlayNextQueue()
    for title in ["A", "B", "C"] {
      let group = try #require(house.currentSnapshot.group(Zones.kitchen))
      try await queue.playNext(song(title), group: group, household: house)
    }
    let titles = house.queueSnapshot(for: Zones.kitchen).map(\.title)
    #expect(Array(titles[1...4]) == ["Marmalade Sky", "A", "B", "C"])
  }

  @Test func startsAgainOnceTheTrackChanges() async throws {
    let house = FakeSonosHousehold.demo()
    let queue = PlayNextQueue()
    try await queue.playNext(song("A"), group: house.currentSnapshot.group(Zones.kitchen)!, household: house)
    try await house.next(group: Zones.kitchen)
    let group = try #require(house.currentSnapshot.group(Zones.kitchen))
    #expect(queue.alreadyStacked(in: group) == 0)
    let position = try await queue.playNext(song("B"), group: group, household: house)
    #expect(position == 4)
  }

  @Test func switchesAGroupThatIsNotOnItsQueueAndPlays() async throws {
    let house = FakeSonosHousehold.demo()
    let queue = PlayNextQueue()
    let bedroom = try #require(house.currentSnapshot.group(Zones.bedroom))
    let position = try await queue.playNext(song("A"), group: bedroom, household: house)
    let group = try #require(house.currentSnapshot.group(Zones.bedroom))
    #expect(position == 1)
    #expect(group.playbackKind == .queue)
    #expect(group.transportState == .playing)
    #expect(group.currentTrack?.title == "A")
  }
}
