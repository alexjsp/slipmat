import Foundation
import Observation
import SlipmatCore
import SonosKit
import SwiftUI

/// The one object the UI talks to: live household state, the selected group, presets and sync.
@MainActor @Observable
final class AppModel {
  let household: any SonosHousehold
  let store: PresetStore
  let server: ServerConnection
  /// The party on the paired server, or, unpaired, on any Slipmat server Bonjour finds.
  let party: PartySession
  let activator: PresetActivator
  private let lastGroup: LastGroupMemory
  private let playNextQueue = PlayNextQueue()

  private(set) var snapshot: HouseholdSnapshot = .empty
  /// A zone in the group being controlled. A zone rather than a group id, because a group's id
  /// changes whenever its coordinator does and the room you picked shouldn't slip away.
  var selectedZoneID: String?
  var showRoomPicker = false
  var toast: Toast?
  private(set) var activatingPresetID: String?
  /// Whether the launch-time "which group?" decision has been made for this foreground session.
  private(set) var choseDefaultGroup = false
  /// True while `snapshot` is the state remembered from last time rather than read from the
  /// speakers: it's on screen so launch isn't a loading screen, and goes as soon as they answer.
  private(set) var showingRememberedState = false
  private var snapshotTask: Task<Void, Never>?

  init(
    household: any SonosHousehold, store: PresetStore, server: ServerConnection,
    party: PartySession
  ) {
    self.household = household
    self.store = store
    self.server = server
    self.party = party
    self.activator = PresetActivator(household: household)
    self.lastGroup = LastGroupMemory(defaults: AppGroup.defaults)
    self.snapshot = household.currentSnapshot
    if let remembered = LastHouseholdState.load() {
      if !snapshot.ready {
        snapshot = remembered.placeholder
        showingRememberedState = true
      }
      // Show the room from last time straight away; the default-group choice can still move it.
      if let zone = remembered.selectedZoneID, snapshot.zone(zone) != nil { selectedZoneID = zone }
    }
    observeHousehold()
  }

  static func live() -> AppModel {
    let household = HouseholdFactory.make()
    let store = PresetStore(directory: AppGroup.containerURL)
    let server = ServerConnection(
      store: store, defaults: AppGroup.defaults, keychainService: AppGroup.keychainService,
      keychainAccessGroup: AppGroup.usesFakeHousehold ? nil : AppGroup.keychainAccessGroup,
      deviceName: DeviceName.current)
    let party = PartySession(connection: server, defaults: AppGroup.defaults)
    return AppModel(household: household, store: store, server: server, party: party)
  }

  // MARK: Lifecycle

  /// True from launch, and again after a real trip to the background. A pull-down of Control
  /// Center or a system alert only makes the scene inactive, and shouldn't move the selection.
  private var returningFromBackground = true
  /// Holds the default-group choice until the household has re-read speakers after a resume, so
  /// it isn't made from transport states left over from before the app was backgrounded.
  private var waitingForFreshState = false
  /// Start and suspend run in order, so a quick background-foreground can't interleave them.
  private var lifecycle: Task<Void, Never>?

  func becameActive() {
    guard returningFromBackground else { return }
    returningFromBackground = false
    choseDefaultGroup = false
    waitingForFreshState = true
    // An intent or control may have synced the store file while the app was away.
    store.reload()
    let previous = lifecycle
    lifecycle = Task { [household] in
      await previous?.value
      await household.start()
      self.waitingForFreshState = false
      self.chooseDefaultGroupIfNeeded()
    }
    server.start()
    party.start()
  }

  func enteredBackground() {
    returningFromBackground = true
    if !showingRememberedState {
      LastHouseholdState.save(snapshot, selectedZoneID: selectedGroup?.coordinatorZoneID)
    }
    let previous = lifecycle
    lifecycle = Task { [household] in
      await previous?.value
      await household.suspend()
    }
    server.suspend()
    party.suspend()
  }

