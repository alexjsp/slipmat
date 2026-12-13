import Foundation
import Synchronization

/// A Sonos household on the LAN, over UPnP.
///
/// `start()` reads the topology from the first cached speaker that answers (or the first one
/// Bonjour finds), then reads every group's state in parallel. Live updates come from GENA event
/// subscriptions, served by a small HTTP listener; a poll keeps playing groups' positions right
/// and backstops everything when events can't get through (Simulator, firewalls).
///
/// Persist `knownLocations` and pass it back in next launch to skip waiting for Bonjour.
public final class RealSonosHousehold: SonosHousehold, Sendable {
  private let engine: HouseholdEngine
  private let broadcaster: SnapshotBroadcaster
  private let locations: LocationStore

  /// - Parameters:
  ///   - knownLocations: speakers from a previous run, tried first.
  ///   - seedHosts: hand-entered speaker addresses (`10.0.0.5`), for when Bonjour can't see any.
  ///   - discoversWithBonjour: browse `_sonos._tcp` as well as trying the above.
  ///   - subscribesToEvents: subscribe to GENA events (otherwise poll only).
  public init(
    knownLocations: [SpeakerLocation] = [], seedHosts: [String] = [],
    discoversWithBonjour: Bool = true, subscribesToEvents: Bool = true
  ) {
    let broadcaster = SnapshotBroadcaster()
    let locations = LocationStore(knownLocations)
    self.broadcaster = broadcaster
    self.locations = locations
    engine = HouseholdEngine(
      seeds: knownLocations + seedHosts.compactMap(SpeakerLocation.init(host:)),
      broadcaster: broadcaster, discoversWithBonjour: discoversWithBonjour,
      subscribesToEvents: subscribesToEvents,
      onLocations: { new in locations.value.withLock { $0 = new } })
  }

  /// Every visible speaker in the household as last read. Persist it for the next launch.
  public var knownLocations: [SpeakerLocation] { locations.value.withLock { $0 } }

  public func snapshots() -> AsyncStream<HouseholdSnapshot> { broadcaster.stream() }
  public var currentSnapshot: HouseholdSnapshot { broadcaster.current }

  public func start() async { await engine.start() }
  public func suspend() async { await engine.suspend() }
  public func refresh() async { await engine.refresh() }

  public func play(group: String) async throws { try await engine.play(group) }
  public func pause(group: String) async throws { try await engine.pause(group) }
  public func next(group: String) async throws { try await engine.skip(group, forward: true) }
  public func previous(group: String) async throws { try await engine.skip(group, forward: false) }
  public func seek(group: String, to seconds: TimeInterval) async throws {
    try await engine.seek(group, to: seconds)
  }
  public func setPlayMode(group: String, _ mode: PlayMode) async throws {
    try await engine.setPlayMode(group, mode)
  }
  public func setCrossfade(group: String, _ on: Bool) async throws {
    try await engine.setCrossfade(group, on)
  }

  public func setGroupVolume(group: String, _ volume: Int) async throws {
    try await engine.setGroupVolume(group, volume)
  }
  public func setGroupMute(group: String, _ muted: Bool) async throws {
    try await engine.setGroupMute(group, muted)
  }
  public func setZoneVolume(zone: String, _ volume: Int) async throws {
    try await engine.setZoneVolume(zone, volume)
  }
  public func setZoneMute(zone: String, _ muted: Bool) async throws {
    try await engine.setZoneMute(zone, muted)
  }

  public func join(zone: String, to coordinator: String) async throws {
    try await engine.join(zone, to: coordinator)
  }
  public func leave(zone: String) async throws { try await engine.leave(zone) }

  public func queue(group: String) async throws -> [QueueItem] { try await engine.queue(group) }
  @discardableResult
  public func addToQueue(group: String, _ item: PlayableItem, position: Int, asNext: Bool)
    async throws -> Int
  {
    try await engine.addToQueue(group, item, position: position, asNext: asNext)
  }
  public func removeFromQueue(group: String, trackNumber: Int) async throws {
    try await engine.removeFromQueue(group, trackNumber: trackNumber)
  }
  public func reorderQueue(group: String, start: Int, count: Int, insertBefore: Int) async throws {
    try await engine.reorderQueue(group, start: start, count: count, insertBefore: insertBefore)
  }
  public func clearQueue(group: String) async throws { try await engine.clearQueue(group) }
  public func playFromQueue(group: String, trackNumber: Int) async throws {
    try await engine.playFromQueue(group, trackNumber: trackNumber)
  }
  public func playURI(group: String, _ item: PlayableItem) async throws {
    try await engine.playURI(group, item)
  }

  public func browse(_ objectID: String, start: Int, count: Int) async throws -> BrowsePage {
    try await engine.browse(objectID, start: start, count: count)
  }

  public func browseMetadata(_ objectID: String) async throws -> BrowseItem? {
    try await engine.browseMetadata(objectID)
  }

  public func appleMusicAccountSerial() async -> Int? {
    await engine.serviceAccount(ServiceItems.AppleMusic.serviceID)?.serial
  }

  public func serviceAccount(serviceID: Int) async -> ServiceAccount? {
    await engine.serviceAccount(serviceID)
  }

  deinit {
    // Drop subscriptions and stop the listener even if nobody called `suspend()`.
    let engine = engine
    Task { await engine.suspend() }
  }
}

final class LocationStore: Sendable {
  let value: Mutex<[SpeakerLocation]>
  init(_ initial: [SpeakerLocation]) { value = Mutex(initial) }
}

// MARK: - Engine

/// What the household knows about one group's playback, beyond the topology.
struct GroupRuntime: Sendable, Hashable {
  var transportState: TransportState = .stopped
  var transportURI: String?
  var trackURI: String?
  var track: Track?
  var queueTrackNumber: Int?
  var position: TimeInterval?
  var positionUpdatedAt = Date()
  var playMode: PlayMode = .normal
  var crossfade = false
  var volume: Int?
  var muted = false
}

struct ZoneRuntime: Sendable, Hashable {
  var volume = 0
  var muted = false
  var unreachable = false
}

