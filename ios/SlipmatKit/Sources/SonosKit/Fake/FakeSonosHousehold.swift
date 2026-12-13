import Foundation
import Synchronization

/// An in-memory Sonos household for tests and SwiftUI previews. Deterministic: nothing touches
/// the network, and time only moves through the injected clock (plus `advance(by:)`).
///
/// It models the behaviours that matter to the app: each coordinator owns a queue; grouping
/// moves zones between groups (a departing coordinator hands its group to the next member);
/// TV and line-in groups report their real playback kind; playing advances through the queue
/// honouring repeat modes; volumes and mutes behave like Sonos group volume.
///
/// Every protocol call is logged to `calls` (also when it fails), zones can be made unreachable,
/// and `failNext(_:with:)` makes the next call of an action throw.
public final class FakeSonosHousehold: SonosHousehold, Sendable {
  /// Stable ids for the zones `demo()` seeds. Kitchen, Living Room and Bedroom share their ids with
  /// the server's fake (`packages/server/src/sonos/fake-demo.ts`), so a `-fake` app paired with a
  /// `SLIPMAT_FAKE_SONOS=1` server names the same groups, as party mode needs.
  public enum ZoneID {
    public static let kitchen = "RINCON_KITCHEN01400"
    public static let diningRoom = "RINCON_DINING01400"
    public static let livingRoom = "RINCON_LIVING01400"
    public static let bedroom = "RINCON_BEDROOM01400"
  }

  /// One logged protocol call. `description` reads like `setGroupVolume(RINCON_…, 30)`.
  public struct Call: Sendable, Hashable, CustomStringConvertible {
    public var action: String
    public var arguments: [String]
    public init(_ action: String, _ arguments: [String] = []) {
      self.action = action
      self.arguments = arguments
    }
    public var description: String { "\(action)(\(arguments.joined(separator: ", ")))" }
  }

  struct GroupState: Sendable {
    var coordinator: String
    var members: [String]
    var transportState: TransportState = .stopped
    var transportURI: String?
    /// What is playing when the group is not on its queue (radio, TV, a single URI).
    var directTrack: Track?
    var queueTrackNumber: Int?
    var position: TimeInterval?
    var positionUpdatedAt: Date
    var playMode: PlayMode = .normal
    var crossfade = false
    var muted = false
  }

  struct State: Sendable {
    var householdID: String?
    var zones: [String: Zone] = [:]
    var groups: [String: GroupState] = [:]
    /// Every zone has its own queue, as on Sonos; a group plays its coordinator's.
    var queues: [String: [Track]] = [:]
    var browse: [String: [BrowseItem]] = [:]
    /// What a container URI expands into when enqueued.
    var containers: [String: [Track]] = [:]
    var calls: [Call] = []
    var failures: [String: [any Error]] = [:]
    var clockOffset: TimeInterval = 0
    var ready = true
    var started = false
  }

  private let state: Mutex<State>
  private let broadcaster = SnapshotBroadcaster()
  private let clock: @Sendable () -> Date

  // MARK: Setup

  /// An empty household. Add rooms with `addZone`, content with `setBrowse` / `setContainer`.
  public init(householdID: String? = "Sonos_Fake", clock: @escaping @Sendable () -> Date = { Date() }) {
    self.clock = clock
    var initial = State()
    initial.householdID = householdID
    state = Mutex(initial)
    publish()
  }

  public var calls: [Call] { state.withLock { $0.calls } }
  /// Just the action names, in order.
  public var actions: [String] { calls.map(\.action) }
  public func clearCalls() { state.withLock { $0.calls = [] } }

  /// Adds a standalone, stopped zone (its own group).
  public func addZone(
    id: String, name: String, volume: Int = 20, muted: Bool = false, bondedDeviceCount: Int = 1,
    isHomeTheater: Bool = false
  ) {
    let now = clock()
    state.withLock { state in
      let host = 100 + state.zones.count
      state.zones[id] = Zone(
        id: id, name: name, volume: volume, muted: muted, bondedDeviceCount: bondedDeviceCount,
        isHomeTheater: isHomeTheater, baseURL: URL(string: "http://192.168.1.\(host):1400")!)
      state.groups[id] = GroupState(coordinator: id, members: [id], positionUpdatedAt: now)
      state.queues[id] = state.queues[id] ?? []
    }
    publish()
  }