  private func observeHousehold() {
    snapshotTask = Task { [weak self, household] in
      for await snapshot in household.snapshots() {
        guard let self else { return }
        // Keep the remembered state up until the speakers have actually been read.
        if self.showingRememberedState {
          guard snapshot.ready else { continue }
          self.showingRememberedState = false
        }
        self.snapshot = snapshot
        self.settleSkip()
        self.prefetchArtwork()
        self.chooseDefaultGroupIfNeeded()
        if snapshot.ready { HouseholdFactory.remember(household) }
      }
    }
  }

  private func chooseDefaultGroupIfNeeded() {
    guard snapshot.ready, !waitingForFreshState, !showingRememberedState else { return }
    // Keep the user's choice while the room still exists.
    if choseDefaultGroup, let zone = selectedZoneID, snapshot.zone(zone) != nil { return }
    choseDefaultGroup = true
    if let group = DefaultGroupPicker.pick(snapshot: snapshot, lastGroupZoneID: lastGroup.zoneID) {
      selectedZoneID = snapshot.group(group)?.coordinatorZoneID ?? group
    } else if let zone = selectedZoneID, snapshot.zone(zone) != nil {
      return
    } else {
      selectedZoneID = nil
      showRoomPicker = !snapshot.groups.isEmpty
    }
  }

  // MARK: Artwork

  private var prefetchedArtURLs: Set<URL> = []

  /// Fetch the selected group's artwork as soon as the track changes, even with Now Playing off
  /// screen, so coming back to it shows the new artwork at once.
  private func prefetchArtwork() {
    guard let group = selectedGroup else { return }
    // The next few tracks' too, and the last one's, so skipping either way, or the queue moving
    // on by itself, shows the artwork at once.
    let nearby = queueItems(around: group, ahead: 3, behind: 1).map(\.track)
    for track in [group.currentTrack].compactMap(\.self) + nearby {
      guard let url = track.artURL, ArtworkCache.shared.cached(url) == nil,
        !prefetchedArtURLs.contains(url)
      else { continue }
      prefetchedArtURLs.insert(url)
      Task {
        _ = await ArtworkCache.shared.load(url, for: track)
        prefetchedArtURLs.remove(url)
      }
    }
  }

  // MARK: Queue

  /// The selected group's queue, kept fresh while Now Playing is on screen so Up Next opens
  /// with it already there. `queueGroupID` says whose queue it is.
  private(set) var queue: [QueueItem] = []
  private(set) var queueGroupID: String?

  /// Re-reads the selected group's queue. Failures are quiet: this is a prefetch, and the queue
  /// sheet reports its own errors.
  func refreshQueue() async {
    guard let id = selectedGroup?.id else { return }
    guard let fresh = try? await household.queue(group: id), selectedGroup?.id == id else { return }
    storeQueue(fresh, for: id)
  }

  func storeQueue(_ items: [QueueItem], for groupID: String) {
    queue = items
    queueGroupID = groupID
    prefetchArtwork()
  }

  func cachedQueue(for groupID: String) -> [QueueItem]? {
    queueGroupID == groupID ? queue : nil
  }

  // MARK: Selection

  var selectedGroup: SonosKit.Group? {
    guard let selectedZoneID, var group = snapshot.group(containing: selectedZoneID) else { return nil }
    if let skip = pendingSkip, skip.groupID == group.id {
      group.currentTrack = skip.track
      group.queueTrackNumber = skip.number
      group.position = 0
      group.positionUpdatedAt = skip.startedAt
    }
    return group
  }

  func select(group: SonosKit.Group) {
    selectedZoneID = group.coordinatorZoneID
    lastGroup.remember(group.coordinatorZoneID)
  }

  func zones(in group: SonosKit.Group) -> [Zone] {
    group.memberZoneIDs.compactMap { snapshot.zone($0) }
  }

  func name(of group: SonosKit.Group) -> String {
    let names = zones(in: group).map(\.name)
    guard let first = names.first else { return "Speakers" }
    return names.count == 1 ? first : "\(first) + \(names.count - 1)"
  }

