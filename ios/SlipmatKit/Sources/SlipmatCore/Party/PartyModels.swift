import Foundation

// Swift mirrors of `packages/shared/src/party.ts`. Everything here is per viewer: `votedByMe` and
// `isHost` depend on who asked.

public struct PartyState: Codable, Sendable, Hashable {
  public var party: PartyView?
  /// Gets playback controls, removal and End Party. True for everyone when the server has no
  /// password.
  public var isHost: Bool

  public init(party: PartyView?, isHost: Bool) {
    self.party = party
    self.isHost = isHost
  }
}

public struct PartyView: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  /// The preset that started the party, or nil for one started on what was already playing.
  public var presetId: String?
  public var presetName: String
  /// The coordinator zone of the group the party plays on.
  public var groupId: String
  public var groupName: String
  /// `PLAYING`, `PAUSED_PLAYBACK`, `STOPPED` or `TRANSITIONING`. Kept as text so a new state
  /// from a newer server doesn't fail the whole decode.
  public var transportState: String
  public var positionSeconds: Double?
  /// Server time `positionSeconds` was true at.
  public var positionAt: Date
  public var current: PartyTrack?
  /// Oldest first, at most five.
  public var played: [PartyTrack]
  /// In play order: the server reorders it as votes come in.
  public var upcoming: [PartyTrack]
  /// Guests can search and add songs.
  public var canAdd: Bool
  public var hideExplicit: Bool

  public init(
    id: String, presetId: String?, presetName: String, groupId: String, groupName: String,
    transportState: String, positionSeconds: Double?, positionAt: Date, current: PartyTrack?,
    played: [PartyTrack], upcoming: [PartyTrack], canAdd: Bool, hideExplicit: Bool
  ) {
    self.id = id
    self.presetId = presetId
    self.presetName = presetName
    self.groupId = groupId
    self.groupName = groupName
    self.transportState = transportState
    self.positionSeconds = positionSeconds
    self.positionAt = positionAt
    self.current = current
    self.played = played
    self.upcoming = upcoming
    self.canAdd = canAdd
    self.hideExplicit = hideExplicit
  }

  public var isPlaying: Bool { transportState == "PLAYING" || transportState == "TRANSITIONING" }

  /// Where the current track is at `date`: moved on from the server's last reading while
  /// playing, and kept inside the track.
  public func position(at date: Date) -> Double? {
    guard let positionSeconds else { return nil }
    var position = positionSeconds
    if transportState == "PLAYING" { position += max(0, date.timeIntervalSince(positionAt)) }
    if let duration = current?.durationSeconds, duration > 0 { position = min(position, duration) }
    return max(0, position)
  }
}

public struct PartyTrack: Codable, Sendable, Hashable, Identifiable {
  /// Stable for the life of the party, wherever the track moves.
  public var id: String
  public var title: String?
  public var artist: String?
  public var album: String?
  /// A server-relative `/api/art?…` path or an absolute Apple Music CDN URL.
  public var artUrl: String?
  public var durationSeconds: Double?
  public var votes: Int
  public var votedByMe: Bool
  public var addedByGuest: Bool
  /// Already handed to the speaker as the next song, so votes can't move it.
  public var locked: Bool

  public init(
    id: String, title: String?, artist: String?, album: String? = nil, artUrl: String? = nil,
    durationSeconds: Double? = nil, votes: Int = 0, votedByMe: Bool = false,
    addedByGuest: Bool = false, locked: Bool = false
  ) {
    self.id = id
    self.title = title
    self.artist = artist
    self.album = album
    self.artUrl = artUrl
    self.durationSeconds = durationSeconds
    self.votes = votes
    self.votedByMe = votedByMe
    self.addedByGuest = addedByGuest
    self.locked = locked
  }

  public func artURL(relativeTo server: URL) -> URL? { PartyArt.url(artUrl, relativeTo: server) }
}

public struct PartySearchResult: Codable, Sendable, Hashable, Identifiable {
  public var appleMusicId: String
  public var title: String
  public var artist: String
  public var album: String?
  public var artUrl: String?
  public var durationSeconds: Double?
  public var explicit: Bool
  /// Caught by the blocklist: shown, but can't be added.
  public var blocked: Bool
  /// Already coming up: adding it votes for that track instead.
  public var queuedTrackId: String?

  public var id: String { appleMusicId }

  public init(
    appleMusicId: String, title: String, artist: String, album: String? = nil,
    artUrl: String? = nil, durationSeconds: Double? = nil, explicit: Bool = false,
    blocked: Bool = false, queuedTrackId: String? = nil
  ) {
    self.appleMusicId = appleMusicId
    self.title = title
    self.artist = artist
    self.album = album
    self.artUrl = artUrl
    self.durationSeconds = durationSeconds
    self.explicit = explicit
    self.blocked = blocked
    self.queuedTrackId = queuedTrackId
  }

  public func artURL(relativeTo server: URL) -> URL? { PartyArt.url(artUrl, relativeTo: server) }
}

enum PartyArt {
  /// The server proxies speaker artwork under its own `/api/art`, so a path is resolved against
  /// whichever address the server was reached at.
  static func url(_ value: String?, relativeTo server: URL) -> URL? {
    guard let value, !value.isEmpty else { return nil }
    if value.hasPrefix("/") { return URL(string: value, relativeTo: server)?.absoluteURL }
    return URL(string: value)
  }
}

/// `{"type":"party","state":…}` from `/api/party/events`.
struct PartyEvent: Decodable {
  var type: String
  var state: PartyState?
}

struct PartySearchResponse: Decodable {
  var results: [PartySearchResult]
}
