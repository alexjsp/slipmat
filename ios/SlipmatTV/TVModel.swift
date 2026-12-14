import Foundation
import Observation
import SlipmatCore
import SonosKit

/// What the TV is following: the speakers, straight over the network (read only), and the party on
/// the Slipmat server, as the host when paired and as a guest on the home network when not.
@MainActor
@Observable
final class TVModel {
  /// What fills the screen.
  enum Screen: Equatable {
    case party(PartyView)
    case room(SonosKit.Group)
    /// Nothing to show: the Apple TV's screensaver and sleep can have the screen.
    case idle
  }

  let household: any SonosHousehold
  let server: ServerConnection
  let party: PartySession
  private(set) var snapshot: HouseholdSnapshot
  /// The shown room's queue, for what's coming up.
  private(set) var queue: [QueueItem] = []
  /// The room to show whenever it's playing. Nil shows any room that's playing.
  private(set) var chosenZoneID: String?
  var showSettings = false
  /// The artwork's colours behind the screen, rather than black.
  private(set) var artBackdrop: Bool

  private let defaults: UserDefaults
  private static let chosenZoneKey = "tv.chosenZone"
  private static let artBackdropKey = "tv.artBackdrop"
  @ObservationIgnored private var snapshotTask: Task<Void, Never>?

  init(household: any SonosHousehold, server: ServerConnection, party: PartySession, defaults: UserDefaults) {
    self.household = household
    self.server = server
    self.party = party
    self.defaults = defaults
    self.snapshot = household.currentSnapshot
    self.chosenZoneID = defaults.string(forKey: Self.chosenZoneKey)
    self.artBackdrop = defaults.bool(forKey: Self.artBackdropKey)
    snapshotTask = Task { [weak self, household] in
      for await snapshot in household.snapshots() {
        self?.snapshot = snapshot
      }
    }
  }

  static func live() -> TVModel {
    let env = ProcessInfo.processInfo.environment
    let fake = env["SLIPMAT_FAKE_SONOS"] == "1" || ProcessInfo.processInfo.arguments.contains("-fake")
    let household: any SonosHousehold = fake ? FakeSonosHousehold.demo() : RealSonosHousehold()
    let directory = URL.applicationSupportDirectory.appending(path: "Slipmat", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let defaults = UserDefaults.standard
    let server = ServerConnection(
      store: PresetStore(directory: directory), defaults: defaults,
      keychainService: "com.homegrownsoftware.slipmat.tv", keychainAccessGroup: nil,
      deviceName: "Apple TV")
    let party = PartySession(connection: server, defaults: defaults)
    return TVModel(household: household, server: server, party: party, defaults: defaults)
  }

  // MARK: Lifecycle

  func start() {
    Task { await household.start() }
    #if DEBUG
      // `-noParty`: leave any party alone, to see the room screen.
      if ProcessInfo.processInfo.arguments.contains("-noParty") { return }
    #endif
    party.start()
  }

  func suspend() {
    Task { await household.suspend() }
    party.suspend()
    server.stopDiscovery()
  }

  // MARK: What to show

  var screen: Screen {
    // Any party takes over: the TV is how guests find the code to join.
    if let party = party.party { return .party(party) }
    if let group = shownGroup { return .room(group) }
    return .idle
  }

  /// The chosen room when it's playing, or else any room that is.
  var shownGroup: SonosKit.Group? {
    let playing = snapshot.playingGroups.filter { $0.currentTrack != nil }
    if let chosenZoneID, let group = playing.first(where: { $0.memberZoneIDs.contains(chosenZoneID) }) {
      return group
    }
    return playing.first
  }

  /// Keep the screen on while there's something to show.
  var keepsAwake: Bool { screen != .idle }

  func setArtBackdrop(_ on: Bool) {
    artBackdrop = on
    defaults.set(on, forKey: Self.artBackdropKey)
  }

  /// The playing song's artwork, for the backdrop.
  var backdropArtURL: URL? {
    switch screen {
    case .party(let party): party.current.flatMap { self.party.artURL($0) }
    case .room(let group): group.currentTrack?.artURL
    case .idle: nil
    }
  }

  func choose(_ zoneID: String?) {
    chosenZoneID = zoneID
    defaults.set(zoneID, forKey: Self.chosenZoneKey)
  }

  func name(of group: SonosKit.Group) -> String {
    let names = group.memberZoneIDs.compactMap { snapshot.zone($0)?.name }
    guard let first = names.first else { return "Speakers" }
    return names.count == 1 ? first : "\(first) + \(names.count - 1)"
  }

  /// The speakers as they're grouped now, to choose from. Choosing one follows its coordinator,
  /// so the choice survives the group changing around it.
  var groups: [SonosKit.Group] {
    snapshot.groups
      .filter { group in group.memberZoneIDs.contains { snapshot.zone($0)?.unreachable == false } }
      .sorted { name(of: $0).localizedStandardCompare(name(of: $1)) == .orderedAscending }
  }

  /// Every room in the group, for when its name only says "+ 4".
  func memberNames(of group: SonosKit.Group) -> [String] {
    group.memberZoneIDs.compactMap { snapshot.zone($0)?.name }
  }

  /// The next few songs in the room's queue, when it's playing from its queue.
  func upNext(in group: SonosKit.Group, count: Int) -> [QueueItem] {
    guard group.playbackKind == .queue, let current = group.queueTrackNumber else { return [] }
    return Array(queue.filter { $0.position > current }.prefix(count))
  }

  func refreshQueue(for group: SonosKit.Group) async {
    guard group.playbackKind == .queue else {
      queue = []
      return
    }
    if let items = try? await household.queue(group: group.id) { queue = items }
  }

  // MARK: Pairing

  func pair(with endpoint: ServerEndpoint, password: String?) async throws {
    try await server.pair(with: endpoint, password: password)
    party.restart()
  }

  func unpair() {
    server.unpair()
    party.restart()
  }
}