  /// Any control action marks this group as the one to come back to.
  private func touched(_ group: SonosKit.Group) {
    lastGroup.remember(group.coordinatorZoneID)
  }

  // MARK: Party

  /// The party the person closed, so it stays closed until they open it again.
  private var closedPartyID: String?
  /// The party the person opened from Now Playing, whichever room was showing.
  private var openedPartyID: String?

  /// The party's group in this app's household, for the host's transport controls. Nil when the
  /// app can't see it (another household, or speakers not found yet).
  var partyGroup: SonosKit.Group? {
    guard let party = party.party else { return nil }
    return snapshot.group(containing: party.groupId)
  }

  /// The party takes over Now Playing: for a guest straight away, and for a paired host when
  /// the party's room is the one showing, or when they ask for it.
  var showsParty: Bool {
    // A party opened from a link stays up, joining or ended, until the person leaves it.
    if party.link != nil { return true }
    guard let current = party.party, closedPartyID != current.id else { return false }
    guard server.isPaired else { return true }
    if openedPartyID == current.id { return true }
    guard let selected = selectedGroup else { return false }
    return selected.memberZoneIDs.contains(current.groupId)
  }

  func openParty() {
    guard let current = party.party else { return }
    closedPartyID = nil
    openedPartyID = current.id
    if let group = partyGroup { selectedZoneID = group.coordinatorZoneID }
  }

  /// A paired host can turn what a group is playing from its queue into a party, while none is on.
  func canStartParty(on group: SonosKit.Group) -> Bool {
    server.isPaired && party.party == nil && group.playbackKind == .queue
      && group.currentTrack != nil
  }

  /// Starts a party on `group` through the server, without stopping the music, and shows it.
  func startParty(on group: SonosKit.Group, hideExplicit: Bool, shuffle: Bool) async throws {
    try await party.startParty(
      groupID: group.coordinatorZoneID, hideExplicit: hideExplicit, shuffle: shuffle)
    touched(group)
    openParty()
  }

  func closeParty() {
    closedPartyID = party.party?.id
    openedPartyID = nil
  }

  /// An "Open in app" link from the web party page: join that party as a guest, wherever it is
  /// and whatever this app is paired with. A link to the party already showing just shows it.
  func openPartyLink(_ url: URL) {
    guard let link = PartyLink(url: url) else {
      if url.scheme?.lowercased() == "slipmat" {
        toast = Toast(
          message: "That party link doesn’t look right", systemImage: "link.badge.plus",
          isError: true)
      }
      return
    }
    showRoomPicker = false
    switch party.open(link) {
    case .alreadyHere: openParty()
    case .joining: closedPartyID = nil
    }
  }

  /// Leave the party opened from a link, back to whatever the app showed before.
  func leavePartyLink() {
    party.leave()
  }

  // MARK: Transport

  func togglePlayPause() {
    guard let group = selectedGroup else { return }
    togglePlayPause(group)
  }

  func togglePlayPause(_ group: SonosKit.Group) {
    touched(group)
    perform(haptic: true) { [household] in
      if group.transportState.isActive {
        try await household.pause(group: group.id)
      } else {
        try await household.play(group: group.id)
      }
    }
  }

  func next() {
    guard let group = selectedGroup else { return }
    next(group)
  }

  func next(_ group: SonosKit.Group) {
    touched(group)
    showSkipAhead(from: group)
    Haptics.tap()
    Task { [household] in
      do { try await household.next(group: group.id) } catch {
        pendingSkip = nil
        show(error)
      }
    }
  }

  // MARK: Optimistic skip

  /// The track Next is heading for, shown before the speaker gets there.
  private struct PendingSkip {
    var groupID: String
    var track: Track
    var number: Int
    var startedAt: Date
    /// Tracks being skipped past: the one playing at the first press, and earlier targets when
    /// Next is pressed again before the speaker catches up.
    var skippedURIs: Set<String>
    var id = UUID()
  }

