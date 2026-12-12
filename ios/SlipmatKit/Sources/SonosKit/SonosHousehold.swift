import Foundation

/// Everything the app does to a Sonos system goes through this. `RealSonosHousehold` talks UPnP
/// to speakers on the LAN; `FakeSonosHousehold` is an in-memory house for tests and previews.
///
/// Group ids are coordinator zone ids. Every mutating call applies its effect to the next
/// snapshot optimistically, then the speakers' events (or a poll) confirm it.
public protocol SonosHousehold: AnyObject, Sendable {
  /// A new stream that yields the current snapshot immediately, then every change.
  func snapshots() -> AsyncStream<HouseholdSnapshot>
  /// The latest snapshot, synchronously.
  var currentSnapshot: HouseholdSnapshot { get }

  /// Start discovery and live updates. Idempotent. Call when the app becomes active.
  func start() async
  /// Drop subscriptions and timers. Call when the app goes to the background. The snapshot
  /// keeps its rooms and groups but stops being `ready` until `start()` (or `refresh()`) has
  /// read the speakers again.
  func suspend() async
  /// Re-read topology and every group's state now.
  func refresh() async

  // MARK: Transport (group)

  func play(group: String) async throws
  func pause(group: String) async throws
  func next(group: String) async throws
  func previous(group: String) async throws
  func seek(group: String, to seconds: TimeInterval) async throws
  func setPlayMode(group: String, _ mode: PlayMode) async throws
  func setCrossfade(group: String, _ on: Bool) async throws

  // MARK: Volume

  func setGroupVolume(group: String, _ volume: Int) async throws
  func setGroupMute(group: String, _ muted: Bool) async throws
  func setZoneVolume(zone: String, _ volume: Int) async throws
  func setZoneMute(zone: String, _ muted: Bool) async throws

  // MARK: Grouping

  /// Make `zone` a member of the group coordinated by `coordinator`.
  func join(zone: String, to coordinator: String) async throws
  /// Take `zone` out of its group so it stands alone (keeps playing nothing).
  func leave(zone: String) async throws

  // MARK: Queue (addressed by the group's coordinator)

  func queue(group: String) async throws -> [QueueItem]
  /// Add to the queue. `position` is 1-based and 0 appends. Returns the first new track number.
  @discardableResult
  func addToQueue(group: String, _ item: PlayableItem, position: Int, asNext: Bool) async throws
    -> Int
  func removeFromQueue(group: String, trackNumber: Int) async throws
  /// Move `count` tracks starting at `start` to before `insertBefore` (all 1-based).
  func reorderQueue(group: String, start: Int, count: Int, insertBefore: Int) async throws
  func clearQueue(group: String) async throws
  /// Point the group at its own queue (if it isn't) and play from `trackNumber`.
  func playFromQueue(group: String, trackNumber: Int) async throws
  /// Play a stream or a single item directly, replacing whatever the group was on.
  func playURI(group: String, _ item: PlayableItem) async throws

  // MARK: Browsing (any reachable speaker answers)

  /// `ContentDirectory.Browse` with BrowseDirectChildren. Ids such as `FV:2`, `SQ:`, `A:ALBUM`.
  func browse(_ objectID: String, start: Int, count: Int) async throws -> BrowsePage

  /// `ContentDirectory.Browse` with BrowseMetadata: the object itself (its own `res` and DIDL),
  /// e.g. `SQ:12` or `A:ALBUM/Some%20Album`. Nil when Sonos doesn't describe it.
  func browseMetadata(_ objectID: String) async throws -> BrowseItem?

  /// The household's Apple Music account serial number (`sn=`), learned from favourites and
  /// queues that already hold Apple Music items. Nil if none has been seen.
  func appleMusicAccountSerial() async -> Int?

  /// The household's account on a music service (`sid=`): its serial and `SA_RINCON…`
  /// descriptor, learned from favourites and queues that already hold that service's items.
  /// Nil if none has been seen.
  func serviceAccount(serviceID: Int) async -> ServiceAccount?
}

extension SonosHousehold {
  public func browseMetadata(_ objectID: String) async throws -> BrowseItem? { nil }
  public func serviceAccount(serviceID: Int) async -> ServiceAccount? { nil }

  /// Pages through a whole container.
  public func browseAll(_ objectID: String, limit: Int = 5000) async throws -> [BrowseItem] {
    var items: [BrowseItem] = []
    while items.count < limit {
      let page = try await browse(objectID, start: items.count, count: 500)
      items += page.items
      if page.items.isEmpty || items.count >= page.totalMatches { break }
    }
    return items
  }
}
