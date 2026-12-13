import Foundation
import Synchronization
import Testing

@testable import SonosKit

private typealias Z = FakeSonosHousehold.ZoneID

/// A clock tests move by hand.
final class TestClock: Sendable {
  private let now = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
  var date: Date { now.withLock { $0 } }
  var closure: @Sendable () -> Date { { self.date } }
}

@Suite struct FakeSonosHouseholdTests {
  let clock = TestClock()
  var house: FakeSonosHousehold { FakeSonosHousehold.demo(clock: clock.closure) }

  @Test func demoSeedsTheHousehold() throws {
    let snapshot = house.currentSnapshot
    #expect(snapshot.ready)
    #expect(snapshot.zones.map(\.name) == ["Bedroom", "Dining Room", "Kitchen", "Living Room"])
    #expect(snapshot.groups.map(\.id) == [Z.bedroom, Z.kitchen, Z.livingRoom])

    let kitchen = try #require(snapshot.group(Z.kitchen))
    #expect(kitchen.memberZoneIDs == [Z.kitchen, Z.diningRoom])
    #expect(kitchen.playbackKind == .queue)
    #expect(kitchen.transportState == .playing)
    #expect(kitchen.queueTrackNumber == 2)
    #expect(kitchen.currentTrack?.title == "Marmalade Sky")
    #expect(kitchen.position == 94)
    #expect(kitchen.volume == 28)

    let living = try #require(snapshot.group(Z.livingRoom))
    #expect(living.playbackKind == .tv)
    #expect(snapshot.zone(Z.livingRoom)?.isHomeTheater == true)
    #expect(snapshot.zone(Z.livingRoom)?.bondedDeviceCount == 4)
    #expect(snapshot.group(Z.bedroom)?.playbackKind == .idle)
  }

  @Test func demoHasBrowsableContent() async throws {
    let house = house
    let favourites = try await house.browseAll("FV:2")
    #expect(favourites.map(\.title) == ["Riverside Radio", "Late Night Jazz", "Shoreline"])
    #expect(favourites[1].resMD?.contains("&lt;desc id=&quot;cdudn&quot;") == true)
    #expect(try await house.browseAll("SQ:").count == 3)
    #expect(try await house.browseAll("A:").map(\.id) == ["A:ARTIST", "A:ALBUM", "A:GENRE", "A:TRACKS"])
    let genres = try await house.browseAll("A:GENRE")
    let artists = try await house.browseAll(genres[0].id)
    let albums = try await house.browseAll(artists[0].id)
    let tracks = try await house.browseAll(albums[0].id)
    #expect(!tracks.isEmpty)
    #expect(tracks[0].playable != nil)
    #expect(await house.appleMusicAccountSerial() == 2)
    await #expect(throws: SonosError.self) { try await house.browse("A:NOPE", start: 0, count: 10) }
  }

  @Test func suspendingLeavesTheRoomsButIsNotReadyUntilStartedAgain() async {
    let house = house
    await house.start()
    await house.suspend()
    #expect(!house.currentSnapshot.ready)
    #expect(house.currentSnapshot.groups.count == 3)
    await house.start()
    #expect(house.currentSnapshot.ready)
  }

  @Test func snapshotStreamYieldsCurrentThenChangesToEveryConsumer() async throws {
    let house = house
    var first = house.snapshots().makeAsyncIterator()
    var second = house.snapshots().makeAsyncIterator()
    #expect(await first.next()?.group(Z.kitchen)?.transportState == .playing)
    #expect(await second.next()?.group(Z.kitchen)?.transportState == .playing)
    try await house.pause(group: Z.kitchen)
    #expect(await first.next()?.group(Z.kitchen)?.transportState == .paused)
    #expect(await second.next()?.group(Z.kitchen)?.transportState == .paused)
  }

  @Test func pauseFreezesThePositionWherePlaybackGotTo() async throws {
    let house = house
    house.advance(by: 10)
    try await house.pause(group: Z.kitchen)
    #expect(house.currentSnapshot.group(Z.kitchen)?.position == 104)
  }

  @Test func playingRollsOnToTheNextTrackAndStopsAtTheEnd() async throws {
    let house = house
    house.advance(by: 244 - 94 + 5)
    let kitchen = try #require(house.currentSnapshot.group(Z.kitchen))
    #expect(kitchen.queueTrackNumber == 3)
    #expect(kitchen.position == 5)

    house.advance(by: 10_000)
    #expect(house.currentSnapshot.group(Z.kitchen)?.transportState == .stopped)
  }

  @Test func repeatAllWrapsToTheStart() async throws {
    let house = house
    try await house.setPlayMode(group: Z.kitchen, .repeatAll)
    try await house.playFromQueue(group: Z.kitchen, trackNumber: 8)
    house.advance(by: 201 + 1)
    #expect(house.currentSnapshot.group(Z.kitchen)?.queueTrackNumber == 1)
    #expect(house.currentSnapshot.group(Z.kitchen)?.transportState == .playing)
  }