  private var pendingSkip: PendingSkip?

  /// The queue entry after the one showing, when it's knowable: in order, from the queue already
  /// loaded for this group. Shuffle picks for itself, so that waits for the speaker.
  private func upcomingQueueItem(after group: SonosKit.Group) -> QueueItem? {
    queueItems(around: group, ahead: 1).first
  }

  /// The queue items `ahead` places on from the current track, wrapping round when the queue
  /// repeats, then the one `behind`. Empty when the order can't be known: shuffled, or not
  /// playing from the queue.
  private func queueItems(around group: SonosKit.Group, ahead: Int, behind: Int = 0) -> [QueueItem] {
    guard group.playbackKind == .queue, !group.playMode.isShuffled,
      let number = group.queueTrackNumber, let queue = cachedQueue(for: group.id), !queue.isEmpty
    else { return [] }
    let byPosition = Dictionary(queue.map { ($0.position, $0) }, uniquingKeysWith: { a, _ in a })
    let wraps = group.playMode.repeatMode == .all
    func item(_ offset: Int) -> QueueItem? {
      let position = number + offset
      if let hit = byPosition[position] { return hit }
      guard wraps else { return nil }
      return byPosition[((position - 1) % queue.count + queue.count) % queue.count + 1]
    }
    return (1...max(1, ahead)).compactMap { item($0) } + (0..<behind).compactMap { item(-1 - $0) }
  }

  private func showSkipAhead(from group: SonosKit.Group) {
    guard let next = upcomingQueueItem(after: group) else { return }
    var skipped = pendingSkip?.groupID == group.id ? pendingSkip?.skippedURIs ?? [] : []
    if let uri = snapshot.group(group.id)?.currentTrack?.uri { skipped.insert(uri) }
    if let uri = group.currentTrack?.uri { skipped.insert(uri) }
    let skip = PendingSkip(
      groupID: group.id, track: next.track, number: next.position, startedAt: .now,
      skippedURIs: skipped)
    pendingSkip = skip
    prefetchArtwork()
    // If the speaker never confirms (a track it can't play, say), go back to what it reports.
    Task {
      try? await Task.sleep(for: .seconds(4))
      if pendingSkip?.id == skip.id { pendingSkip = nil }
    }
  }

  /// Drop the optimistic track once the speaker reports a new track: the one expected, or another
  /// (it skipped one it couldn't play). The track number isn't a signal, because the household
  /// bumps it the moment Next is sent, before the speaker has changed anything.
  private func settleSkip() {
    guard let skip = pendingSkip else { return }
    guard let live = snapshot.group(skip.groupID) else {
      pendingSkip = nil
      return
    }
    guard let uri = live.currentTrack?.uri else { return }
    if uri == skip.track.uri || !skip.skippedURIs.contains(uri) { pendingSkip = nil }
  }

  func previous() {
    guard let group = selectedGroup else { return }
    previous(group)
  }

  func previous(_ group: SonosKit.Group) {
    touched(group)
    pendingSkip = nil
    perform(haptic: true) { [household] in try await household.previous(group: group.id) }
  }

  func seek(to seconds: TimeInterval) {
    guard let group = selectedGroup else { return }
    perform { [household] in try await household.seek(group: group.id, to: seconds) }
  }

  func toggleShuffle() {
    guard let group = selectedGroup else { return }
    let mode = PlayMode(shuffle: !group.playMode.isShuffled, repeat: group.playMode.repeatMode)
    perform(haptic: true) { [household] in try await household.setPlayMode(group: group.id, mode) }
  }

  func setRepeat(_ repeatMode: RepeatMode) {
    guard let group = selectedGroup else { return }
    let mode = PlayMode(shuffle: group.playMode.isShuffled, repeat: repeatMode)
    perform(haptic: true) { [household] in try await household.setPlayMode(group: group.id, mode) }
  }

  func toggleCrossfade() {
    guard let group = selectedGroup else { return }
    let on = !group.crossfade
    perform(haptic: true) { [household] in try await household.setCrossfade(group: group.id, on) }
  }