  /// Puts `members` in the coordinator's group without logging a call.
  public func setGroup(coordinator: String, members: [String]) {
    state.withLock { state in
      for member in members where member != coordinator {
        Self.detach(member, in: &state, now: clock())
        state.groups[member] = nil
        state.groups[coordinator]?.members.append(member)
      }
    }
    publish()
  }

  public func setQueue(_ tracks: [Track], for coordinator: String) {
    state.withLock { $0.queues[coordinator] = tracks }
    publish()
  }

  /// Puts a group on its queue at `trackNumber`.
  public func setPlayingQueue(
    group: String, trackNumber: Int, position: TimeInterval = 0, state transport: TransportState = .playing
  ) {
    let now = clock()
    state.withLock { state in
      guard var g = state.groups[group] else { return }
      g.transportURI = SonosURIs.queueURI(coordinator: g.coordinator)
      g.directTrack = nil
      g.queueTrackNumber = trackNumber
      g.position = position
      g.positionUpdatedAt = now.addingTimeInterval(state.clockOffset)
      g.transportState = transport
      state.groups[g.coordinator] = g
    }
    publish()
  }

  /// Puts a group on a URI that is not its queue (radio, TV, line-in).
  public func setPlayingDirect(group: String, uri: String, track: Track?, state transport: TransportState = .playing) {
    let now = clock()
    state.withLock { state in
      guard var g = state.groups[group] else { return }
      g.transportURI = uri
      g.directTrack = track ?? Track(uri: uri)
      g.queueTrackNumber = nil
      g.position = SonosURIs.isStream(uri) || SonosURIs.isTV(uri) ? nil : 0
      g.positionUpdatedAt = now.addingTimeInterval(state.clockOffset)
      g.transportState = transport
      state.groups[g.coordinator] = g
    }
    publish()
  }

  public func setBrowse(_ objectID: String, _ items: [BrowseItem]) {
    state.withLock { $0.browse[objectID] = items }
  }

  /// What enqueueing `uri` adds to a queue.
  public func setContainer(_ uri: String, tracks: [Track]) {
    state.withLock { $0.containers[uri] = tracks }
  }

  public func setUnreachable(zone: String, _ unreachable: Bool = true) {
    state.withLock { $0.zones[zone]?.unreachable = unreachable }
    publish()
  }

  public func setReady(_ ready: Bool) {
    state.withLock { $0.ready = ready }
    publish()
  }

  /// The next call of `action` (a protocol method name, e.g. `"play"`, `"addToQueue"`) throws.
  public func failNext(_ action: String, with error: any Error = SonosError.upnp(code: 701, action: "fake")) {
    state.withLock { $0.failures[action, default: []].append(error) }
  }

  /// Moves the fake clock on, rolling playing groups through their queues.
  public func advance(by seconds: TimeInterval) {
    state.withLock { $0.clockOffset += seconds }
    tick()
  }

  public func queueSnapshot(for coordinator: String) -> [Track] {
    state.withLock { $0.queues[coordinator] ?? [] }
  }

  // MARK: SonosHousehold

  public func snapshots() -> AsyncStream<HouseholdSnapshot> {
    tick()
    return broadcaster.stream()
  }

  public var currentSnapshot: HouseholdSnapshot { broadcaster.current }

  public func start() async {
    state.withLock {
      $0.calls.append(Call("start"))
      $0.started = true
      $0.ready = true
    }
    publish()
  }

  /// Like the real household, the snapshot stops being ready until the next `start()`.
  public func suspend() async {
    state.withLock {
      $0.calls.append(Call("suspend"))
      $0.started = false
      $0.ready = false
    }
    publish()
  }

