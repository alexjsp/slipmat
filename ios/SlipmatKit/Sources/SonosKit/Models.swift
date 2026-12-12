import Foundation

/// A room. Bonded satellites and subs are folded in and a stereo pair is one zone, exactly as the
/// server models it. The id is the coordinating device's `RINCON_…` UUID.
public struct Zone: Identifiable, Sendable, Hashable, Codable {
  public var id: String
  public var name: String
  public var volume: Int
  public var muted: Bool
  /// Can't be controlled right now (offline, or it stopped answering).
  public var unreachable: Bool
  /// Bonded members folded into this zone, for display only.
  public var bondedDeviceCount: Int
  /// Has an HDMI/optical input, so it can be on TV audio.
  public var isHomeTheater: Bool
  /// `http://<ip>:1400`, the device that answers for this zone.
  public var baseURL: URL

  public init(
    id: String, name: String, volume: Int, muted: Bool, unreachable: Bool = false,
    bondedDeviceCount: Int = 1, isHomeTheater: Bool = false, baseURL: URL
  ) {
    self.id = id
    self.name = name
    self.volume = volume
    self.muted = muted
    self.unreachable = unreachable
    self.bondedDeviceCount = bondedDeviceCount
    self.isHomeTheater = isHomeTheater
    self.baseURL = baseURL
  }
}

public enum TransportState: String, Sendable, Codable {
  case playing = "PLAYING"
  case paused = "PAUSED_PLAYBACK"
  case stopped = "STOPPED"
  case transitioning = "TRANSITIONING"

  /// Playing, or about to be. What "is music on" means everywhere in the app.
  public var isActive: Bool { self == .playing || self == .transitioning }
}

/// How a group is getting its audio. Only `queue` can be shuffled, skipped through and added to.
public enum PlaybackKind: String, Sendable, Codable {
  case queue, stream, tv, lineIn, idle, unknown
}

public enum PlayMode: String, Sendable, Codable, CaseIterable {
  case normal = "NORMAL"
  case repeatAll = "REPEAT_ALL"
  case repeatOne = "REPEAT_ONE"
  case shuffleNoRepeat = "SHUFFLE_NOREPEAT"
  case shuffle = "SHUFFLE"
  case shuffleRepeatOne = "SHUFFLE_REPEAT_ONE"

  public var isShuffled: Bool {
    self == .shuffle || self == .shuffleNoRepeat || self == .shuffleRepeatOne
  }
  public var repeatMode: RepeatMode {
    switch self {
    case .normal, .shuffleNoRepeat: .off
    case .repeatAll, .shuffle: .all
    case .repeatOne, .shuffleRepeatOne: .one
    }
  }
  public init(shuffle: Bool, repeat: RepeatMode) {
    switch (shuffle, `repeat`) {
    case (false, .off): self = .normal
    case (false, .all): self = .repeatAll
    case (false, .one): self = .repeatOne
    case (true, .off): self = .shuffleNoRepeat
    case (true, .all): self = .shuffle
    case (true, .one): self = .shuffleRepeatOne
    }
  }
}

public enum RepeatMode: String, Sendable, Codable { case off, all, one }

public struct Track: Sendable, Hashable, Codable {
  public var uri: String
  public var title: String?
  public var artist: String?
  public var album: String?
  /// Absolute, already resolved against the speaker (`/getaa?…` becomes `http://ip:1400/getaa?…`).
  public var artURL: URL?
  public var duration: TimeInterval?

  public init(
    uri: String, title: String? = nil, artist: String? = nil, album: String? = nil,
    artURL: URL? = nil, duration: TimeInterval? = nil
  ) {
    self.uri = uri
    self.title = title
    self.artist = artist
    self.album = album
    self.artURL = artURL
    self.duration = duration
  }
}