  func cycleRepeat() {
    guard let group = selectedGroup else { return }
    let next: RepeatMode =
      switch group.playMode.repeatMode {
      case .off: .all
      case .all: .one
      case .one: .off
      }
    let mode = PlayMode(shuffle: group.playMode.isShuffled, repeat: next)
    perform(haptic: true) { [household] in try await household.setPlayMode(group: group.id, mode) }
  }

  // MARK: Volume

  private let groupVolumeThrottle = Throttle(interval: .milliseconds(120))
  private var zoneVolumeThrottles: [String: Throttle] = [:]

  func setGroupVolume(_ volume: Int) {
    guard let group = selectedGroup else { return }
    setGroupVolume(volume, in: group)
  }

  /// For a group that may not be the selected one, such as the party's.
  func setGroupVolume(_ volume: Int, in group: SonosKit.Group) {
    touched(group)
    groupVolumeThrottle.submit { [household, weak self] in
      do { try await household.setGroupVolume(group: group.id, volume) } catch {
        await self?.show(error)
      }
    }
  }

  func setZoneVolume(_ zone: Zone, _ volume: Int) {
    let throttle = zoneVolumeThrottles[zone.id] ?? Throttle(interval: .milliseconds(120))
    zoneVolumeThrottles[zone.id] = throttle
    throttle.submit { [household, weak self] in
      do { try await household.setZoneVolume(zone: zone.id, volume) } catch {
        await self?.show(error)
      }
    }
  }

  func toggleGroupMute() {
    guard let group = selectedGroup else { return }
    toggleGroupMute(group)
  }

  func toggleGroupMute(_ group: SonosKit.Group) {
    perform(haptic: true) { [household] in
      try await household.setGroupMute(group: group.id, !group.muted)
    }
  }

  func toggleMute(_ zone: Zone) {
    perform(haptic: true) { [household] in try await household.setZoneMute(zone: zone.id, !zone.muted) }
  }

  // MARK: Grouping

  /// Add or drop a room from the selected group.
  func toggleMembership(_ zone: Zone) {
    guard let group = selectedGroup else { return }
    touched(group)
    let isMember = group.memberZoneIDs.contains(zone.id)
    if isMember && group.memberZoneIDs.count == 1 { return }
    // Dropping the coordinator moves the selection to a room that stays.
    if isMember, zone.id == selectedZoneID,
      let other = group.memberZoneIDs.first(where: { $0 != zone.id })
    {
      selectedZoneID = other
    }
    perform(haptic: true) { [household] in
      if isMember {
        try await household.leave(zone: zone.id)
      } else {
        try await household.join(zone: zone.id, to: group.coordinatorZoneID)
      }
    }
  }

  func pauseAll() {
    let groups = snapshot.playingGroups.filter { $0.playbackKind != .tv && $0.playbackKind != .lineIn }
    perform(haptic: true) { [household] in
      try await withThrowingTaskGroup(of: Void.self) { tasks in
        for group in groups { tasks.addTask { try await household.pause(group: group.id) } }
        try await tasks.waitForAll()
      }
    }
  }

  // MARK: Queue

  func playNext(_ item: PlayableItem, title: String) {
    guard let group = selectedGroup else {
      showRoomPicker = true
      return
    }
    touched(group)
    Task {
      do {
        try await playNextQueue.playNext(item, group: group, household: household)
        Haptics.success()
        toast = Toast(message: "Playing next: \(title)", systemImage: "text.line.first.and.arrowtriangle.forward")
        await refreshQueue()
      } catch {
        show(error)
      }
    }
  }