  public func refresh() async {
    state.withLock {
      $0.calls.append(Call("refresh"))
      $0.ready = true
    }
    tick()
  }

  public func play(group: String) async throws {
    try mutate("play", [group], group: group) { state, now in
      guard var g = state.groups[group] else { throw SonosError.notFound(group) }
      let hasSomething =
        g.directTrack != nil
        || (SonosURIs.isOwnQueue(g.transportURI, coordinator: group)
          && !(state.queues[group] ?? []).isEmpty)
      guard hasSomething else { throw SonosError.upnp(code: 701, action: "Play") }
      if g.queueTrackNumber == nil, g.directTrack == nil { g.queueTrackNumber = 1 }
      if g.position == nil, g.directTrack == nil || g.directTrack?.duration != nil { g.position = 0 }
      g.transportState = .playing
      g.positionUpdatedAt = now
      state.groups[group] = g
    }
  }

  public func pause(group: String) async throws {
    try mutate("pause", [group], group: group) { state, now in
      guard var g = state.groups[group] else { throw SonosError.notFound(group) }
      g.position = Self.position(of: g, state: state, now: now)
      g.positionUpdatedAt = now
      g.transportState = g.transportState == .stopped ? .stopped : .paused
      state.groups[group] = g
    }
  }

  public func next(group: String) async throws {
    try mutate("next", [group], group: group) { state, now in
      try Self.step(group, by: 1, in: &state, now: now)
    }
  }

  public func previous(group: String) async throws {
    try mutate("previous", [group], group: group) { state, now in
      try Self.step(group, by: -1, in: &state, now: now)
    }
  }

  public func seek(group: String, to seconds: TimeInterval) async throws {
    try mutate("seek", [group, "\(Int(seconds))"], group: group) { state, now in
      guard var g = state.groups[group] else { throw SonosError.notFound(group) }
      guard Self.currentTrack(of: g, state: state) != nil, g.position != nil || g.queueTrackNumber != nil
      else { throw SonosError.upnp(code: 711, action: "Seek") }
      g.position = max(0, seconds)
      g.positionUpdatedAt = now
      state.groups[group] = g
    }
  }

  public func setPlayMode(group: String, _ mode: PlayMode) async throws {
    try mutate("setPlayMode", [group, mode.rawValue], group: group) { state, _ in
      state.groups[group]?.playMode = mode
    }
  }

  public func setCrossfade(group: String, _ on: Bool) async throws {
    try mutate("setCrossfade", [group, "\(on)"], group: group) { state, _ in
      state.groups[group]?.crossfade = on
    }
  }

  public func setGroupVolume(group: String, _ volume: Int) async throws {
    try mutate("setGroupVolume", [group, "\(volume)"], group: group) { state, _ in
      guard let g = state.groups[group] else { throw SonosError.notFound(group) }
      let target = min(100, max(0, volume))
      let current = Self.groupVolume(g, state: state)
      for member in g.members {
        guard let old = state.zones[member]?.volume else { continue }
        let scaled = current == 0 ? target : Int((Double(old) * Double(target) / Double(current)).rounded())
        state.zones[member]?.volume = min(100, max(0, scaled))
      }
    }
  }

  public func setGroupMute(group: String, _ muted: Bool) async throws {
    try mutate("setGroupMute", [group, "\(muted)"], group: group) { state, _ in
      guard let g = state.groups[group] else { throw SonosError.notFound(group) }
      for member in g.members { state.zones[member]?.muted = muted }
      state.groups[group]?.muted = muted
    }
  }

  public func setZoneVolume(zone: String, _ volume: Int) async throws {
    try mutate("setZoneVolume", [zone, "\(volume)"], zones: [zone]) { state, _ in
      guard state.zones[zone] != nil else { throw SonosError.notFound(zone) }
      state.zones[zone]?.volume = min(100, max(0, volume))
    }
  }

