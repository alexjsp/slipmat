import Foundation
import Observation

/// Presets and the blocklist, kept on disk as one JSON file (written atomically) so the app,
/// its intents and its controls can share it through the App Group container.
///
/// Every local edit is stamped with `updatedAt` and marked dirty until a paired server has
/// accepted it; deletions leave a tombstone until then. Sync goes through the internal methods
/// at the bottom, which never mark anything dirty.
@MainActor
@Observable
public final class PresetStore {
  /// Live presets, sorted by position.
  public private(set) var presets: [Preset] = []
  public private(set) var blocklist: [BlockRule] = []

  /// Anything edited here that a server hasn't accepted yet.
  public var hasPendingChanges: Bool {
    records.contains(where: \.dirty) || blocklistRecord.dirty
  }

  @ObservationIgnored private var records: [PresetRecord] = []
  @ObservationIgnored private var blocklistRecord = BlocklistRecord()
  @ObservationIgnored private var cursors: [String: String] = [:]
  @ObservationIgnored private let fileURL: URL
  @ObservationIgnored private let now: @Sendable () -> Date
  /// Told about every local edit, so a paired connection can schedule a push.
  @ObservationIgnored var onLocalChange: (@MainActor () -> Void)?

  /// - Parameter directory: where to keep `slipmat-store.json`; created if missing. The app
  ///   passes its App Group container.
  public convenience init(directory: URL) {
    self.init(directory: directory, now: { Date() })
  }

  init(directory: URL, now: @escaping @Sendable () -> Date) {
    fileURL = directory.appending(path: "slipmat-store.json")
    self.now = now
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    load()
  }

  // MARK: - Reading

  public func preset(id: String) -> Preset? { presets.first { $0.id == id } }

  // MARK: - Local edits

  /// Save a new or edited preset. Stamps `updatedAt` and marks it for the next sync; a new one
  /// goes last.
  public func save(_ preset: Preset) {
    var preset = preset
    preset.updatedAt = stamp()
    if let index = records.firstIndex(where: { $0.preset.id == preset.id }) {
      if records[index].deletedAt != nil { preset.position = nextPosition() }
      records[index] = PresetRecord(preset: preset, dirty: true, deletedAt: nil)
    } else {
      preset.position = nextPosition()
      records.append(PresetRecord(preset: preset, dirty: true, deletedAt: nil))
    }
    commitLocalChange()
  }

  /// Delete a preset, leaving a tombstone for sync to carry to the server.
  public func delete(id: String) {
    guard let index = records.firstIndex(where: { $0.preset.id == id && $0.deletedAt == nil })
    else { return }
    records[index].deletedAt = stamp()
    records[index].dirty = true
    commitLocalChange()
  }