  func addToEnd(_ item: PlayableItem, title: String) {
    guard let group = selectedGroup else { return }
    touched(group)
    Task {
      do {
        let wasOnQueue = group.playbackKind == .queue
        let number = try await household.addToQueue(group: group.id, item, position: 0, asNext: false)
        // Off the queue (radio, TV, nothing), start the new track. Paused mid-queue, stay put.
        if !wasOnQueue {
          try await household.playFromQueue(group: group.id, trackNumber: number)
        }
        Haptics.success()
        toast = Toast(message: "Added to queue: \(title)", systemImage: "text.badge.plus")
        await refreshQueue()
      } catch {
        show(error)
      }
    }
  }

  func playNow(_ item: PlayableItem, title: String) {
    guard let group = selectedGroup else { return }
    touched(group)
    Task {
      do {
        let position = (group.playbackKind == .queue ? (group.queueTrackNumber ?? 0) + 1 : 0)
        let number = try await household.addToQueue(
          group: group.id, item, position: position, asNext: position > 0)
        try await household.playFromQueue(group: group.id, trackNumber: number)
        Haptics.success()
        await refreshQueue()
      } catch {
        show(error)
      }
    }
  }

  // MARK: Presets

  /// Which preset this app last started, by the coordinator it started on.
  private var startedPresets: [String: String] = [:]

  /// A preset is playing when the app started it and the group still looks like it. The shape
  /// alone isn't enough: a new preset built from the current group would match it straight away.
  func isActive(_ preset: Preset) -> Bool {
    guard let coordinator = preset.coordinatorZone?.zoneId,
      let group = snapshot.group(containing: coordinator),
      startedPresets[group.coordinatorZoneID] == preset.id
    else { return false }
    return PresetActivator.isActive(preset, in: snapshot)
  }

  func activate(_ preset: Preset) {
    guard activatingPresetID == nil else { return }
    activatingPresetID = preset.id
    Haptics.tap()
    Task {
      defer { activatingPresetID = nil }
      do {
        if preset.requiresServer {
          guard server.isPaired else {
            toast = Toast(message: "\(preset.name) needs your Slipmat server", systemImage: "server.rack")
            return
          }
          try await server.activateOnServer(preset.id)
        } else {
          let outcome = try await activator.activate(preset, blocklist: store.blocklist)
          for warning in outcome.warnings { print("[preset] \(warning)") }
        }
        if let coordinator = preset.coordinatorZone?.zoneId {
          selectedZoneID = coordinator
          if let group = snapshot.group(containing: coordinator) {
            startedPresets[group.coordinatorZoneID] = preset.id
          }
        }
        if let coordinator = preset.coordinatorZone?.zoneId { lastGroup.remember(coordinator) }
        Haptics.success()
        toast = Toast(message: preset.name, systemImage: "play.circle.fill")
      } catch {
        show(error)
      }
    }
  }

  func stop(_ preset: Preset) {
    perform(haptic: true) { [activator, server] in
      if preset.requiresServer {
        try await server.stopOnServer(preset.id)
      } else {
        try await activator.stop(preset)
      }
    }
  }

  // MARK: Plumbing

  private func perform(haptic: Bool = false, _ work: @escaping @Sendable () async throws -> Void) {
    if haptic { Haptics.tap() }
    Task {
      do { try await work() } catch { show(error) }
    }
  }

  func show(_ error: any Error) {
    Haptics.error()
    toast = Toast(message: error.localizedDescription, systemImage: "exclamationmark.triangle.fill", isError: true)
  }
}

struct Toast: Equatable, Identifiable {
  let id = UUID()
  var message: String
  var systemImage: String
  var isError = false
}

/// Runs at most one submitted job per interval, always ending on the latest one, so a dragged
/// volume slider sends a steady trickle of updates and lands exactly where the finger stopped.
@MainActor
final class Throttle {
  private let interval: Duration
  private var pending: (@Sendable () async -> Void)?
  private var running = false

  init(interval: Duration) { self.interval = interval }

  func submit(_ job: @escaping @Sendable () async -> Void) {
    pending = job
    guard !running else { return }
    running = true
    Task {
      while let job = pending {
        pending = nil
        await job()
        try? await Task.sleep(for: interval)
      }
      running = false
    }
  }
}