  public func setZoneMute(zone: String, _ muted: Bool) async throws {
    try mutate("setZoneMute", [zone, "\(muted)"], zones: [zone]) { state, _ in
      guard state.zones[zone] != nil else { throw SonosError.notFound(zone) }
      state.zones[zone]?.muted = muted
      if let coordinator = Self.coordinator(of: zone, in: state), let g = state.groups[coordinator] {
        state.groups[coordinator]?.muted = g.members.allSatisfy { state.zones[$0]?.muted == true }
      }
    }
  }

  public func join(zone: String, to coordinator: String) async throws {
    try mutate("join", [zone, coordinator], zones: [zone, coordinator]) { state, now in
      guard state.zones[zone] != nil else { throw SonosError.notFound(zone) }
      guard let target = Self.coordinator(of: coordinator, in: state) else {
        throw SonosError.notFound(coordinator)
      }
      guard target != zone, state.groups[target]?.members.contains(zone) != true else { return }
      Self.detach(zone, in: &state, now: now)
      state.groups[zone] = nil
      state.groups[target]?.members.append(zone)
    }
  }

  public func leave(zone: String) async throws {
    try mutate("leave", [zone], zones: [zone]) { state, now in
      guard state.zones[zone] != nil else { throw SonosError.notFound(zone) }
      Self.detach(zone, in: &state, now: now)
    }
  }

  public func queue(group: String) async throws -> [QueueItem] {
    try mutate("queue", [group], group: group, publishes: false) { state, _ in
      (state.queues[group] ?? []).enumerated().map { QueueItem(position: $0.offset + 1, track: $0.element) }
    }
  }

  @discardableResult
  public func addToQueue(group: String, _ item: PlayableItem, position: Int, asNext: Bool) async throws -> Int {
    try mutate("addToQueue", [group, item.uri, "\(position)", "\(asNext)"], group: group) { state, _ in
      guard let g = state.groups[group] else { throw SonosError.notFound(group) }
      var queue = state.queues[group] ?? []
      let tracks = Self.expand(item, state: state)
      guard !tracks.isEmpty else { throw SonosError.upnp(code: 714, action: "AddURIToQueue") }
      var insertAt = position
      if insertAt == 0, asNext {
        let onQueue = SonosURIs.isOwnQueue(g.transportURI, coordinator: group)
        insertAt = onQueue ? (g.queueTrackNumber ?? 0) + 1 : 0
      }
      if insertAt <= 0 || insertAt > queue.count { insertAt = queue.count + 1 }
      queue.insert(contentsOf: tracks, at: insertAt - 1)
      state.queues[group] = queue
      if let current = g.queueTrackNumber, insertAt <= current {
        state.groups[group]?.queueTrackNumber = current + tracks.count
      }
      return insertAt
    }
  }

  public func removeFromQueue(group: String, trackNumber: Int) async throws {
    try mutate("removeFromQueue", [group, "\(trackNumber)"], group: group) { state, now in
      var queue = state.queues[group] ?? []
      guard trackNumber >= 1, trackNumber <= queue.count else {
        throw SonosError.upnp(code: 701, action: "RemoveTrackFromQueue")
      }
      queue.remove(at: trackNumber - 1)
      state.queues[group] = queue
      guard var g = state.groups[group], let current = g.queueTrackNumber,
        SonosURIs.isOwnQueue(g.transportURI, coordinator: group)
      else { return }
      if trackNumber < current {
        g.queueTrackNumber = current - 1
      } else if trackNumber == current {
        if queue.isEmpty {
          g.queueTrackNumber = nil
          g.transportState = .stopped
          g.position = nil
        } else {
          g.queueTrackNumber = min(current, queue.count)
          g.position = 0
          g.positionUpdatedAt = now
        }
      }
      state.groups[group] = g
    }
  }

