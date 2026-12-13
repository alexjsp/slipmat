import Foundation
import SonosKit

public enum ActivationProgress: Sendable, Equatable {
  case grouping
  /// `done` of `total` queue commands sent. A container counts as one, a track list as one per
  /// track.
  case queueing(done: Int, total: Int)
  case starting
}

public struct ActivationOutcome: Sendable {
  /// The group the preset is now playing on (its coordinator's zone id).
  public var groupID: String
  /// Things that went wrong without stopping the music, e.g. a room that was offline.
  public var warnings: [String]

  public init(groupID: String, warnings: [String]) {
    self.groupID = groupID
    self.warnings = warnings
  }
}

public enum ActivationError: Error, Sendable, Equatable, LocalizedError {
  /// Uses wind-down, which needs a server's timer. Activate it with
  /// `ServerConnection.activateOnServer` instead.
  case requiresServer(presetName: String)
  case noReachableRooms(presetName: String)
  /// Nothing resolved to anything playable. Thrown before any speaker is touched.
  case nothingPlayable(presetName: String, reasons: [String])
  /// Every enqueue failed, so there was nothing to play.
  case queueFailed(presetName: String, reasons: [String])
  /// The preset's coordinator couldn't be made the leader of its own group, so nothing was
  /// queued (it would have landed on whichever group the room is in).
  case groupingFailed(presetName: String)

  public var errorDescription: String? {
    switch self {
    case .requiresServer(let name):
      "\(name) winds down on a timer, so it runs on your Slipmat server."
    case .noReachableRooms(let name): "None of \(name)'s speakers are available."
    case .nothingPlayable(let name, let reasons):
      "\(name) has nothing playable: \(reasons.isEmpty ? "no sources resolved" : reasons.joined(separator: "; "))"
    case .queueFailed(let name, let reasons):
      "\(name) couldn't queue any music: \(reasons.joined(separator: "; "))"
    case .groupingFailed(let name):
      "\(name)'s speakers couldn't be grouped, so nothing was played."
    }
  }
}

/// Starts presets directly on the speakers. A port of the server's `ActivationEngine`
/// (`packages/server/src/presets/activate.ts`), front-loaded: the whole queue is built, deduped and
/// pruned of blocked music before Play, so nothing is left running in the background.
///
/// Order of work: skip unreachable rooms → evaluate rules → resolve sources (and stop here if
/// nothing will play) → pause others → group → crossfade → queue or stream → dedupe/blocklist →
/// play mode → volumes → play.
public final class PresetActivator: Sendable {
  private let household: any SonosHousehold
  private let resolver: SourceResolver
  private let random: @Sendable () -> Double

  public convenience init(household: any SonosHousehold) {
    self.init(household: household, random: { Double.random(in: 0..<1) })
  }

  /// `random` is injectable so the opening source and starting track can be pinned in tests.
  init(household: any SonosHousehold, random: @escaping @Sendable () -> Double) {
    self.household = household
    self.resolver = SourceResolver(household: household)
    self.random = random
  }

  /// Sources at or under this many tracks are quick enough to open with.
  static let fastStartMaxTracks = 100

