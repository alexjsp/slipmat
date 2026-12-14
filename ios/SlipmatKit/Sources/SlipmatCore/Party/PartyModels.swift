import Foundation

// Swift mirrors of `packages/shared/src/party.ts`. Everything here is per viewer: `votedByMe` and
// `isHost` depend on who asked.

public struct PartyState: Codable, Sendable, Hashable {
  public var party: PartyView?
  /// Gets playback controls, removal and End Party. True for everyone when the server has no
  /// password.
  public var isHost: Bool
  /// Where guests outside the house reach the party, without a trailing slash, when the server
  /// has a public address. Nil from servers older than the guest port.
  public var publicUrl: String?

  public init(party: PartyView?, isHost: Bool, publicUrl: String? = nil) {
    self.party = party
    self.isHost = isHost
    self.publicUrl = publicUrl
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
  /// Goes in the invite link, and on every request through the guest port. Changes when the host
  /// makes a new link. Nil from servers older than the guest port.
  public var inviteToken: String?

  public init(
    id: String, presetId: String?, presetName: String, groupId: String, groupName: String,
    transportState: String, positionSeconds: Double?, positionAt: Date, current: PartyTrack?,
    played: [PartyTrack], upcoming: [PartyTrack], canAdd: Bool, hideExplicit: Bool,
    inviteToken: String? = nil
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
    self.inviteToken = inviteToken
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

/// The page guests open to join: `/party/<token>` on the public address when there is one, and on
/// the address this app reaches the server at otherwise. Just `/party` from servers that don't
/// know about invite tokens.
public enum PartyInvite {
  public static func url(server: URL, publicUrl: String?, token: String?) -> URL {
    guard let token, !token.isEmpty else { return server.appending(path: "party") }
    let base = publicUrl.flatMap { URL(string: $0) }.flatMap { $0.host() == nil ? nil : $0 } ?? server
    return base.appending(path: "party").appending(path: token)
  }
}

/// An "Open in app" link from the web party page:
/// `slipmat://party?url=<percent-encoded base URL>&token=<invite token>`. It opens that party as a
/// guest, whatever server the app is paired with.
public struct PartyLink: Sendable, Hashable, Codable {
  /// The server's address as the guest reached it, without a trailing slash: the guest port on
  /// the network, or a public `https://` address.
  public var baseURL: URL
  public var token: String

  public init(baseURL: URL, token: String) {
    self.baseURL = baseURL
    self.token = token
  }

  public init?(url: URL) {
    guard url.scheme?.lowercased() == "slipmat",
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.host?.lowercased() == "party"
    else { return nil }
    let items = components.queryItems ?? []
    let value = { (name: String) in items.first { $0.name == name }?.value }
    guard let token = value("token")?.trimmingCharacters(in: .whitespaces), !token.isEmpty,
      let raw = value("url"), var base = URLComponents(string: raw),
      let scheme = base.scheme?.lowercased(), scheme == "http" || scheme == "https",
      let host = base.host, !host.isEmpty
    else { return nil }
    base.scheme = scheme
    base.query = nil
    base.fragment = nil
    base.user = nil
    base.password = nil
    while base.path.hasSuffix("/") { base.path.removeLast() }
    guard let baseURL = base.url else { return nil }
    self.init(baseURL: baseURL, token: token)
  }
}

/// `GET /api/public-access`, for the host: whether guests outside the house can reach the party.
/// Only the parts the app shows.
public struct PublicAccess: Decodable, Sendable, Hashable {
  public struct Check: Decodable, Sendable, Hashable {
    /// `ok`, `failed` or `unchecked`.
    public var status: String
    public var message: String?
  }

  /// Nil when there is no public address: invites only work on the home network.
  public var url: String?
  public var check: Check?

  public init(url: String?, check: Check?) {
    self.url = url
    self.check = check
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