  public func reorderQueue(group: String, start: Int, count: Int, insertBefore: Int) async throws {
    try mutate("reorderQueue", [group, "\(start)", "\(count)", "\(insertBefore)"], group: group) {
      state, _ in
      let queue = state.queues[group] ?? []
      guard start >= 1, count >= 1, start + count - 1 <= queue.count, insertBefore >= 1,
        insertBefore <= queue.count + 1
      else { throw SonosError.upnp(code: 701, action: "ReorderTracksInQueue") }
      var tagged = Array(queue.enumerated())
      let moving = Array(tagged[(start - 1)..<(start - 1 + count)])
      tagged.removeSubrange((start - 1)..<(start - 1 + count))
      let target = insertBefore > start ? insertBefore - 1 - count : insertBefore - 1
      tagged.insert(contentsOf: moving, at: max(0, min(target, tagged.count)))
      state.queues[group] = tagged.map(\.element)
      if let current = state.groups[group]?.queueTrackNumber,
        let index = tagged.firstIndex(where: { $0.offset == current - 1 })
      {
        state.groups[group]?.queueTrackNumber = index + 1
      }
    }
  }

  public func clearQueue(group: String) async throws {
    try mutate("clearQueue", [group], group: group) { state, _ in
      state.queues[group] = []
      guard var g = state.groups[group], SonosURIs.isOwnQueue(g.transportURI, coordinator: group)
      else { return }
      g.queueTrackNumber = nil
      g.position = nil
      g.transportState = .stopped
      state.groups[group] = g
    }
  }

  public func playFromQueue(group: String, trackNumber: Int) async throws {
    try mutate("playFromQueue", [group, "\(trackNumber)"], group: group) { state, now in
      guard var g = state.groups[group] else { throw SonosError.notFound(group) }
      let queue = state.queues[group] ?? []
      guard trackNumber >= 1, trackNumber <= queue.count else {
        throw SonosError.upnp(code: 711, action: "Seek")
      }
      g.transportURI = SonosURIs.queueURI(coordinator: group)
      g.directTrack = nil
      g.queueTrackNumber = trackNumber
      g.position = 0
      g.positionUpdatedAt = now
      g.transportState = .playing
      state.groups[group] = g
    }
  }

  public func playURI(group: String, _ item: PlayableItem) async throws {
    try mutate("playURI", [group, item.uri], group: group) { state, now in
      guard var g = state.groups[group] else { throw SonosError.notFound(group) }
      let entry = DIDL.parse(item.metadata).first
      let track = Track(entry: entry, uri: item.uri, baseURL: nil) ?? Track(uri: item.uri)
      g.transportURI = item.uri
      g.directTrack = track
      g.queueTrackNumber = nil
      g.position = SonosURIs.isStream(item.uri) ? nil : 0
      g.positionUpdatedAt = now
      g.transportState = .playing
      state.groups[group] = g
    }
  }

  public func browse(_ objectID: String, start: Int, count: Int) async throws -> BrowsePage {
    try mutate("browse", [objectID, "\(start)", "\(count)"], publishes: false) { state, _ in
      guard let items = state.browse[objectID] else {
        throw SonosError.upnp(code: 701, action: "Browse")
      }
      let lower = min(max(0, start), items.count)
      let upper = min(items.count, lower + max(0, count))
      return BrowsePage(items: Array(items[lower..<upper]), totalMatches: items.count)
    }
  }

  public func browseMetadata(_ objectID: String) async throws -> BrowseItem? {
    try mutate("browseMetadata", [objectID], publishes: false) { state, _ in
      state.browse.values.lazy.flatMap { $0 }.first { $0.id == objectID }
    }
  }

  public func serviceAccount(serviceID: Int) async -> ServiceAccount? {
    state.withLock { state in
      state.calls.append(Call("serviceAccount", ["\(serviceID)"]))
      let favourites = (state.browse["FV:2"] ?? []).compactMap { item in
        item.uri.map { (uri: $0, metadata: item.metadata) }
      }
      let queued = state.queues.values.flatMap { $0.map { (uri: $0.uri, metadata: String?.none) } }
      return ServiceAccount.learn(serviceID: serviceID, from: favourites + queued)
    }
  }

  public func appleMusicAccountSerial() async -> Int? {
    state.withLock { state in
      state.calls.append(Call("appleMusicAccountSerial"))
      let uris =
        (state.browse["FV:2"] ?? []).compactMap(\.uri) + state.queues.values.flatMap { $0.map(\.uri) }
      return uris.lazy.compactMap {
        SonosURIs.accountSerial(in: $0, serviceID: ServiceItems.AppleMusic.serviceID)
      }.first
    }
  }