  /// Reorder, as `List.onMove` reports it. Positions are renumbered from zero and only presets
  /// whose position actually changed are stamped.
  public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
    // `Array.move(fromOffsets:toOffset:)` is SwiftUI's; same semantics here.
    let moving = source.filter { presets.indices.contains($0) }.map { presets[$0] }
    var ordered = presets.enumerated().filter { !source.contains($0.offset) }.map(\.element)
    let insertAt = destination - source.count(in: 0..<min(destination, presets.count))
    ordered.insert(contentsOf: moving, at: max(0, min(insertAt, ordered.count)))
    let time = stamp()
    var changed = false
    for (position, preset) in ordered.enumerated() where preset.position != position {
      guard let index = records.firstIndex(where: { $0.preset.id == preset.id }) else { continue }
      records[index].preset.position = position
      records[index].preset.updatedAt = time
      records[index].dirty = true
      changed = true
    }
    if changed { commitLocalChange() }
  }

  public func setBlocklist(_ rules: [BlockRule]) {
    blocklistRecord = BlocklistRecord(rules: rules, updatedAt: stamp(), dirty: true)
    commitLocalChange()
  }

  // MARK: - Sync (internal)

  struct Tombstone: Equatable {
    var id: String
    var deletedAt: Date
  }

  func cursor(for server: String) -> String? { cursors[server] }

  func setCursor(_ cursor: String?, for server: String) {
    cursors[server] = cursor
    persist()
  }

  /// Everything local becomes something to push, so pairing with a server merges into it
  /// instead of a first full sync dropping presets the server has never seen.
  func markAllDirty() {
    for index in records.indices { records[index].dirty = true }
    if blocklistRecord.updatedAt != nil || !blocklistRecord.rules.isEmpty {
      blocklistRecord.dirty = true
      if blocklistRecord.updatedAt == nil { blocklistRecord.updatedAt = stamp() }
    }
    commit()
  }

  var dirtyPresets: [Preset] {
    records.filter { $0.dirty && $0.deletedAt == nil }.map(\.preset)
  }

  var dirtyTombstones: [Tombstone] {
    records.compactMap { record in
      guard record.dirty, let deletedAt = record.deletedAt else { return nil }
      return Tombstone(id: record.preset.id, deletedAt: deletedAt)
    }
  }

  var dirtyBlocklist: (rules: [BlockRule], updatedAt: Date)? {
    guard blocklistRecord.dirty else { return nil }
    return (blocklistRecord.rules, blocklistRecord.updatedAt ?? stamp())
  }

  /// A preset from the server. Taken unless the local copy has unsent edits at least as new
  /// (newest edit wins; a tie keeps the local copy, which is then pushed and the server decides).
  func applyRemote(_ remote: Preset) {
    if let index = records.firstIndex(where: { $0.preset.id == remote.id }) {
      let local = records[index]
      let localStamp = local.deletedAt ?? local.preset.updatedAt
      if local.dirty && localStamp >= remote.updatedAt { return }
      records[index] = PresetRecord(
        preset: Self.orderingZones(remote, like: local.preset), dirty: false, deletedAt: nil)
    } else {
      records.append(
        PresetRecord(preset: Self.orderingZones(remote, like: nil), dirty: false, deletedAt: nil))
    }
    commit()
  }

  /// The server doesn't promise zone order. Keep the local order for rooms already known, then
  /// put the coordinator first among the rest, so a no-op round trip doesn't reshuffle the editor.
  static func orderingZones(_ remote: Preset, like local: Preset?) -> Preset {
    var preset = remote
    let localOrder = Dictionary(
      (local?.zones ?? []).enumerated().map { ($1.zoneId, $0) }, uniquingKeysWith: { a, _ in a })
    let indexed = remote.zones.enumerated().map { ($0, $1) }
    preset.zones = indexed.sorted { a, b in
      let rankA = localOrder[a.1.zoneId] ?? Int.max
      let rankB = localOrder[b.1.zoneId] ?? Int.max
      if rankA != rankB { return rankA < rankB }
      if a.1.isCoordinator != b.1.isCoordinator { return a.1.isCoordinator }
      return a.0 < b.0
    }.map(\.1)
    return preset
  }

  /// The server deleted a preset. Kept only if it has unsent edits made after the deletion.
  func applyRemoteDeletion(id: String, deletedAt: Date) {
    guard let index = records.firstIndex(where: { $0.preset.id == id }) else { return }
    let local = records[index]
    if local.dirty && local.deletedAt == nil && local.preset.updatedAt > deletedAt { return }
    records.remove(at: index)
    commit()
  }

  /// After a full sync: anything the server doesn't have and nobody edited here goes.
  func dropClean(notIn remoteIDs: Set<String>) {
    let before = records.count
    records.removeAll { !$0.dirty && !remoteIDs.contains($0.preset.id) }
    if records.count != before { commit() }
  }

  /// The server took a push. Clean unless it was edited again while the push was in flight.
  func markPushed(id: String, updatedAt: Date) {
    guard let index = records.firstIndex(where: { $0.preset.id == id }),
      records[index].deletedAt == nil, records[index].preset.updatedAt == updatedAt
    else { return }
    records[index].dirty = false
    commit()
  }

  /// The server refused a push because its copy is newer: take its copy, or its deletion.
  func adoptServerCopy(_ remote: Preset?, id: String, pushedAt updatedAt: Date) {
    guard let index = records.firstIndex(where: { $0.preset.id == id }),
      records[index].deletedAt == nil, records[index].preset.updatedAt == updatedAt
    else { return }
    if let remote {
      records[index] = PresetRecord(preset: remote, dirty: false, deletedAt: nil)
    } else {
      records.remove(at: index)
    }
    commit()
  }

  /// A tombstone reached the server (or the server had a newer edit, which the next pull brings
  /// back). Either way there is nothing left to push.
  func clearTombstone(id: String, deletedAt: Date) {
    guard let index = records.firstIndex(where: { $0.preset.id == id }),
      records[index].deletedAt == deletedAt
    else { return }
    records.remove(at: index)
    commit()
  }

  func applyRemoteBlocklist(rules: [BlockRule], updatedAt: Date) {
    if blocklistRecord.dirty, let local = blocklistRecord.updatedAt, local >= updatedAt { return }
    blocklistRecord = BlocklistRecord(rules: rules, updatedAt: updatedAt, dirty: false)
    commit()
  }

  func markBlocklistPushed(updatedAt: Date) {
    guard blocklistRecord.dirty, blocklistRecord.updatedAt == updatedAt else { return }
    blocklistRecord.dirty = false
    commit()
  }

  func adoptServerBlocklist(rules: [BlockRule], updatedAt: Date, pushedAt: Date) {
    guard blocklistRecord.updatedAt == pushedAt else { return }
    blocklistRecord = BlocklistRecord(rules: rules, updatedAt: updatedAt, dirty: false)
    commit()
  }

  // MARK: - Persistence

  private func stamp() -> Date { now().truncatedToMilliseconds }

  private func nextPosition() -> Int {
    (records.filter { $0.deletedAt == nil }.map(\.preset.position).max() ?? -1) + 1
  }

  private func commitLocalChange() {
    commit()
    onLocalChange?()
  }

  private func commit() {
    publish()
    persist()
  }

  private func publish() {
    let live = records.filter { $0.deletedAt == nil }.map(\.preset)
    let sorted = live.sorted { ($0.position, $0.createdAt) < ($1.position, $1.createdAt) }
    if sorted != presets { presets = sorted }
    if blocklistRecord.rules != blocklist { blocklist = blocklistRecord.rules }
  }

  private func load() {
    guard let data = try? Data(contentsOf: fileURL),
      let file = try? JSONDecoder.slipmat.decode(StoreFile.self, from: data)
    else { return }
    records = file.presets
    blocklistRecord = file.blocklist
    cursors = file.cursors
    publish()
  }

  private func persist() {
    let file = StoreFile(presets: records, blocklist: blocklistRecord, cursors: cursors)
    guard let data = try? JSONEncoder.slipmat.encode(file) else { return }
    try? data.write(to: fileURL, options: [.atomic])
  }

  /// Re-read the file, e.g. when an App Intent in another process may have changed it.
  public func reload() { load() }
}

private struct PresetRecord: Codable {
  var preset: Preset
  var dirty: Bool
  var deletedAt: Date?
}

private struct BlocklistRecord: Codable {
  var rules: [BlockRule] = []
  /// Nil until the blocklist has been set here or received from a server.
  var updatedAt: Date?
  var dirty = false
}

private struct StoreFile: Codable {
  var presets: [PresetRecord]
  var blocklist: BlocklistRecord
  var cursors: [String: String]
}