  public func activate(
    _ preset: Preset, blocklist: [BlockRule], at date: Date = .now, timeZone: TimeZone = .current,
    progress: (@Sendable (ActivationProgress) -> Void)? = nil
  ) async throws -> ActivationOutcome {
    guard !preset.requiresServer else {
      throw ActivationError.requiresServer(presetName: preset.name)
    }

    var warnings: [String] = []
    let snapshot = household.currentSnapshot
    let reachable = Self.reachableZoneIDs(in: snapshot)
    for zone in preset.zones where !reachable.contains(zone.zoneId) {
      warnings.append("\(zone.zoneName) is unavailable and was skipped")
    }
    guard let coordinator = Self.coordinator(of: preset, reachable: reachable) else {
      throw ActivationError.noReachableRooms(presetName: preset.name)
    }
    let members = preset.zones.filter { reachable.contains($0.zoneId) }
    let groupID = coordinator.zoneId

    // Rules are evaluated once, here: a preset started at 20:59 doesn't turn into the wind-down
    // version at 21:00.
    let effective = RulesEngine.evaluate(preset, at: date, timeZone: timeZone)

    var resolved: [ResolvedSource] = []
    var failures: [String] = []
    for source in effective.sources {
      do {
        resolved.append(try await resolver.resolve(source))
      } catch {
        let reason = "“\(source.label)” could not be loaded: \(error.localizedDescription)"
        failures.append(reason)
      }
    }
    warnings += failures

    let stream = resolved.lazy.compactMap { source -> PlayableItem? in
      if case .stream(let item) = source.mode { return item }
      return nil
    }.first
    let queueable = resolved.filter {
      if case .stream = $0.mode { return false }
      return true
    }
    // Nothing playable means stop before a single speaker is touched, rather than regrouping the
    // house and then discovering there is no music.
    guard stream != nil || !queueable.isEmpty else {
      throw ActivationError.nothingPlayable(presetName: preset.name, reasons: failures)
    }

    progress?(.grouping)
    if effective.pauseOthers {
      await pauseOtherGroups(snapshot: snapshot, keeping: Set(members.map(\.zoneId)))
    }
    await applyGrouping(
      snapshot: snapshot, coordinator: groupID, zoneIDs: members.map(\.zoneId),
      warnings: &warnings)
    // Everything from here is addressed to the coordinator's group. If it still follows another
    // room, those commands would land on someone else's music.
    guard household.currentSnapshot.group(groupID) != nil else {
      throw ActivationError.groupingFailed(presetName: preset.name)
    }

    do {
      try await household.setCrossfade(group: groupID, effective.crossfade)
    } catch {
      warnings.append("Crossfade could not be set")
    }

    let volumes = members.map { zone in
      (zone: zone, volume: effective.zoneVolumes[zone.zoneId] ?? zone.volume)
    }

    if let stream {
      // Radio is one URI with no queue; everything else in the preset is ignored.
      await applyVolumes(volumes, warnings: &warnings)
      progress?(.starting)
      try await household.playURI(group: groupID, stream)
      return ActivationOutcome(groupID: groupID, warnings: warnings)
    }

    try await household.clearQueue(group: groupID)
    let ordered = effective.shuffle ? orderForFastStart(queueable) : queueable
    let total = ordered.reduce(0) { total, source in
      if case .tracks(let items) = source.mode { return total + items.count }
      return total + 1
    }
    var done = 0
    var queued = 0
    var queueFailures: [String] = []
    progress?(.queueing(done: 0, total: total))
    for source in ordered {
      switch source.mode {
      case .container(let item):
        do {
          try await household.addToQueue(group: groupID, item, position: 0, asNext: false)
          queued += 1
        } catch {
          queueFailures.append("“\(source.source.label)” could not be queued: \(error.localizedDescription)")
        }
        done += 1
        progress?(.queueing(done: done, total: total))
      case .tracks(let items):
        var failed = 0
        var lastError: (any Error)?
        for item in items {
          do {
            try await household.addToQueue(group: groupID, item, position: 0, asNext: false)
            queued += 1
          } catch {
            failed += 1
            lastError = error
          }
          done += 1
          progress?(.queueing(done: done, total: total))
        }
        if let lastError {
          queueFailures.append(
            failed == items.count
              ? "“\(source.source.label)” could not be queued: \(lastError.localizedDescription)"
              : "\(failed) of “\(source.source.label)”'s tracks could not be queued")
        }
      case .stream:
        break
      }
    }
    warnings += queueFailures
    guard queued > 0 else {
      throw ActivationError.queueFailed(presetName: preset.name, reasons: queueFailures)
    }

    let remaining = try await prune(
      group: groupID, dedupe: preset.dedupe, blocklist: CompiledBlocklist(blocklist))
    guard remaining > 0 else {
      throw ActivationError.nothingPlayable(
        presetName: preset.name, reasons: ["everything queued is on the blocklist"])
    }

    try await household.setPlayMode(
      group: groupID,
      PlayMode(shuffle: effective.shuffle, repeat: effective.repeatAll ? .all : .off))

    // Volumes after grouping (a join resets them) and before Play, so nothing is ever audible at
    // the wrong level.
    await applyVolumes(volumes, warnings: &warnings)

    progress?(.starting)
    // Sonos always opens a shuffled queue at position 1, and keeps the same track there, so pick
    // a start. Only when the queue loops: otherwise everything before the start never plays.
    var start = 1
    if effective.shuffle && effective.repeatAll && remaining > 1 {
      start = 1 + min(remaining - 1, Int(random() * Double(remaining)))
    }
    try await household.playFromQueue(group: groupID, trackNumber: start)
    return ActivationOutcome(groupID: groupID, warnings: warnings)
  }