  // MARK: Engine

  /// Logs the call, applies injected failures and reachability, runs `body`, then publishes.
  private func mutate<T: Sendable>(
    _ action: String, _ arguments: [String], group: String? = nil, zones: [String] = [],
    publishes: Bool = true, _ body: (inout State, Date) throws -> T
  ) throws -> T {
    tick()
    let now = clock()
    let result: Result<T, any Error> = state.withLock { state in
      state.calls.append(Call(action, arguments))
      if var queued = state.failures[action], !queued.isEmpty {
        let error = queued.removeFirst()
        state.failures[action] = queued
        return .failure(error)
      }
      var touched = zones
      if let group {
        guard state.groups[group] != nil else { return .failure(SonosError.notFound("group \(group)")) }
        touched.append(group)
      }
      for zone in touched {
        if let found = state.zones[zone], found.unreachable {
          return .failure(SonosError.unreachable(found.name))
        }
      }
      let adjusted = now.addingTimeInterval(state.clockOffset)
      return Result { try body(&state, adjusted) }
    }
    if publishes { publish() }
    return try result.get()
  }

  private func publish() {
    let now = clock()
    let snapshot = state.withLock { Self.snapshot(of: $0, now: now.addingTimeInterval($0.clockOffset)) }
    broadcaster.publish { current in
      current.householdID = snapshot.householdID
      current.zones = snapshot.zones
      current.groups = snapshot.groups
      current.ready = snapshot.ready
    }
  }

  /// Rolls playing queues forward to where the clock says they are.
  private func tick() {
    let now = clock()
    state.withLock { state in
      let adjusted = now.addingTimeInterval(state.clockOffset)
      for id in state.groups.keys {
        guard var g = state.groups[id], g.transportState == .playing,
          SonosURIs.isOwnQueue(g.transportURI, coordinator: id), var number = g.queueTrackNumber
        else { continue }
        let queue = state.queues[id] ?? []
        var elapsed = (g.position ?? 0) + adjusted.timeIntervalSince(g.positionUpdatedAt)
        var rolled = false
        while number <= queue.count, let duration = queue[number - 1].duration, duration > 0,
          elapsed >= duration
        {
          elapsed -= duration
          rolled = true
          switch g.playMode.repeatMode {
          case .one: break
          case .all: number = number % queue.count + 1
          case .off: number += 1
          }
        }
        guard rolled else { continue }
        if number > queue.count {
          g.transportState = .stopped
          g.queueTrackNumber = 1
          g.position = 0
        } else {
          g.queueTrackNumber = number
          g.position = elapsed
        }
        g.positionUpdatedAt = adjusted
        state.groups[id] = g
      }
    }
    publish()
  }

  static func snapshot(of state: State, now: Date) -> HouseholdSnapshot {
    let zones = state.zones.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    let groups = state.groups.values.compactMap { g -> Group? in
      guard let coordinator = state.zones[g.coordinator] else { return nil }
      let others = g.members.filter { $0 != g.coordinator }.compactMap { state.zones[$0] }
        .sorted { $0.name < $1.name }.map(\.id)
      let track = currentTrack(of: g, state: state)
      let kind = SonosURIs.classify(transportURI: g.transportURI, trackURI: track?.uri)
      return Group(
        coordinatorZoneID: coordinator.id, memberZoneIDs: [coordinator.id] + others,
        transportState: g.transportState, playbackKind: kind, playMode: g.playMode,
        crossfade: g.crossfade, currentTrack: track,
        queueTrackNumber: kind == .queue ? g.queueTrackNumber : nil, position: g.position,
        positionUpdatedAt: g.positionUpdatedAt, volume: groupVolume(g, state: state),
        muted: g.muted)
    }.sorted { lhs, rhs in
      let l = state.zones[lhs.coordinatorZoneID]?.name ?? ""
      let r = state.zones[rhs.coordinatorZoneID]?.name ?? ""
      return (l, lhs.id) < (r, rhs.id)
    }
    return HouseholdSnapshot(
      householdID: state.householdID, zones: zones, groups: groups, ready: state.ready)
  }

