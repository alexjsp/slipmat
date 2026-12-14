import Foundation
import Testing

@testable import SlipmatCore

@MainActor
private struct Device {
  let clock: TestClock
  let store: PresetStore
  let engine: SyncEngine

  init(server: FakeSyncServer, clock: TestClock, directory: URL = temporaryDirectory()) {
    let token = UUID().uuidString
    server.issueToken(token)
    self.clock = clock
    store = PresetStore(directory: directory, now: clock.function)
    engine = SyncEngine(
      store: store,
      api: SlipmatAPI(baseURL: FakeSyncServer.baseURL, token: token, transport: server),
      serverKey: FakeSyncServer.baseURL.absoluteString)
  }

  func sync() async throws { try await engine.run() }
}

@MainActor
@Suite struct SyncTests {
  let server = FakeSyncServer()
  let clock = TestClock()

  @Test func carriesAnEditFromOneDeviceToAnother() async throws {
    let phone = Device(server: server, clock: clock)
    let tablet = Device(server: server, clock: clock)
    phone.store.save(makePreset(id: "a", name: "Morning"))
    try await phone.sync()
    #expect(!phone.store.hasPendingChanges)

    try await tablet.sync()
    #expect(tablet.store.presets.map(\.name) == ["Morning"])
    #expect(tablet.store.presets[0].updatedAt == phone.store.presets[0].updatedAt)
    #expect(!tablet.store.hasPendingChanges)
  }

  @Test func carriesPartySettingsBothWays() async throws {
    let directory = temporaryDirectory()
    let phone = Device(server: server, clock: clock, directory: directory)
    let tablet = Device(server: server, clock: clock)
    var preset = makePreset(id: "a", name: "Saturday")
    preset.partyMode = true
    preset.partyHideExplicit = true
    phone.store.save(preset)
    try await phone.sync()
    #expect(server.preset("a")?.partyMode == true)
    #expect(server.preset("a")?.partyHideExplicit == true)

    try await tablet.sync()
    #expect(tablet.store.preset(id: "a")?.partyMode == true)
    #expect(tablet.store.preset(id: "a")?.partyHideExplicit == true)

    // Turned off on the web, it turns off here too.
    clock.advance(10)
    var edited = try #require(server.preset("a"))
    edited.partyMode = false
    edited.updatedAt = clock.now
    server.edit(edited)
    try await phone.sync()
    #expect(phone.store.preset(id: "a")?.partyMode == false)
    #expect(phone.store.preset(id: "a")?.partyHideExplicit == true)
    #expect(PresetStore(directory: directory).preset(id: "a")?.partyMode == false)
  }

  @Test func aNewerLocalEditBeatsTheServer() async throws {
    let phone = Device(server: server, clock: clock)
    server.edit(makePreset(id: "a", name: "Server", updatedAt: clock.now))
    try await phone.sync()

    clock.advance(10)
    var preset = try #require(phone.store.preset(id: "a"))
    preset.name = "Phone"
    phone.store.save(preset)
    try await phone.sync()

    #expect(server.preset("a")?.name == "Phone")
    #expect(phone.store.preset(id: "a")?.name == "Phone")
    #expect(!phone.store.hasPendingChanges)
  }

  @Test func aNewerServerEditBeatsAnUnsentLocalOne() async throws {
    let phone = Device(server: server, clock: clock)
    server.edit(makePreset(id: "a", name: "Original", updatedAt: clock.now))
    try await phone.sync()

    clock.advance(10)
    var preset = try #require(phone.store.preset(id: "a"))
    preset.name = "Phone"
    phone.store.save(preset)
    clock.advance(10)
    server.edit(makePreset(id: "a", name: "Web", updatedAt: clock.now))
    try await phone.sync()

    #expect(phone.store.preset(id: "a")?.name == "Web")
    #expect(server.preset("a")?.name == "Web")
    #expect(!phone.store.hasPendingChanges)
  }