public struct Group: Identifiable, Sendable, Hashable, Codable {
  /// The coordinator's zone id.
  public var id: String { coordinatorZoneID }
  public var coordinatorZoneID: String
  /// Coordinator first, then the rest in name order.
  public var memberZoneIDs: [String]
  public var transportState: TransportState
  public var playbackKind: PlaybackKind
  public var playMode: PlayMode
  public var crossfade: Bool
  public var currentTrack: Track?
  /// 1-based position in the queue when `playbackKind == .queue`.
  public var queueTrackNumber: Int?
  /// Elapsed time as of `positionUpdatedAt`; extrapolate while playing.
  public var position: TimeInterval?
  public var positionUpdatedAt: Date
  /// Group volume as Sonos reports it.
  public var volume: Int
  public var muted: Bool

  public init(
    coordinatorZoneID: String, memberZoneIDs: [String], transportState: TransportState,
    playbackKind: PlaybackKind, playMode: PlayMode = .normal, crossfade: Bool = false,
    currentTrack: Track? = nil, queueTrackNumber: Int? = nil, position: TimeInterval? = nil,
    positionUpdatedAt: Date = .now, volume: Int, muted: Bool = false
  ) {
    self.coordinatorZoneID = coordinatorZoneID
    self.memberZoneIDs = memberZoneIDs
    self.transportState = transportState
    self.playbackKind = playbackKind
    self.playMode = playMode
    self.crossfade = crossfade
    self.currentTrack = currentTrack
    self.queueTrackNumber = queueTrackNumber
    self.position = position
    self.positionUpdatedAt = positionUpdatedAt
    self.volume = volume
    self.muted = muted
  }

  /// Elapsed time now, extrapolated from the last report while playing.
  public func position(at date: Date) -> TimeInterval? {
    guard let position else { return nil }
    guard transportState == .playing else { return position }
    let elapsed = position + date.timeIntervalSince(positionUpdatedAt)
    if let duration = currentTrack?.duration, duration > 0 { return min(elapsed, duration) }
    return elapsed
  }
}

public struct HouseholdSnapshot: Sendable, Hashable {
  public var householdID: String?
  /// Sorted by name.
  public var zones: [Zone]
  /// Sorted by coordinator name.
  public var groups: [Group]
  /// False until the first topology has been read.
  public var ready: Bool
  public var revision: Int

  public init(
    householdID: String? = nil, zones: [Zone] = [], groups: [Group] = [], ready: Bool = false,
    revision: Int = 0
  ) {
    self.householdID = householdID
    self.zones = zones
    self.groups = groups
    self.ready = ready
    self.revision = revision
  }

  public static let empty = HouseholdSnapshot()

  public func zone(_ id: String) -> Zone? { zones.first { $0.id == id } }
  public func group(_ id: String) -> Group? { groups.first { $0.id == id } }
  public func group(containing zoneID: String) -> Group? {
    groups.first { $0.memberZoneIDs.contains(zoneID) }
  }
  public var playingGroups: [Group] { groups.filter { $0.transportState.isActive } }
}

public struct QueueItem: Sendable, Hashable, Identifiable {
  /// 1-based queue position, which is what Sonos addresses tracks by.
  public var position: Int
  public var id: Int { position }
  public var track: Track

  public init(position: Int, track: Track) {
    self.position = position
    self.track = track
  }
}

/// One entry from `ContentDirectory.Browse`. `uri` and `resMD` are kept exactly as Sonos sent
/// them (percent-encoded and XML-encoded respectively); re-encoding them breaks service playback.
public struct BrowseItem: Sendable, Hashable, Identifiable, Codable {
  public var id: String
  public var parentID: String?
  public var title: String
  public var subtitle: String?
  public var artURL: URL?
  public var uri: String?
  /// `r:resMD` from favourites: the DIDL Sonos wants alongside `uri`, still XML-encoded.
  public var resMD: String?
  public var upnpClass: String
  public var isContainer: Bool
  /// The DIDL-Lite document to hand Sonos with `uri`, unescaped: a favourite's `resMD` decoded
  /// once, or this entry's own element wrapped as a document (library items, queue tracks).
  public var metadata: String?