  /// Pause the group the preset is playing on. Leaves grouping, volumes and the queue alone so
  /// it can be resumed. Does nothing if the preset's coordinator isn't leading a group.
  public func stop(_ preset: Preset) async throws {
    let snapshot = household.currentSnapshot
    guard
      let coordinator = Self.coordinator(of: preset, reachable: Self.reachableZoneIDs(in: snapshot)),
      let group = snapshot.group(coordinator.zoneId)
    else { return }
    try await household.pause(group: group.id)
  }

  /// A loose "is this preset playing?", from the snapshot alone (there is no activation record
  /// on the device):
  ///
  /// - the zone activation would pick as coordinator (the preset's own, or the first reachable
  ///   member if it's offline) leads a group;
  /// - that group is playing (or transitioning) a queue or a stream;
  /// - every room in the group belongs to the preset. Rooms the preset names may be missing
  ///   (offline, or someone took one out); a room it doesn't name means the group is something
  ///   else now.
  ///
  /// It can't tell whether the music is the preset's own, so another queue played on exactly
  /// these rooms also reads as active.
  public static func isActive(_ preset: Preset, in snapshot: HouseholdSnapshot) -> Bool {
    guard let coordinator = coordinator(of: preset, reachable: reachableZoneIDs(in: snapshot)),
      let group = snapshot.group(coordinator.zoneId),
      group.transportState.isActive,
      group.playbackKind == .queue || group.playbackKind == .stream
    else { return false }
    let presetZones = Set(preset.zones.map(\.zoneId))
    return group.memberZoneIDs.allSatisfy(presetZones.contains)
  }

  // MARK: - Steps

  static func reachableZoneIDs(in snapshot: HouseholdSnapshot) -> Set<String> {
    Set(snapshot.zones.filter { !$0.unreachable }.map(\.id))
  }

  /// The preset's coordinator if it answers, else the first member that does.
  static func coordinator(of preset: Preset, reachable: Set<String>) -> PresetZone? {
    if let preferred = preset.coordinatorZone, reachable.contains(preferred.zoneId) {
      return preferred
    }
    return preset.zones.first { reachable.contains($0.zoneId) }
  }

  /// Other music, never the TV or line-in.
  private func pauseOtherGroups(snapshot: HouseholdSnapshot, keeping zoneIDs: Set<String>) async {
    for group in snapshot.groups {
      guard !group.memberZoneIDs.contains(where: zoneIDs.contains),
        group.transportState == .playing,
        group.playbackKind != .tv, group.playbackKind != .lineIn
      else { continue }
      try? await household.pause(group: group.id)
    }
  }