  static func currentTrack(of g: GroupState, state: State) -> Track? {
    if SonosURIs.isOwnQueue(g.transportURI, coordinator: g.coordinator) {
      guard let number = g.queueTrackNumber, let queue = state.queues[g.coordinator],
        number >= 1, number <= queue.count
      else { return nil }
      return queue[number - 1]
    }
    return g.directTrack
  }

  static func groupVolume(_ g: GroupState, state: State) -> Int {
    let volumes = g.members.compactMap { state.zones[$0]?.volume }
    guard !volumes.isEmpty else { return 0 }
    return Int((Double(volumes.reduce(0, +)) / Double(volumes.count)).rounded())
  }

  static func position(of g: GroupState, state: State, now: Date) -> TimeInterval? {
    guard let position = g.position else { return nil }
    guard g.transportState == .playing else { return position }
    return position + now.timeIntervalSince(g.positionUpdatedAt)
  }

  static func coordinator(of zone: String, in state: State) -> String? {
    state.groups.values.first { $0.members.contains(zone) }?.coordinator
  }

  /// Takes `zone` out of its group. A departing coordinator hands playback to the next member
  /// (by name); the zone itself ends up alone and stopped.
  static func detach(_ zone: String, in state: inout State, now: Date) {
    guard let coordinator = coordinator(of: zone, in: state), var group = state.groups[coordinator]
    else { return }
    guard group.members.count > 1 else { return }
    group.members.removeAll { $0 == zone }
    if coordinator == zone {
      let heir = group.members.compactMap { state.zones[$0] }.sorted { $0.name < $1.name }[0].id
      state.groups[zone] = nil
      var inherited = group
      inherited.coordinator = heir
      state.queues[heir] = state.queues[zone] ?? []
      if SonosURIs.isOwnQueue(group.transportURI, coordinator: zone) {
        inherited.transportURI = SonosURIs.queueURI(coordinator: heir)
      }
      state.groups[heir] = inherited
      var alone = GroupState(coordinator: zone, members: [zone], positionUpdatedAt: now)
      alone.transportURI = SonosURIs.isOwnQueue(group.transportURI, coordinator: zone)
        ? group.transportURI : nil
      state.groups[zone] = alone
    } else {
      state.groups[coordinator] = group
      state.groups[zone] = GroupState(coordinator: zone, members: [zone], positionUpdatedAt: now)
    }
  }

  static func step(_ id: String, by delta: Int, in state: inout State, now: Date) throws {
    guard var g = state.groups[id] else { throw SonosError.notFound(id) }
    let queue = state.queues[id] ?? []
    guard SonosURIs.isOwnQueue(g.transportURI, coordinator: id), let number = g.queueTrackNumber,
      !queue.isEmpty
    else { throw SonosError.upnp(code: 701, action: delta > 0 ? "Next" : "Previous") }
    var next = number + delta
    if delta < 0, let position = position(of: g, state: state, now: now), position > 3 {
      next = number
    }
    if next > queue.count {
      guard g.playMode.repeatMode != .off else {
        throw SonosError.upnp(code: 711, action: "Next")
      }
      next = 1
    }
    if next < 1 { next = g.playMode.repeatMode == .off ? 1 : queue.count }
    g.queueTrackNumber = next
    g.position = 0
    g.positionUpdatedAt = now
    state.groups[id] = g
  }

  static func expand(_ item: PlayableItem, state: State) -> [Track] {
    if let tracks = state.containers[item.uri] { return tracks }
    let entry = DIDL.parse(item.metadata).first
    if entry?.isContainer == true || SonosURIs.isContainer(item.uri) { return [] }
    return [Track(entry: entry, uri: item.uri, baseURL: nil) ?? Track(uri: item.uri)]
  }
}