  public init(
    id: String, parentID: String? = nil, title: String, subtitle: String? = nil,
    artURL: URL? = nil, uri: String? = nil, resMD: String? = nil, upnpClass: String,
    isContainer: Bool, metadata: String? = nil
  ) {
    self.metadata = metadata
    self.id = id
    self.parentID = parentID
    self.title = title
    self.subtitle = subtitle
    self.artURL = artURL
    self.uri = uri
    self.resMD = resMD
    self.upnpClass = upnpClass
    self.isContainer = isContainer
  }
}

public struct BrowsePage: Sendable, Hashable {
  public var items: [BrowseItem]
  public var totalMatches: Int

  public init(items: [BrowseItem], totalMatches: Int) {
    self.items = items
    self.totalMatches = totalMatches
  }
}

extension BrowseItem {
  /// What to enqueue or play for this entry, if it is playable.
  public var playable: PlayableItem? {
    guard let uri, !uri.isEmpty else { return nil }
    return PlayableItem(uri: uri, metadata: metadata ?? "")
  }
}

/// A music-service account as Sonos addresses it: `sn=` in the item URIs and the
/// `SA_RINCON<type>_…` descriptor (`cdudn`) in their DIDL.
public struct ServiceAccount: Sendable, Hashable {
  public var serviceID: Int
  public var serial: Int
  /// E.g. `SA_RINCON2311_X_#Svc2311-0-Token`. Nil when no item carried one.
  public var descriptor: String?

  public init(serviceID: Int, serial: Int, descriptor: String? = nil) {
    self.serviceID = serviceID
    self.serial = serial
    self.descriptor = descriptor
  }

  /// The service type from the descriptor (`SA_RINCON2311_…` → 2311).
  public var serviceType: Int? {
    guard let descriptor, descriptor.hasPrefix("SA_RINCON") else { return nil }
    return Int(descriptor.dropFirst("SA_RINCON".count).prefix { $0.isNumber })
  }

  /// Reads the account off items that already hold the service's URIs: the first serial seen,
  /// and a descriptor from an item with that serial (any item of the service failing that).
  /// `metadata` may be XML-encoded or not.
  public static func learn(
    serviceID: Int, from items: [(uri: String, metadata: String?)]
  ) -> ServiceAccount? {
    let matching = items.compactMap { item -> (serial: Int, descriptor: String?)? in
      guard let serial = SonosURIs.accountSerial(in: item.uri, serviceID: serviceID) else {
        return nil
      }
      let descriptor = DIDL.cdudn(in: item.metadata).flatMap { $0.hasPrefix("SA_RINCON") ? $0 : nil }
      return (serial, descriptor)
    }
    guard let serial = matching.first?.serial else { return nil }
    let descriptor =
      matching.first { $0.serial == serial && $0.descriptor != nil }?.descriptor
      ?? matching.lazy.compactMap(\.descriptor).first
    return ServiceAccount(serviceID: serviceID, serial: serial, descriptor: descriptor)
  }
}

/// Something that can be handed to `AddURIToQueue` / `SetAVTransportURI`.
public struct PlayableItem: Sendable, Hashable, Codable {
  public var uri: String
  /// A full DIDL-Lite document, unescaped (the SOAP layer escapes it once).
  public var metadata: String

  public init(uri: String, metadata: String) {
    self.uri = uri
    self.metadata = metadata
  }
}

public enum SonosError: Error, Sendable, Equatable, LocalizedError {
  /// A UPnP fault with the speaker's error code, e.g. 800 = music service not connected.
  case upnp(code: Int, action: String)
  case http(status: Int, action: String)
  case unreachable(String)
  case notFound(String)
  case invalidResponse(String)

  public var errorDescription: String? {
    switch self {
    case .upnp(800, _): "That music service isn't connected to this Sonos system."
    case .upnp(let code, let action): "Sonos refused \(action) (error \(code))."
    case .http(let status, let action): "Sonos returned HTTP \(status) for \(action)."
    case .unreachable(let what): "Couldn't reach \(what)."
    case .notFound(let what): "Couldn't find \(what)."
    case .invalidResponse(let what): "Sonos sent something unexpected (\(what))."
    }
  }
}