  /// Exactly the preset's rooms in one group, one command at a time, skipping anything already
  /// true. The coordinator is only broken out when it's following someone else; a group it
  /// already leads has strays removed rather than being torn down.
  private func applyGrouping(
    snapshot: HouseholdSnapshot, coordinator: String, zoneIDs: [String], warnings: inout [String]
  ) async {
    let wanted = Set(zoneIDs)
    let group = snapshot.group(coordinator)
    do {
      if group == nil { try await household.leave(zone: coordinator) }
      let present = Set(group?.memberZoneIDs ?? [coordinator])
      for zoneID in zoneIDs where zoneID != coordinator && !present.contains(zoneID) {
        try await household.join(zone: zoneID, to: coordinator)
      }
      for zoneID in group?.memberZoneIDs ?? [] where zoneID != coordinator && !wanted.contains(zoneID) {
        try await household.leave(zone: zoneID)
      }
    } catch {
      warnings.append("Speakers could not be grouped as configured")
    }
  }

  private func applyVolumes(_ zones: [(zone: PresetZone, volume: Int)], warnings: inout [String])
    async
  {
    for (zone, volume) in zones {
      do {
        try await household.setZoneVolume(zone: zone.zoneId, volume)
        try await household.setZoneMute(zone: zone.zoneId, false)
      } catch {
        warnings.append("\(zone.zoneName)'s volume could not be set")
      }
    }
  }

  /// Under shuffle, queue order doesn't change what's heard, so put a small source first (Sonos
  /// expands containers before answering). Random among the small ones so the same album doesn't
  /// always lead; failing that, the smallest known.
  func orderForFastStart(_ sources: [ResolvedSource]) -> [ResolvedSource] {
    guard sources.count > 1 else { return sources }
    let quick = sources.indices.filter {
      guard let count = sources[$0].trackCount else { return false }
      return count > 0 && count <= Self.fastStartMaxTracks
    }
    let head: Int
    if !quick.isEmpty {
      head = quick[min(quick.count - 1, Int(random() * Double(quick.count)))]
    } else {
      head = sources.indices.min {
        (sources[$0].trackCount ?? .max) < (sources[$1].trackCount ?? .max)
      }!
    }
    var ordered = sources
    let first = ordered.remove(at: head)
    ordered.insert(first, at: 0)
    return ordered
  }

  /// Remove blocked tracks and (with `dedupe`) repeats, reading the queue back and removing from
  /// the back so earlier positions don't shift. A repeat is the same service item or the same
  /// title and artist. Nothing is playing yet, so no track needs protecting.
  ///
  /// - Returns: how many tracks are left.
  private func prune(group: String, dedupe: Bool, blocklist: CompiledBlocklist) async throws
    -> Int
  {
    let queue = try await household.queue(group: group)
    guard dedupe || !blocklist.isEmpty else { return queue.count }
    let remove = Self.positionsToPrune(queue, dedupe: dedupe, blocklist: blocklist)
    for position in remove.reversed() {
      try? await household.removeFromQueue(group: group, trackNumber: position)
    }
    return queue.count - remove.count
  }

  /// 1-based positions, ascending.
  static func positionsToPrune(_ queue: [QueueItem], dedupe: Bool, blocklist: CompiledBlocklist)
    -> [Int]
  {
    var seenIdentities = Set<String>()
    var seenSongs = Set<String>()
    var remove: [Int] = []
    for item in queue.sorted(by: { $0.position < $1.position }) {
      let track = item.track
      if blocklist.blocks(track) {
        remove.append(item.position)
        continue
      }
      let identity = TrackIdentity.identity(of: track.uri)
      let song = TrackIdentity.songKey(title: track.title, artist: track.artist)
      let duplicate =
        (identity.map(seenIdentities.contains) ?? false) || (song.map(seenSongs.contains) ?? false)
      if !duplicate {
        if let identity { seenIdentities.insert(identity) }
        if let song { seenSongs.insert(song) }
      } else if dedupe {
        remove.append(item.position)
      }
    }
    return remove
  }
}