actor HouseholdEngine {
  /// Position is never evented, so playing groups are polled for it.
  static let pollInterval: Duration = .milliseconds(2500)
  /// Without events for this long, the poll also re-reads everything.
  static let eventStaleness: TimeInterval = 30
  static let topologyInterval: TimeInterval = 60

  private let soap = SOAPClient()
  private let gena: GENAClient
  private let broadcaster: SnapshotBroadcaster
  private let onLocations: @Sendable ([SpeakerLocation]) -> Void
  private let discoversWithBonjour: Bool
  private let subscribesToEvents: Bool

  private var seeds: [SpeakerLocation]
  private var householdID: String?
  private var topology: Topology?
  private var zones: [String: ZoneRuntime] = [:]
  private var groups: [String: GroupRuntime] = [:]
  private var ready = false
  private var lastGoodSource: URL?
  private var serviceAccounts: [Int: ServiceAccount] = [:]

  private var started = false
  /// Bumped by every `start()` and `suspend()`. Work that awaited across one (a connect, a
  /// SUBSCRIBE, the event listener starting) checks it before installing anything, so a quick
  /// background/foreground can't leave two poll loops or orphaned subscriptions behind.
  private var epoch = 0
  private var tasks: [Task<Void, Never>] = []
  private var connecting: Task<Bool, Never>?
  private var eventServer: EventServer?
  private var eventServerStarting: Task<URL?, Never>?
  private var callbackBase: URL?
  private var subscriptions: [String: (key: SubscriptionKey, sub: GENAClient.Subscription)] = [:]
  /// Subscription ids with a SUBSCRIBE in flight, so overlapping syncs don't subscribe twice.
  private var subscribing: Set<String> = []
  private var lastEventAt: Date?
  private var lastFullRead = Date.distantPast
  private var lastTopologyRead = Date.distantPast
  private var topologyRefreshQueued = false

  struct SubscriptionKey: Hashable, Sendable {
    var deviceID: String
    var baseURL: URL
    var service: SonosService
    var id: String { "\(deviceID)/\(service.rawValue)" }
  }

  init(
    seeds: [SpeakerLocation], broadcaster: SnapshotBroadcaster, discoversWithBonjour: Bool,
    subscribesToEvents: Bool, onLocations: @escaping @Sendable ([SpeakerLocation]) -> Void
  ) {
    self.seeds = seeds
    self.broadcaster = broadcaster
    self.discoversWithBonjour = discoversWithBonjour
    self.subscribesToEvents = subscribesToEvents
    self.onLocations = onLocations
    gena = GENAClient(session: soap.session)
    householdID = seeds.lazy.compactMap(\.householdID).first
  }

  // MARK: Lifecycle

  func start() async {
    guard !started else { return }
    started = true
    epoch += 1
    let current = epoch
    if discoversWithBonjour { tasks.append(discoveryTask()) }
    // After a suspend, the speakers we last saw are the best bet.
    _ = await connectOnce((topology?.locations ?? []) + seeds)
    // A suspend (and maybe another start) happened while connecting: that start owns the poll.
    guard started, epoch == current else { return }
    tasks.append(pollTask(epoch: current))
  }

  func suspend() async {
    guard started else { return }
    started = false
    epoch += 1
    for task in tasks { task.cancel() }
    tasks = []
    connecting?.cancel()
    connecting = nil
    // Stop listening before the (slow) unsubscribes, so a resume meanwhile starts afresh.
    eventServerStarting?.cancel()
    eventServerStarting = nil
    eventServer?.stop()
    eventServer = nil
    callbackBase = nil
    subscribing = []
    // What's held now goes stale in the background; a resumed app waits for a fresh read.
    if ready {
      ready = false
      publish()
    }
    let active = subscriptions.values
    subscriptions = [:]
    await withTaskGroup(of: Void.self) { group in
      for (key, sub) in active {
        group.addTask { [gena] in await gena.unsubscribe(key.baseURL, key.service, sid: sub.sid) }
      }
    }
  }

  func refresh() async {
    let current = epoch
    guard topology != nil else {
      _ = await connectOnce(seeds)
      return
    }
    let read = await readTopology()
    await readAllState()
    if read { markReady(epoch: current) }
  }

  /// One connect at a time: a caller arriving while one runs waits for it.
  private func connectOnce(_ candidates: [SpeakerLocation]) async -> Bool {
    if let connecting { return await connecting.value }
    let task = Task { await self.connect(candidates) }
    connecting = task
    let connected = await task.value
    if connecting == task { connecting = nil }
    return connected
  }

  /// Reads topology from the first candidate that answers, then everything else.
  private func connect(_ candidates: [SpeakerLocation]) async -> Bool {
    let current = epoch
    let urls = Self.unique(candidates.map(\.baseURL))
    guard !urls.isEmpty else { return false }
    let soap = soap
    let found: (URL, Topology)? = await withTaskGroup(of: (URL, Topology)?.self) { group in
      for url in urls {
        group.addTask { try? await (url, Self.fetchTopology(soap, url)) }
      }
      for await result in group {
        if let result {
          group.cancelAll()
          return result
        }
      }
      return nil
    }
    guard epoch == current, let (url, topology) = found else { return false }
    lastGoodSource = url
    apply(topology)
    // Publish what's known after a moment even if one slow speaker holds up the state reads.
    let readyTimer = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(1200))
      await self?.markReady(epoch: current)
    }
    await readAllState()
    readyTimer.cancel()
    guard epoch == current else { return false }
    markReady(epoch: current)
    if subscribesToEvents { await syncSubscriptions() }
    return true
  }

  private func markReady(epoch current: Int) {
    guard epoch == current, !ready else { return }
    ready = true
    publish()
  }

  /// Holds the engine weakly between speakers, so a household nobody suspended can still go.
  private func discoveryTask() -> Task<Void, Never> {
    Task { [weak self] in
      for await location in SonosDiscovery.speakers() {
        guard !Task.isCancelled, let self else { return }
        await self.discovered(location)
      }
    }
  }

  private func discovered(_ location: SpeakerLocation) async {
    guard started else { return }
    if let id = householdID, let other = location.householdID, id != other { return }
    if householdID == nil { householdID = location.householdID }
    if !seeds.contains(where: { $0.baseURL == location.baseURL }) { seeds.append(location) }
    if !ready {
      _ = await connectOnce([location] + (topology?.locations ?? []))
    } else if let topology, topology.zones[location.uuid]?.baseURL != location.baseURL,
      topology.zones[location.uuid] != nil
    {
      // A speaker came back on a new address.
      queueTopologyRefresh()
    }
  }

  /// Holds the engine only while polling, and ends with the epoch it was started in.
  private func pollTask(epoch current: Int) -> Task<Void, Never> {
    Task { [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(for: HouseholdEngine.pollInterval)
        guard !Task.isCancelled, let self, await self.poll(epoch: current) else { return }
      }
    }
  }

  /// One poll. Returns false once the loop should stop.
  private func poll(epoch current: Int) async -> Bool {
    guard started, epoch == current else { return false }
    guard ready, topology != nil else {
      // Not connected yet (or not since a resume): keep trying every speaker known.
      _ = await connectOnce((topology?.locations ?? []) + seeds)
      return started && epoch == current
    }
    let now = Date()
    let eventsStale = lastEventAt.map { now.timeIntervalSince($0) > Self.eventStaleness } ?? true
    if now.timeIntervalSince(lastTopologyRead) > Self.topologyInterval {
      await readTopology()
    }
    if eventsStale, now.timeIntervalSince(lastFullRead) > 10 {
      await readAllState()
    } else {
      await pollActiveGroups(full: eventsStale)
    }
    if subscribesToEvents { await renewSubscriptions() }
    return started && epoch == current
  }

  // MARK: Reading state

  static func fetchTopology(_ soap: SOAPClient, _ url: URL) async throws -> Topology {
    let out = try await soap.call(url, .zoneGroupTopology, "GetZoneGroupState")
    guard let xml = out["ZoneGroupState"], let topology = Topology.parse(xml),
      !topology.groups.isEmpty
    else { throw SonosError.invalidResponse("GetZoneGroupState") }
    return topology
  }

  @discardableResult
  private func readTopology() async -> Bool {
    lastTopologyRead = Date()
    var candidates = [lastGoodSource].compactMap { $0 }
    candidates += topology?.zones.values.filter { zones[$0.id]?.unreachable != true }.map(\.baseURL) ?? []
    candidates += seeds.map(\.baseURL)
    for url in Self.unique(candidates).prefix(4) {
      if let topology = try? await Self.fetchTopology(soap, url) {
        lastGoodSource = url
        let newGroups = apply(topology)
        await withTaskGroup(of: Void.self) { group in
          for id in newGroups { group.addTask { await self.readGroup(id) } }
        }
        if subscribesToEvents { await syncSubscriptions() }
        return true
      }
    }
    return false
  }

  /// Installs a topology. Returns groups that weren't there before (their state is unknown).
  @discardableResult
  private func apply(_ new: Topology) -> [String] {
    let previous = Set(groups.keys)
    var merged = new
    // A home-theatre zone is also one that has been seen playing TV.
    for (id, zone) in merged.zones where !zone.isHomeTheater {
      if topology?.zones[id]?.isHomeTheater == true { merged.zones[id]?.isHomeTheater = true }
    }
    topology = merged
    for id in merged.zones.keys where zones[id] == nil { zones[id] = ZoneRuntime() }
    var fresh: [String] = []
    for group in merged.groups where !previous.contains(group.coordinatorZoneID) {
      groups[group.coordinatorZoneID] = GroupRuntime()
      fresh.append(group.coordinatorZoneID)
    }
    let live = Set(merged.groups.map(\.coordinatorZoneID))
    for id in groups.keys where !live.contains(id) { groups[id] = nil }
    onLocations(merged.locations.map { SpeakerLocation(uuid: $0.uuid, baseURL: $0.baseURL, householdID: householdID) })
    publish()
    return fresh
  }

  private func readAllState() async {
    guard let topology else { return }
    lastFullRead = Date()
    await withTaskGroup(of: Void.self) { group in
      for info in topology.groups {
        group.addTask { await self.readGroup(info.coordinatorZoneID) }
      }
      for zone in topology.zones.keys {
        group.addTask { await self.readZone(zone) }
      }
    }
  }

  private func pollActiveGroups(full: Bool) async {
    guard let topology else { return }
    let active = topology.groups.map(\.coordinatorZoneID).filter {
      groups[$0]?.transportState.isActive == true
    }
    await withTaskGroup(of: Void.self) { group in
      for id in active {
        group.addTask { full ? await self.readGroup(id) : await self.readPosition(id) }
      }
    }
  }

  private func readZone(_ id: String) async {
    guard let url = topology?.zones[id]?.baseURL else { return }
    let soap = soap
    async let volume = try? soap.call(
      url, .renderingControl, "GetVolume", [.init("InstanceID", 0), .init("Channel", "Master")])
    async let mute = try? soap.call(
      url, .renderingControl, "GetMute", [.init("InstanceID", 0), .init("Channel", "Master")])
    let (v, m) = await (volume, mute)
    guard v != nil || m != nil else {
      setReachable(url, false)
      return
    }
    var runtime = zones[id] ?? ZoneRuntime()
    if let value = v?["CurrentVolume"].flatMap(Int.init) { runtime.volume = value }
    if let value = m?["CurrentMute"] { runtime.muted = value == "1" }
    runtime.unreachable = false
    zones[id] = runtime
    publish()
  }

  private func readGroup(_ id: String) async {
    guard let info = topology?.group(id) else { return }
    let url = info.coordinatorURL
    let soap = soap
    let instance: [SOAPArgument] = [.init("InstanceID", 0)]
    async let transport = try? soap.call(url, .avTransport, "GetTransportInfo", instance)
    async let media = try? soap.call(url, .avTransport, "GetMediaInfo", instance)
    async let position = try? soap.call(url, .avTransport, "GetPositionInfo", instance)
    async let settings = try? soap.call(url, .avTransport, "GetTransportSettings", instance)
    async let crossfade = try? soap.call(url, .avTransport, "GetCrossfadeMode", instance)
    async let volume = try? soap.call(url, .groupRenderingControl, "GetGroupVolume", instance)
    async let mute = try? soap.call(url, .groupRenderingControl, "GetGroupMute", instance)
    let results = await (transport, media, position, settings, crossfade, volume, mute)
    guard results.0 != nil || results.2 != nil else {
      setReachable(url, false)
      return
    }
    guard var runtime = groups[id] else { return }
    if let state = results.0?["CurrentTransportState"] {
      runtime.transportState = Self.transportState(state)
    }
    if let uri = results.1?["CurrentURI"] { runtime.transportURI = uri.isEmpty ? nil : uri }
    if let out = results.2 { applyPositionInfo(out, to: &runtime, baseURL: url) }
    if let mode = results.3?["PlayMode"].flatMap(PlayMode.init(rawValue:)) { runtime.playMode = mode }
    if let value = results.4?["CrossfadeMode"] { runtime.crossfade = value == "1" }
    if let value = results.5?["CurrentVolume"].flatMap(Int.init) { runtime.volume = value }
    if let value = results.6?["CurrentMute"] { runtime.muted = value == "1" }
    // A radio track often has no title of its own; the station's is in the media metadata.
    if runtime.track?.title == nil, let metadata = results.1?["CurrentURIMetaData"],
      let station = DIDL.parse(metadata).first, !station.title.isEmpty
    {
      runtime.track?.title = station.title
      if runtime.track?.artURL == nil {
        runtime.track?.artURL = SonosURL.art(station.albumArtURI, baseURL: url)
      }
    }
    groups[id] = runtime
    setReachable(url, true)
    noteHomeTheater(id)
    publish()
  }

  private func readPosition(_ id: String) async {
    guard let url = topology?.group(id)?.coordinatorURL else { return }
    guard
      let out = try? await soap.call(url, .avTransport, "GetPositionInfo", [.init("InstanceID", 0)]),
      var runtime = groups[id]
    else { return }
    applyPositionInfo(out, to: &runtime, baseURL: url)
    groups[id] = runtime
    publish()
  }

  private func applyPositionInfo(_ out: [String: String], to runtime: inout GroupRuntime, baseURL: URL) {
    let uri = out["TrackURI"].flatMap { $0.isEmpty ? nil : $0 }
    let now = Date()
    let previous = runtime.transportState == .playing && runtime.trackURI == uri
      ? runtime.position.map { $0 + now.timeIntervalSince(runtime.positionUpdatedAt) }
      : nil
    let entry = out["TrackMetaData"].flatMap { DIDL.parse($0).first }
    runtime.trackURI = uri
    let station = runtime.track?.title
    runtime.track = uri == nil && entry == nil
      ? nil
      : Track(entry: entry, uri: uri ?? "", baseURL: baseURL, duration: SonosTime.parse(out["TrackDuration"]))
    if runtime.track?.title == nil, let station, SonosURIs.isStream(runtime.transportURI) {
      runtime.track?.title = station
    }
    runtime.queueTrackNumber = out["Track"].flatMap(Int.init).flatMap { $0 > 0 ? $0 : nil }
    runtime.position = SonosTime.parse(out["RelTime"]).map {
      Self.smoothedPosition(reported: $0, extrapolated: previous)
    }
    runtime.positionUpdatedAt = now
  }

  /// Sonos reports elapsed time in whole seconds, cut off rather than rounded, so the true
  /// position is somewhere in `reported..<reported + 1`. Re-anchoring to each report shifts the
  /// clock by up to a second every poll and the displayed time ticks unevenly; instead keep the
  /// running extrapolation, nudged just enough to stay inside that window. A position well
  /// outside it means a seek or a new track, so take the report.
  static func smoothedPosition(reported: TimeInterval, extrapolated: TimeInterval?) -> TimeInterval {
    guard let extrapolated, extrapolated > reported - 1, extrapolated < reported + 2 else {
      return reported
    }
    return min(max(extrapolated, reported), reported + 0.99)
  }

  static func transportState(_ value: String) -> TransportState {
    TransportState(rawValue: value) ?? .stopped
  }

  private func noteHomeTheater(_ id: String) {
    guard let runtime = groups[id], SonosURIs.isTV(runtime.trackURI) || SonosURIs.isTV(runtime.transportURI),
      topology?.zones[id]?.isHomeTheater == false
    else { return }
    topology?.zones[id]?.isHomeTheater = true
  }

  private func setReachable(_ url: URL, _ reachable: Bool) {
    guard let topology else { return }
    for zone in topology.zones.values where zone.baseURL == url {
      zones[zone.id, default: ZoneRuntime()].unreachable = !reachable
    }
    publish()
  }

  // MARK: Snapshot

  private func publish() {
    let snapshot = makeSnapshot()
    broadcaster.publish { current in
      current.householdID = snapshot.householdID
      current.zones = snapshot.zones
      current.groups = snapshot.groups
      current.ready = snapshot.ready
    }
  }

  func makeSnapshot() -> HouseholdSnapshot {
    guard let topology else { return HouseholdSnapshot(householdID: householdID, ready: ready) }
    let zoneList = topology.zones.values.map { info in
      let runtime = zones[info.id] ?? ZoneRuntime()
      return Zone(
        id: info.id, name: info.name, volume: runtime.volume, muted: runtime.muted,
        unreachable: runtime.unreachable, bondedDeviceCount: info.bondedDeviceCount,
        isHomeTheater: info.isHomeTheater, baseURL: info.baseURL)
    }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    let groupList = topology.groups.map { info -> Group in
      let runtime = groups[info.coordinatorZoneID] ?? GroupRuntime()
      let kind = SonosURIs.classify(transportURI: runtime.transportURI, trackURI: runtime.trackURI)
      let fallbackVolume = info.memberZoneIDs.compactMap { zones[$0]?.volume }
      return Group(
        coordinatorZoneID: info.coordinatorZoneID, memberZoneIDs: info.memberZoneIDs,
        transportState: runtime.transportState, playbackKind: kind, playMode: runtime.playMode,
        crossfade: runtime.crossfade, currentTrack: runtime.track,
        queueTrackNumber: kind == .queue ? runtime.queueTrackNumber : nil,
        position: runtime.position, positionUpdatedAt: runtime.positionUpdatedAt,
        volume: runtime.volume
          ?? (fallbackVolume.isEmpty ? 0 : fallbackVolume.reduce(0, +) / fallbackVolume.count),
        muted: runtime.muted)
    }.sorted {
      (topology.zones[$0.id]?.name ?? "", $0.id) < (topology.zones[$1.id]?.name ?? "", $1.id)
    }
    return HouseholdSnapshot(householdID: householdID, zones: zoneList, groups: groupList, ready: ready)
  }

  // MARK: Events

  /// The callback base for SUBSCRIBE. Concurrent callers share one listener start-up.
  private func ensureEventServer() async -> URL? {
    if let callbackBase { return callbackBase }
    if let starting = eventServerStarting { return await starting.value }
    let current = epoch
    let task = Task { await self.startEventServer(epoch: current) }
    eventServerStarting = task
    let url = await task.value
    if eventServerStarting == task { eventServerStarting = nil }
    return url
  }

  private func startEventServer(epoch current: Int) async -> URL? {
    guard let host = lastGoodSource?.host(), let local = LocalAddress.toward(host) else { return nil }
    let server: EventServer
    let port: UInt16
    do {
      server = try EventServer { [weak self] notification in
        Task { await self?.handle(notification) }
      }
      port = try await server.start()
    } catch {
      return nil
    }
    guard started, epoch == current, !Task.isCancelled else {
      server.stop()
      return nil
    }
    eventServer = server
    callbackBase = URL(string: "http://\(local):\(port)")
    return callbackBase
  }

  private func desiredSubscriptions() -> [SubscriptionKey] {
    guard let topology else { return [] }
    var keys: [SubscriptionKey] = []
    for group in topology.groups {
      keys.append(.init(deviceID: group.coordinatorZoneID, baseURL: group.coordinatorURL, service: .avTransport))
      keys.append(
        .init(deviceID: group.coordinatorZoneID, baseURL: group.coordinatorURL, service: .groupRenderingControl))
    }
    for zone in topology.zones.values {
      keys.append(.init(deviceID: zone.id, baseURL: zone.baseURL, service: .renderingControl))
    }
    if let source = topology.zones.values.first(where: { $0.baseURL == lastGoodSource }) ?? topology.zones.values.first {
      keys.append(.init(deviceID: source.id, baseURL: source.baseURL, service: .zoneGroupTopology))
    }
    return keys
  }

  private func syncSubscriptions() async {
    let current = epoch
    guard started, let callback = await ensureEventServer(), started, epoch == current else { return }
    let desired = Dictionary(desiredSubscriptions().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    let stale = subscriptions.filter { id, entry in desired[id] != entry.key }
    for (id, entry) in stale {
      subscriptions[id] = nil
      Task { [gena] in await gena.unsubscribe(entry.key.baseURL, entry.key.service, sid: entry.sub.sid) }
    }
    let missing = desired.values.filter { subscriptions[$0.id] == nil && !subscribing.contains($0.id) }
    guard !missing.isEmpty else { return }
    subscribing.formUnion(missing.map(\.id))
    let gena = gena
    let results = await withTaskGroup(of: (SubscriptionKey, GENAClient.Subscription?).self) { group in
      for key in missing {
        let url = callback.appending(path: "\(key.deviceID)/\(key.service.rawValue)")
        group.addTask { (key, try? await gena.subscribe(key.baseURL, key.service, callback: url)) }
      }
      var results: [(SubscriptionKey, GENAClient.Subscription?)] = []
      for await result in group { results.append(result) }
      return results
    }
    let stillCurrent = started && epoch == current
    // Suspend already reset `subscribing`; a newer epoch's in-flight ids aren't ours to clear.
    if stillCurrent { subscribing.subtract(missing.map(\.id)) }
    let wanted = stillCurrent ? desiredSubscriptions() : []
    for (key, sub) in results {
      guard let sub else { continue }
      if stillCurrent, wanted.contains(key), subscriptions[key.id] == nil {
        subscriptions[key.id] = (key, sub)
      } else {
        // Suspended, regrouped or already covered while this SUBSCRIBE was out: don't leak it.
        Task { [gena] in await gena.unsubscribe(key.baseURL, key.service, sid: sub.sid) }
      }
    }
  }

  private func renewSubscriptions() async {
    let current = epoch
    let soon = Date().addingTimeInterval(120)
    let due = subscriptions.values.filter { $0.sub.expires < soon }
    for entry in due {
      let renewed = try? await gena.renew(entry.key.baseURL, entry.key.service, sid: entry.sub.sid)
      // Suspend unsubscribed everything it held; don't bring one back.
      guard started, epoch == current else { return }
      guard subscriptions[entry.key.id]?.sub.sid == entry.sub.sid else { continue }
      subscriptions[entry.key.id] = renewed.map { (entry.key, $0) }
    }
    if !due.isEmpty || subscriptions.count < desiredSubscriptions().count { await syncSubscriptions() }
  }

  func handle(_ notification: EventNotification) async {
    guard started, let (deviceID, service) = notification.target else { return }
    lastEventAt = Date()
    let properties = GENA.properties(notification.body)
    switch service {
    case .avTransport:
      guard let lastChange = properties["LastChange"], var runtime = groups[deviceID],
        let url = topology?.group(deviceID)?.coordinatorURL
      else { return }
      let changed = Self.applyAVTransport(GENA.lastChange(lastChange), to: &runtime, baseURL: url)
      groups[deviceID] = runtime
      noteHomeTheater(deviceID)
      publish()
      // Transport changes move the position; events don't carry it.
      if changed { await readPosition(deviceID) }
    case .renderingControl:
      guard let lastChange = properties["LastChange"] else { return }
      let values = GENA.lastChange(lastChange)
      guard zones[deviceID] != nil else { return }
      if let volume = values["Volume"].flatMap(Int.init) { zones[deviceID]?.volume = volume }
      if let mute = values["Mute"] { zones[deviceID]?.muted = mute == "1" }
      zones[deviceID]?.unreachable = false
      publish()
    case .groupRenderingControl:
      guard groups[deviceID] != nil else { return }
      if let volume = properties["GroupVolume"].flatMap(Int.init) { groups[deviceID]?.volume = volume }
      if let mute = properties["GroupMute"] { groups[deviceID]?.muted = mute == "1" }
      publish()
    case .zoneGroupTopology:
      if let xml = properties["ZoneGroupState"], let parsed = Topology.parse(xml), !parsed.groups.isEmpty,
        parsed != topology
      {
        let fresh = apply(parsed)
        for id in fresh { await readGroup(id) }
        await syncSubscriptions()
      } else if properties["ZoneGroupState"] == nil {
        queueTopologyRefresh()
      }
    case .contentDirectory, .musicServices:
      break
    }
  }

  /// Applies an AVTransport `LastChange`. Returns true when the position needs re-reading.
  static func applyAVTransport(_ values: [String: String], to runtime: inout GroupRuntime, baseURL: URL) -> Bool {
    var positionMoved = false
    if let state = values["TransportState"] {
      let new = transportState(state)
      if new != runtime.transportState { positionMoved = true }
      if new == .playing || runtime.transportState == .playing {
        // Freeze or restart the clock from where we think it is.
        runtime.position = Group(
          coordinatorZoneID: "", memberZoneIDs: [], transportState: runtime.transportState,
          playbackKind: .unknown, currentTrack: runtime.track, position: runtime.position,
          positionUpdatedAt: runtime.positionUpdatedAt, volume: 0
        ).position(at: Date())
        runtime.positionUpdatedAt = Date()
      }
      runtime.transportState = new
    }
    if let mode = values["CurrentPlayMode"].flatMap(PlayMode.init(rawValue:)) { runtime.playMode = mode }
    if let crossfade = values["CurrentCrossfadeMode"] { runtime.crossfade = crossfade == "1" }
    if let uri = values["AVTransportURI"] { runtime.transportURI = uri.isEmpty ? nil : uri }
    if let number = values["CurrentTrack"].flatMap(Int.init) {
      runtime.queueTrackNumber = number > 0 ? number : nil
    }
    if values["CurrentTrackURI"] != nil || values["CurrentTrackMetaData"] != nil {
      let uri = values["CurrentTrackURI"].flatMap { $0.isEmpty ? nil : $0 } ?? runtime.trackURI
      let entry = values["CurrentTrackMetaData"].flatMap { DIDL.parse($0).first }
      let duration = SonosTime.parse(values["CurrentTrackDuration"])
      // Only a different track resets the position; Sonos re-sends metadata on every change.
      if uri != runtime.trackURI {
        runtime.position = 0
        runtime.positionUpdatedAt = Date()
        positionMoved = true
      }
      runtime.trackURI = uri
      if uri == nil && entry == nil {
        runtime.track = nil
      } else if let entry {
        runtime.track = Track(entry: entry, uri: uri ?? "", baseURL: baseURL, duration: duration)
      } else if runtime.track?.uri != uri {
        runtime.track = Track(uri: uri ?? "", duration: duration)
      }
    }
    return positionMoved
  }

  private func queueTopologyRefresh() {
    guard !topologyRefreshQueued else { return }
    topologyRefreshQueued = true
    Task {
      try? await Task.sleep(for: .milliseconds(300))
      await self.runQueuedTopologyRefresh()
    }
  }

  private func runQueuedTopologyRefresh() async {
    topologyRefreshQueued = false
    await readTopology()
  }

  // MARK: Commands

  /// The group `group` coordinates. Commands are addressed to a coordinator exactly: a zone
  /// that has since joined another group would otherwise send the command (a queue edit, Play)
  /// to that other group's coordinator.
  private func coordinator(_ group: String) throws -> Topology.GroupInfo {
    guard let topology else { throw SonosError.notFound("the Sonos system") }
    guard let info = topology.group(group) else { throw SonosError.notFound("group \(group)") }
    return info
  }

  /// For reads, and for joining: a member zone stands for the group it is in.
  private func group(including zoneOrGroup: String) throws -> Topology.GroupInfo {
    guard let topology else { throw SonosError.notFound("the Sonos system") }
    guard let info = topology.group(zoneOrGroup) ?? topology.group(containing: zoneOrGroup) else {
      throw SonosError.notFound("group \(zoneOrGroup)")
    }
    return info
  }

  private func zoneURL(_ zone: String) throws -> URL {
    guard let url = topology?.zones[zone]?.baseURL else { throw SonosError.notFound("room \(zone)") }
    return url
  }

  /// Sends an action, tracking reachability. On failure the group (or zone) is re-read so an
  /// optimistic update that didn't happen is put right.
  @discardableResult
  private func send(
    _ url: URL, _ service: SonosService, _ action: String, _ arguments: [SOAPArgument] = [],
    timeout: TimeInterval = SOAPClient.defaultTimeout, rereadGroup: String? = nil,
    rereadZone: String? = nil
  ) async throws -> [String: String] {
    do {
      let out = try await soap.call(url, service, action, arguments, timeout: timeout)
      if zones.values.contains(where: \.unreachable) { setReachable(url, true) }
      return out
    } catch {
      if case SonosError.unreachable = error { setReachable(url, false) }
      if let rereadGroup { Task { await self.readGroup(rereadGroup) } }
      if let rereadZone { Task { await self.readZone(rereadZone) } }
      throw error
    }
  }

  private func patch(group id: String, _ change: (inout GroupRuntime) -> Void) {
    guard var runtime = groups[id] else { return }
    change(&runtime)
    groups[id] = runtime
    publish()
  }

  private func freezePosition(_ runtime: inout GroupRuntime) {
    if runtime.transportState == .playing, let position = runtime.position {
      runtime.position = position + Date().timeIntervalSince(runtime.positionUpdatedAt)
    }
    runtime.positionUpdatedAt = Date()
  }

  func play(_ group: String) async throws {
    let info = try coordinator(group)
    patch(group: info.coordinatorZoneID) {
      freezePosition(&$0)
      $0.transportState = .playing
    }
    try await send(
      info.coordinatorURL, .avTransport, "Play", [.init("InstanceID", 0), .init("Speed", "1")],
      rereadGroup: info.coordinatorZoneID)
  }

  func pause(_ group: String) async throws {
    let info = try coordinator(group)
    patch(group: info.coordinatorZoneID) {
      freezePosition(&$0)
      $0.transportState = .paused
    }
    try await send(
      info.coordinatorURL, .avTransport, "Pause", [.init("InstanceID", 0)],
      rereadGroup: info.coordinatorZoneID)
  }

  func skip(_ group: String, forward: Bool) async throws {
    let info = try coordinator(group)
    patch(group: info.coordinatorZoneID) {
      if let number = $0.queueTrackNumber, $0.playMode.isShuffled == false {
        $0.queueTrackNumber = max(1, number + (forward ? 1 : -1))
      }
      $0.position = 0
      $0.positionUpdatedAt = Date()
    }
    try await send(
      info.coordinatorURL, .avTransport, forward ? "Next" : "Previous", [.init("InstanceID", 0)],
      rereadGroup: info.coordinatorZoneID)
    await readPosition(info.coordinatorZoneID)
  }

  func seek(_ group: String, to seconds: TimeInterval) async throws {
    let info = try coordinator(group)
    patch(group: info.coordinatorZoneID) {
      $0.position = max(0, seconds)
      $0.positionUpdatedAt = Date()
    }
    try await send(
      info.coordinatorURL, .avTransport, "Seek",
      [.init("InstanceID", 0), .init("Unit", "REL_TIME"), .init("Target", SonosTime.format(seconds))],
      rereadGroup: info.coordinatorZoneID)
  }

  func setPlayMode(_ group: String, _ mode: PlayMode) async throws {
    let info = try coordinator(group)
    patch(group: info.coordinatorZoneID) { $0.playMode = mode }
    try await send(
      info.coordinatorURL, .avTransport, "SetPlayMode",
      [.init("InstanceID", 0), .init("NewPlayMode", mode.rawValue)], rereadGroup: info.coordinatorZoneID)
  }

  func setCrossfade(_ group: String, _ on: Bool) async throws {
    let info = try coordinator(group)
    patch(group: info.coordinatorZoneID) { $0.crossfade = on }
    try await send(
      info.coordinatorURL, .avTransport, "SetCrossfadeMode",
      [.init("InstanceID", 0), .init("CrossfadeMode", on)], rereadGroup: info.coordinatorZoneID)
  }

  func setGroupVolume(_ group: String, _ volume: Int) async throws {
    let info = try coordinator(group)
    let target = min(100, max(0, volume))
    let previous = groups[info.coordinatorZoneID]?.volume
    patch(group: info.coordinatorZoneID) { $0.volume = target }
    // Scale members the way Sonos will, so their sliders move with the group's.
    if let previous, previous > 0 {
      for member in info.memberZoneIDs {
        guard let old = zones[member]?.volume else { continue }
        zones[member]?.volume = min(100, max(0, Int((Double(old) * Double(target) / Double(previous)).rounded())))
      }
    } else if info.memberZoneIDs.count == 1 {
      zones[info.coordinatorZoneID]?.volume = target
    }
    publish()
    try await send(
      info.coordinatorURL, .groupRenderingControl, "SnapshotGroupVolume", [.init("InstanceID", 0)],
      rereadGroup: info.coordinatorZoneID)
    try await send(
      info.coordinatorURL, .groupRenderingControl, "SetGroupVolume",
      [.init("InstanceID", 0), .init("DesiredVolume", target)], rereadGroup: info.coordinatorZoneID)
  }

  func setGroupMute(_ group: String, _ muted: Bool) async throws {
    let info = try coordinator(group)
    patch(group: info.coordinatorZoneID) { $0.muted = muted }
    for member in info.memberZoneIDs { zones[member]?.muted = muted }
    publish()
    try await send(
      info.coordinatorURL, .groupRenderingControl, "SetGroupMute",
      [.init("InstanceID", 0), .init("DesiredMute", muted)], rereadGroup: info.coordinatorZoneID)
  }

  func setZoneVolume(_ zone: String, _ volume: Int) async throws {
    let url = try zoneURL(zone)
    let target = min(100, max(0, volume))
    zones[zone]?.volume = target
    if let info = topology?.group(containing: zone) {
      let volumes = info.memberZoneIDs.compactMap { zones[$0]?.volume }
      groups[info.coordinatorZoneID]?.volume = volumes.reduce(0, +) / max(1, volumes.count)
    }
    publish()
    try await send(
      url, .renderingControl, "SetVolume",
      [.init("InstanceID", 0), .init("Channel", "Master"), .init("DesiredVolume", target)],
      rereadZone: zone)
  }

  func setZoneMute(_ zone: String, _ muted: Bool) async throws {
    let url = try zoneURL(zone)
    zones[zone]?.muted = muted
    publish()
    try await send(
      url, .renderingControl, "SetMute",
      [.init("InstanceID", 0), .init("Channel", "Master"), .init("DesiredMute", muted)],
      rereadZone: zone)
  }

  func join(_ zone: String, to coordinatorZone: String) async throws {
    let url = try zoneURL(zone)
    let target = try group(including: coordinatorZone)
    guard target.coordinatorZoneID != zone, !target.memberZoneIDs.contains(zone) else { return }
    if var topology {
      Self.move(zone, into: target.coordinatorZoneID, topology: &topology)
      self.topology = topology
      if groups[zone] != nil, topology.group(zone) == nil { groups[zone] = nil }
      publish()
    }
    do {
      try await send(
        url, .avTransport, "SetAVTransportURI",
        [
          .init("InstanceID", 0),
          .init("CurrentURI", SonosURIs.followURI(coordinator: target.coordinatorDeviceID), isURI: true),
          .init("CurrentURIMetaData", ""),
        ])
    } catch {
      queueTopologyRefresh()
      throw error
    }
    queueTopologyRefresh()
  }

  func leave(_ zone: String) async throws {
    let url = try zoneURL(zone)
    guard let info = topology?.group(containing: zone), info.memberZoneIDs.count > 1 else { return }
    if var topology {
      Self.detach(zone, topology: &topology)
      self.topology = topology
      for group in topology.groups where groups[group.coordinatorZoneID] == nil {
        groups[group.coordinatorZoneID] = GroupRuntime()
      }
      publish()
    }
    do {
      try await send(url, .avTransport, "BecomeCoordinatorOfStandaloneGroup", [.init("InstanceID", 0)])
    } catch {
      queueTopologyRefresh()
      throw error
    }
    queueTopologyRefresh()
  }

  /// Optimistic topology edit: `zone` leaves its group and joins `coordinator`'s.
  static func move(_ zone: String, into coordinator: String, topology: inout Topology) {
    detach(zone, topology: &topology)
    topology.groups.removeAll { $0.coordinatorZoneID == zone && $0.memberZoneIDs == [zone] }
    guard let index = topology.groups.firstIndex(where: { $0.coordinatorZoneID == coordinator }) else {
      return
    }
    var members = Array(topology.groups[index].memberZoneIDs.dropFirst()) + [zone]
    members.sort { (topology.zones[$0]?.name ?? $0) < (topology.zones[$1]?.name ?? $1) }
    topology.groups[index].memberZoneIDs = [coordinator] + members
  }

  /// Optimistic topology edit: `zone` stands alone. A departing coordinator hands the group to
  /// the next member, which is what Sonos does.
  static func detach(_ zone: String, topology: inout Topology) {
    guard let index = topology.groups.firstIndex(where: { $0.memberZoneIDs.contains(zone) }),
      topology.groups[index].memberZoneIDs.count > 1, let info = topology.zones[zone]
    else { return }
    var group = topology.groups[index]
    group.memberZoneIDs.removeAll { $0 == zone }
    if group.coordinatorZoneID == zone, let heir = group.memberZoneIDs.first,
      let heirInfo = topology.zones[heir]
    {
      group.coordinatorZoneID = heir
      group.coordinatorDeviceID = heir
      group.coordinatorURL = heirInfo.baseURL
    }
    topology.groups[index] = group
    topology.groups.append(
      .init(
        coordinatorZoneID: zone, coordinatorDeviceID: zone, coordinatorURL: info.baseURL,
        memberZoneIDs: [zone]))
  }

  // MARK: Queue

  func queue(_ group: String) async throws -> [QueueItem] {
    let info = try self.group(including: group)
    var entries: [DIDLEntry] = []
    while true {
      let out = try await send(
        info.coordinatorURL, .contentDirectory, "Browse",
        Self.browseArguments("Q:0", start: entries.count, count: 500), timeout: 10)
      let page = DIDL.parse(out["Result"] ?? "")
      entries += page
      let total = out["TotalMatches"].flatMap(Int.init) ?? entries.count
      if page.isEmpty || entries.count >= total { break }
    }
    return Self.queueItems(entries, baseURL: info.coordinatorURL)
  }

  static func queueItems(_ entries: [DIDLEntry], baseURL: URL) -> [QueueItem] {
    entries.enumerated().map { offset, entry in
      QueueItem(
        position: offset + 1,
        track: Track(entry: entry, uri: entry.res ?? "", baseURL: baseURL) ?? Track(uri: entry.res ?? ""))
    }
  }

  static func browseArguments(
    _ objectID: String, start: Int, count: Int, flag: String = "BrowseDirectChildren"
  ) -> [SOAPArgument] {
    [
      .init("ObjectID", objectID), .init("BrowseFlag", flag),
      .init("Filter", "*"), .init("StartingIndex", start), .init("RequestedCount", count),
      .init("SortCriteria", ""),
    ]
  }

  func addToQueue(_ group: String, _ item: PlayableItem, position: Int, asNext: Bool) async throws -> Int {
    let info = try coordinator(group)
    var desired = position
    if desired == 0, asNext {
      let runtime = groups[info.coordinatorZoneID]
      let onQueue = SonosURIs.isOwnQueue(runtime?.transportURI, coordinator: info.coordinatorDeviceID)
      desired = onQueue ? (runtime?.queueTrackNumber ?? 0) + 1 : 0
    }
    let isContainer =
      SonosURIs.isContainer(item.uri) || (DIDL.parse(item.metadata).first?.isContainer ?? false)
    let out = try await send(
      info.coordinatorURL, .avTransport, "AddURIToQueue",
      [
        .init("InstanceID", 0),
        .init("EnqueuedURI", item.uri, isURI: true),
        .init("EnqueuedURIMetaData", item.metadata),
        .init("DesiredFirstTrackNumberEnqueued", desired),
        .init("EnqueueAsNext", asNext),
      ],
      timeout: isContainer ? SOAPClient.containerTimeout : SOAPClient.defaultTimeout)
    guard let first = out["FirstTrackNumberEnqueued"].flatMap(Int.init) else {
      throw SonosError.invalidResponse("AddURIToQueue")
    }
    let added = out["NumTracksAdded"].flatMap(Int.init) ?? 1
    patch(group: info.coordinatorZoneID) {
      if let current = $0.queueTrackNumber, first <= current,
        SonosURIs.isOwnQueue($0.transportURI, coordinator: info.coordinatorDeviceID)
      {
        $0.queueTrackNumber = current + added
      }
    }
    return first
  }

  func removeFromQueue(_ group: String, trackNumber: Int) async throws {
    let info = try coordinator(group)
    try await send(
      info.coordinatorURL, .avTransport, "RemoveTrackFromQueue",
      [.init("InstanceID", 0), .init("ObjectID", "Q:0/\(trackNumber)"), .init("UpdateID", 0)])
    patch(group: info.coordinatorZoneID) {
      if let current = $0.queueTrackNumber, trackNumber < current { $0.queueTrackNumber = current - 1 }
    }
  }

  func reorderQueue(_ group: String, start: Int, count: Int, insertBefore: Int) async throws {
    let info = try coordinator(group)
    try await send(
      info.coordinatorURL, .avTransport, "ReorderTracksInQueue",
      [
        .init("InstanceID", 0), .init("StartingIndex", start), .init("NumberOfTracks", count),
        .init("InsertBefore", insertBefore), .init("UpdateID", 0),
      ])
    patch(group: info.coordinatorZoneID) {
      guard let current = $0.queueTrackNumber else { return }
      if current >= start, current < start + count {
        let offset = current - start
        $0.queueTrackNumber = (insertBefore > start ? insertBefore - count : insertBefore) + offset
      } else if current >= start + count, current < insertBefore {
        $0.queueTrackNumber = current - count
      } else if current < start, current >= insertBefore {
        $0.queueTrackNumber = current + count
      }
    }
  }

  func clearQueue(_ group: String) async throws {
    let info = try coordinator(group)
    try await send(info.coordinatorURL, .avTransport, "RemoveAllTracksFromQueue", [.init("InstanceID", 0)])
    patch(group: info.coordinatorZoneID) {
      guard SonosURIs.isOwnQueue($0.transportURI, coordinator: info.coordinatorDeviceID) else { return }
      $0.queueTrackNumber = nil
      $0.track = nil
      $0.trackURI = nil
      $0.position = nil
      $0.transportState = .stopped
    }
  }

  func playFromQueue(_ group: String, trackNumber: Int) async throws {
    let info = try coordinator(group)
    let url = info.coordinatorURL
    if !SonosURIs.isOwnQueue(groups[info.coordinatorZoneID]?.transportURI, coordinator: info.coordinatorDeviceID) {
      try await send(
        url, .avTransport, "SetAVTransportURI",
        [
          .init("InstanceID", 0),
          .init("CurrentURI", SonosURIs.queueURI(coordinator: info.coordinatorDeviceID), isURI: true),
          .init("CurrentURIMetaData", ""),
        ], rereadGroup: info.coordinatorZoneID)
    }
    patch(group: info.coordinatorZoneID) {
      $0.transportURI = SonosURIs.queueURI(coordinator: info.coordinatorDeviceID)
      $0.queueTrackNumber = trackNumber
      $0.position = 0
      $0.positionUpdatedAt = Date()
      $0.transportState = .playing
    }
    try await send(
      url, .avTransport, "Seek",
      [.init("InstanceID", 0), .init("Unit", "TRACK_NR"), .init("Target", String(trackNumber))],
      rereadGroup: info.coordinatorZoneID)
    try await send(
      url, .avTransport, "Play", [.init("InstanceID", 0), .init("Speed", "1")],
      rereadGroup: info.coordinatorZoneID)
    await readPosition(info.coordinatorZoneID)
  }

  func playURI(_ group: String, _ item: PlayableItem) async throws {
    let info = try coordinator(group)
    let url = info.coordinatorURL
    let entry = DIDL.parse(item.metadata).first
    patch(group: info.coordinatorZoneID) {
      $0.transportURI = item.uri
      $0.trackURI = item.uri
      $0.track = Track(entry: entry, uri: item.uri, baseURL: url)
      $0.queueTrackNumber = nil
      $0.position = SonosURIs.isStream(item.uri) ? nil : 0
      $0.positionUpdatedAt = Date()
      $0.transportState = .transitioning
    }
    try await send(
      url, .avTransport, "SetAVTransportURI",
      [
        .init("InstanceID", 0), .init("CurrentURI", item.uri, isURI: true),
        .init("CurrentURIMetaData", item.metadata),
      ], rereadGroup: info.coordinatorZoneID)
    try await send(
      url, .avTransport, "Play", [.init("InstanceID", 0), .init("Speed", "1")],
      rereadGroup: info.coordinatorZoneID)
  }

  // MARK: Browsing

  func browse(_ objectID: String, start: Int, count: Int) async throws -> BrowsePage {
    try await fromAnySpeaker { engine, url in
      try await engine.browsePage(url, objectID, start: start, count: count)
    }
  }

  func browseMetadata(_ objectID: String) async throws -> BrowseItem? {
    try await fromAnySpeaker { engine, url in
      try await engine.browsePage(url, objectID, start: 0, count: 1, flag: "BrowseMetadata")
    }.items.first
  }

  /// Browses on the speaker that last answered, then up to two others.
  private func fromAnySpeaker(
    _ body: (isolated HouseholdEngine, URL) async throws -> BrowsePage
  ) async throws -> BrowsePage {
    guard let topology else { throw SonosError.notFound("the Sonos system") }
    var candidates = [lastGoodSource].compactMap { $0 }
    candidates += topology.zones.values.filter { zones[$0.id]?.unreachable != true }.map(\.baseURL)
    var lastError: any Error = SonosError.notFound("a speaker to browse")
    for url in Self.unique(candidates).prefix(3) {
      do {
        let page = try await body(self, url)
        lastGoodSource = url
        return page
      } catch let error as SonosError {
        lastError = error
        if case .upnp = error { throw error }
      }
    }
    throw lastError
  }

  private func browsePage(
    _ url: URL, _ objectID: String, start: Int, count: Int, flag: String = "BrowseDirectChildren"
  ) async throws -> BrowsePage {
    let out = try await soap.call(
      url, .contentDirectory, "Browse",
      Self.browseArguments(objectID, start: start, count: count, flag: flag), timeout: 10)
    return Self.browsePage(out, baseURL: url)
  }

  static func browsePage(_ out: [String: String], baseURL: URL) -> BrowsePage {
    let entries = DIDL.parse(out["Result"] ?? "")
    return BrowsePage(
      items: entries.map { BrowseItem(entry: $0, baseURL: baseURL) },
      totalMatches: out["TotalMatches"].flatMap(Int.init) ?? entries.count)
  }

  func serviceAccount(_ serviceID: Int) async -> ServiceAccount? {
    if let known = serviceAccounts[serviceID] { return known }
    // Favourites carry the service descriptor in their resMD; queues usually only the serial.
    var items: [(uri: String, metadata: String?)] = []
    if let favourites = try? await browse("FV:2", start: 0, count: 500) {
      items += favourites.items.compactMap { item in item.uri.map { ($0, item.metadata) } }
    }
    if let account = ServiceAccount.learn(serviceID: serviceID, from: items), account.descriptor != nil {
      serviceAccounts[serviceID] = account
      return account
    }
    for info in topology?.groups ?? [] {
      guard let page = try? await browsePage(info.coordinatorURL, "Q:0", start: 0, count: 200) else {
        continue
      }
      items += page.items.compactMap { item in item.uri.map { ($0, item.metadata) } }
    }
    guard let account = ServiceAccount.learn(serviceID: serviceID, from: items) else { return nil }
    serviceAccounts[serviceID] = account
    return account
  }

  static func unique(_ urls: [URL]) -> [URL] {
    var seen = Set<URL>()
    return urls.filter { seen.insert($0).inserted }
  }
}