  @Test func transportControls() async throws {
    let house = house
    try await house.next(group: Z.kitchen)
    #expect(house.currentSnapshot.group(Z.kitchen)?.queueTrackNumber == 3)
    try await house.previous(group: Z.kitchen)
    #expect(house.currentSnapshot.group(Z.kitchen)?.queueTrackNumber == 2)
    try await house.seek(group: Z.kitchen, to: 30)
    #expect(house.currentSnapshot.group(Z.kitchen)?.position == 30)
    try await house.setCrossfade(group: Z.kitchen, true)
    #expect(house.currentSnapshot.group(Z.kitchen)?.crossfade == true)
    await #expect(throws: SonosError.upnp(code: 701, action: "Play")) {
      try await house.play(group: Z.bedroom)
    }
    #expect(
      house.calls.map(\.description).prefix(3) == [
        "next(\(Z.kitchen))", "previous(\(Z.kitchen))", "seek(\(Z.kitchen), 30)",
      ])
  }

  @Test func queueEditing() async throws {
    let house = house
    let song = ServiceItems.AppleMusic.song(id: "1440913395", serial: 2, title: "A Comet Appears")

    // Play next goes straight after the current track (2), and stacks in order.
    #expect(try await house.addToQueue(group: Z.kitchen, song, position: 0, asNext: true) == 3)
    let titles = try await house.queue(group: Z.kitchen).map(\.track.title)
    #expect(titles[2] == "A Comet Appears")
    #expect(titles.count == 9)

    // Appending a container expands it.
    let favourite = try await house.browseAll("FV:2")[1]
    let first = try await house.addToQueue(
      group: Z.kitchen, try #require(favourite.playable), position: 0, asNext: false)
    #expect(first == 10)
    #expect(try await house.queue(group: Z.kitchen).count == 13)

    // Removing a track before the current one keeps the same track playing.
    try await house.removeFromQueue(group: Z.kitchen, trackNumber: 1)
    #expect(house.currentSnapshot.group(Z.kitchen)?.queueTrackNumber == 1)
    #expect(house.currentSnapshot.group(Z.kitchen)?.currentTrack?.title == "Marmalade Sky")

    // Moving the current track follows it.
    try await house.reorderQueue(group: Z.kitchen, start: 1, count: 1, insertBefore: 4)
    let afterMove = try await house.queue(group: Z.kitchen).map(\.track.title)
    #expect(afterMove.prefix(3) == ["A Comet Appears", "Open Windows", "Marmalade Sky"])
    #expect(house.currentSnapshot.group(Z.kitchen)?.queueTrackNumber == 3)

    try await house.clearQueue(group: Z.kitchen)
    #expect(try await house.queue(group: Z.kitchen).isEmpty)
    #expect(house.currentSnapshot.group(Z.kitchen)?.transportState == .stopped)
  }

  @Test func playNextOnAGroupNotOnItsQueueAppends() async throws {
    let house = house
    let song = ServiceItems.AppleMusic.song(id: "1", serial: 2, title: "One")
    #expect(try await house.addToQueue(group: Z.bedroom, song, position: 0, asNext: true) == 1)
    try await house.playFromQueue(group: Z.bedroom, trackNumber: 1)
    let bedroom = try #require(house.currentSnapshot.group(Z.bedroom))
    #expect(bedroom.playbackKind == .queue)
    #expect(bedroom.currentTrack?.title == "One")
  }

  @Test func playURIReplacesTheSource() async throws {
    let house = house
    let radio = try #require(try await house.browseAll("FV:2")[0].playable)
    try await house.playURI(group: Z.livingRoom, radio)
    let living = try #require(house.currentSnapshot.group(Z.livingRoom))
    #expect(living.playbackKind == .stream)
    #expect(living.currentTrack?.title == "Riverside Radio")
  }

  @Test func grouping() async throws {
    let house = house
    try await house.join(zone: Z.bedroom, to: Z.kitchen)
    var snapshot = house.currentSnapshot
    #expect(snapshot.group(Z.kitchen)?.memberZoneIDs == [Z.kitchen, Z.bedroom, Z.diningRoom])
    #expect(snapshot.group(Z.bedroom) == nil)

    // The coordinator leaving hands the music to the next member by name.
    try await house.leave(zone: Z.kitchen)
    snapshot = house.currentSnapshot
    let heir = try #require(snapshot.group(Z.bedroom))
    #expect(heir.memberZoneIDs == [Z.bedroom, Z.diningRoom])
    #expect(heir.playbackKind == .queue)
    #expect(heir.currentTrack?.title == "Marmalade Sky")
    #expect(snapshot.group(Z.kitchen)?.memberZoneIDs == [Z.kitchen])
    #expect(snapshot.group(Z.kitchen)?.transportState == .stopped)
  }

  @Test func groupVolumeScalesMembers() async throws {
    let house = house
    try await house.setGroupVolume(group: Z.kitchen, 14)
    let snapshot = house.currentSnapshot
    #expect(snapshot.zone(Z.kitchen)?.volume == 16)
    #expect(snapshot.zone(Z.diningRoom)?.volume == 12)
    #expect(snapshot.group(Z.kitchen)?.volume == 14)

    try await house.setZoneVolume(zone: Z.diningRoom, 30)
    #expect(house.currentSnapshot.group(Z.kitchen)?.volume == 23)
    try await house.setGroupMute(group: Z.kitchen, true)
    #expect(house.currentSnapshot.group(Z.kitchen)?.muted == true)
    #expect(house.currentSnapshot.zone(Z.diningRoom)?.muted == true)
  }

  @Test func unreachableZonesAndInjectedFailures() async throws {
    let house = house
    house.setUnreachable(zone: Z.bedroom)
    #expect(house.currentSnapshot.zone(Z.bedroom)?.unreachable == true)
    await #expect(throws: SonosError.unreachable("Bedroom")) {
      try await house.setZoneVolume(zone: Z.bedroom, 5)
    }

    house.failNext("play", with: SonosError.upnp(code: 800, action: "Play"))
    await #expect(throws: SonosError.upnp(code: 800, action: "Play")) {
      try await house.play(group: Z.kitchen)
    }
    try await house.play(group: Z.kitchen)
    #expect(house.actions == ["setZoneVolume", "play", "play"])
  }
}