  @Test func aServerDeletionLosesToALaterLocalEdit() async throws {
    let phone = Device(server: server, clock: clock)
    server.edit(makePreset(id: "a", updatedAt: clock.now))
    try await phone.sync()

    clock.advance(5)
    server.delete(id: "a", at: clock.now)
    clock.advance(5)
    phone.store.save(try #require(phone.store.preset(id: "a")))
    try await phone.sync()

    #expect(phone.store.preset(id: "a") != nil)
    #expect(server.preset("a") != nil)
  }

  @Test func aServerDeletionRemovesAnOlderLocalEdit() async throws {
    let phone = Device(server: server, clock: clock)
    server.edit(makePreset(id: "a", updatedAt: clock.now))
    try await phone.sync()

    clock.advance(5)
    phone.store.save(try #require(phone.store.preset(id: "a")))
    clock.advance(5)
    server.delete(id: "a", at: clock.now)
    try await phone.sync()

    #expect(phone.store.presets.isEmpty)
    #expect(server.presetIDs.isEmpty)
    #expect(!phone.store.hasPendingChanges)
  }

  @Test func aLocalDeletionReachesOtherDevices() async throws {
    let phone = Device(server: server, clock: clock)
    let tablet = Device(server: server, clock: clock)
    phone.store.save(makePreset(id: "a"))
    try await phone.sync()
    try await tablet.sync()

    clock.advance(5)
    phone.store.delete(id: "a")
    #expect(phone.store.presets.isEmpty)
    try await phone.sync()
    #expect(server.presetIDs.isEmpty)
    #expect(!phone.store.hasPendingChanges)

    try await tablet.sync()
    #expect(tablet.store.presets.isEmpty)
  }

  @Test func aLocalDeletionLosesToALaterServerEdit() async throws {
    let phone = Device(server: server, clock: clock)
    server.edit(makePreset(id: "a", name: "Old", updatedAt: clock.now))
    try await phone.sync()

    clock.advance(5)
    phone.store.delete(id: "a")
    clock.advance(5)
    server.edit(makePreset(id: "a", name: "Edited on the web", updatedAt: clock.now))
    try await phone.sync()

    #expect(phone.store.preset(id: "a")?.name == "Edited on the web")
    #expect(server.preset("a") != nil)
  }

  @Test func aPushRefusedForANewerTombstoneDeletesLocally() async throws {
    let phone = Device(server: server, clock: clock)
    server.edit(makePreset(id: "a", updatedAt: clock.now))
    try await phone.sync()

    clock.advance(5)
    phone.store.save(try #require(phone.store.preset(id: "a")))
    clock.advance(5)
    // Deleted after the phone's pull but before its push.
    server.delete(id: "a", at: clock.now)
    _ = try await phone.engine.push()

    #expect(phone.store.presets.isEmpty)
    #expect(!phone.store.hasPendingChanges)
  }

  @Test func aFullSyncDropsCleanPresetsTheServerNoLongerHas() async throws {
    let directory = temporaryDirectory()
    let phone = Device(server: server, clock: clock, directory: directory)
    server.edit(makePreset(id: "kept", updatedAt: clock.now))
    server.edit(makePreset(id: "gone", updatedAt: clock.now))
    try await phone.sync()
    phone.store.save(makePreset(id: "unsent"))

    // A server that has been reset: a cursor it never issued means a full sync.
    let reset = FakeSyncServer()
    reset.edit(makePreset(id: "kept", updatedAt: clock.now))
    phone.store.setCursor("999", for: FakeSyncServer.baseURL.absoluteString)
    let rejoined = Device(server: reset, clock: clock, directory: directory)
    try await rejoined.sync()

    #expect(Set(rejoined.store.presets.map(\.id)) == ["kept", "unsent"])
    #expect(reset.presetIDs == ["kept", "unsent"])
  }

  @Test func newPresetsGoLastAndKeepLocalZoneOrder() async throws {
    let phone = Device(server: server, clock: clock)
    phone.store.save(makePreset(id: "a"))
    phone.store.save(makePreset(id: "b"))
    try await phone.sync()
    // The fake server reverses zones, as the real one may reorder them.
    try await Device(server: server, clock: clock).sync()
    server.edit(try #require(server.preset("a")))
    try await phone.sync()

    #expect(phone.store.presets.map(\.id) == ["a", "b"])
    #expect(phone.store.presets.map(\.position) == [0, 1])
    #expect(phone.store.preset(id: "a")?.zones.map(\.zoneId) == ["kitchen", "bedroom"])
  }

  @Test func syncsTheBlocklistBothWaysNewestWinning() async throws {
    let phone = Device(server: server, clock: clock)
    let tablet = Device(server: server, clock: clock)
    phone.store.setBlocklist([BlockRule(pattern: "christmas")])
    try await phone.sync()
    #expect(server.blocklistRules.map(\.pattern) == ["christmas"])

    try await tablet.sync()
    #expect(tablet.store.blocklist.map(\.pattern) == ["christmas"])

    clock.advance(5)
    tablet.store.setBlocklist([BlockRule(pattern: "tablet")])
    clock.advance(5)
    server.setBlocklist([BlockRule(pattern: "web")], at: clock.now)
    try await tablet.sync()
    #expect(tablet.store.blocklist.map(\.pattern) == ["web"])
    #expect(!tablet.store.hasPendingChanges)
  }

  @Test func pullsOnlyWhatChangedSinceTheCursor() async throws {
    let phone = Device(server: server, clock: clock)
    server.edit(makePreset(id: "a", updatedAt: clock.now))
    try await phone.sync()
    let cursor = phone.store.cursor(for: FakeSyncServer.baseURL.absoluteString)
    #expect(cursor != nil)
    try await phone.sync()
    #expect(phone.store.presets.count == 1)
  }
}

@MainActor
@Suite struct PresetStoreTests {
  let clock = TestClock()

  @Test func persistsAcrossLaunches() throws {
    let directory = temporaryDirectory()
    let store = PresetStore(directory: directory, now: clock.function)
    store.save(makePreset(id: "a", name: "Morning"))
    store.setBlocklist([BlockRule(field: .artist, match: .is, pattern: "Wham!")])
    store.setCursor("7", for: "server")

    let reopened = PresetStore(directory: directory)
    #expect(reopened.presets.map(\.name) == ["Morning"])
    #expect(reopened.presets[0].updatedAt == clock.now.truncatedToMilliseconds)
    #expect(reopened.blocklist.map(\.pattern) == ["Wham!"])
    #expect(reopened.hasPendingChanges)
    #expect(reopened.cursor(for: "server") == "7")
  }

  @Test func savingStampsAndPutsNewPresetsLast() {
    let store = PresetStore(directory: temporaryDirectory(), now: clock.function)
    store.save(makePreset(id: "a", position: 5))
    store.save(makePreset(id: "b", position: 0))
    #expect(store.presets.map(\.id) == ["a", "b"])
    #expect(store.presets.map(\.position) == [0, 1])
    #expect(store.presets.allSatisfy { $0.updatedAt == clock.now.truncatedToMilliseconds })
  }

  @Test func moveRenumbersAndStampsOnlyWhatMoved() {
    let store = PresetStore(directory: temporaryDirectory(), now: clock.function)
    for id in ["a", "b", "c", "d"] { store.save(makePreset(id: id)) }
    let before = clock.now.truncatedToMilliseconds
    clock.advance(60)
    store.move(fromOffsets: IndexSet(integer: 2), toOffset: 1)

    #expect(store.presets.map(\.id) == ["a", "c", "b", "d"])
    #expect(store.presets.map(\.position) == [0, 1, 2, 3])
    let stamped = store.presets.filter { $0.updatedAt > before }.map(\.id)
    #expect(stamped == ["c", "b"])
  }

  @Test func deleteHidesThePresetAndLeavesSomethingToSync() {
    let store = PresetStore(directory: temporaryDirectory(), now: clock.function)
    store.save(makePreset(id: "a"))
    store.delete(id: "a")
    #expect(store.presets.isEmpty)
    #expect(store.preset(id: "a") == nil)
    #expect(store.dirtyTombstones.map(\.id) == ["a"])
  }
}
