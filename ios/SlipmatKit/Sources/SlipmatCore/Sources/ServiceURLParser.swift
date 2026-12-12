import Foundation

/// A Spotify or Apple Music item, parsed from a share link or a native URI.
/// A port of `packages/server/src/sources/service-urls.ts`.
public struct ServiceRef: Sendable, Hashable {
  public enum Service: String, Sendable, Hashable {
    case spotify, appleMusic

    public var displayName: String {
      switch self {
      case .spotify: "Spotify"
      case .appleMusic: "Apple Music"
      }
    }
  }

  public enum Kind: String, Sendable, Hashable { case track, album, playlist, artist }

  public var service: Service
  public var kind: Kind
  /// Service-native id: a Spotify base-62 id, or an Apple Music numeric / `pl.` id.
  public var id: String
  /// Apple Music only; catalogue ids are meaningful within a storefront.
  public var storefront: String?

  public init(service: Service, kind: Kind, id: String, storefront: String? = nil) {
    self.service = service
    self.kind = kind
    self.id = id
    self.storefront = storefront
  }

  /// Canonical form, `spotify:playlist:37i9…` or `apple:album:1440826303`, as the server writes it.
  public var uri: String {
    "\(service == .spotify ? "spotify" : "apple"):\(kind.rawValue):\(id)"
  }

  /// A single track is one item; everything else is a container Sonos expands.
  public var isContainer: Bool { kind != .track }
}

public enum ServiceURLParser {
  public static let unsupportedMessage =
    "Paste a Spotify or Apple Music link to a playlist, album, artist or track."

  /// Accepts a share URL (with or without a scheme) or a `spotify:` URI. Nil for anything else.
  public static func parse(_ string: String) -> ServiceRef? {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    if let native = parseSpotifyURI(trimmed) { return native }

    guard
      let components = URLComponents(
        string: trimmed.contains("://") ? trimmed : "https://\(trimmed)"),
      let host = components.host?.lowercased(), !host.isEmpty
    else { return nil }

    if host.hasSuffix("spotify.com") || host == "spotify.link" {
      return parseSpotify(components)
    }
    if host.hasSuffix("music.apple.com") { return parseApple(components) }
    return nil
  }

  private static func kind(_ value: String) -> ServiceRef.Kind? {
    ServiceRef.Kind(rawValue: value)
  }

  private static func isSpotifyID(_ id: some StringProtocol) -> Bool {
    (16...32).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
  }

  private static func parseSpotifyURI(_ value: String) -> ServiceRef? {
    let parts = value.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == "spotify", let kind = kind(String(parts[1])),
      isSpotifyID(parts[2])
    else { return nil }
    return ServiceRef(service: .spotify, kind: kind, id: String(parts[2]))
  }

  /// `open.spotify.com/[intl-xx/]<type>/<id>`
  private static func parseSpotify(_ components: URLComponents) -> ServiceRef? {
    let segments = components.path.split(separator: "/").map(String.init)
    let start = segments.first?.hasPrefix("intl-") == true ? 1 : 0
    guard segments.count > start + 1, let kind = kind(segments[start]) else { return nil }
    let id = segments[start + 1]
    guard isSpotifyID(id) else { return nil }
    return ServiceRef(service: .spotify, kind: kind, id: id)
  }

  /// `music.apple.com/<storefront>/<type>/<slug>/<id>[?i=<trackId>]`
  private static func parseApple(_ components: URLComponents) -> ServiceRef? {
    let segments = components.path.split(separator: "/").map(String.init)
    guard segments.count >= 2 else { return nil }
    let storefront = segments[0]
    let type = segments[1]

    // A song shared from an album is the album URL plus `?i=<trackId>`.
    if type == "album",
      let trackID = components.queryItems?.first(where: { $0.name == "i" })?.value,
      !trackID.isEmpty
    {
      return ServiceRef(service: .appleMusic, kind: .track, id: trackID, storefront: storefront)
    }

    guard let id = segments.last, isAppleID(id) else { return nil }
    let kind: ServiceRef.Kind
    switch type {
    case "album": kind = .album
    case "playlist": kind = .playlist
    case "artist": kind = .artist
    case "song": kind = .track
    default: return nil
    }
    return ServiceRef(service: .appleMusic, kind: kind, id: id, storefront: storefront)
  }

  /// `^(pl\.)?[A-Za-z0-9.-]+$`
  private static func isAppleID(_ id: String) -> Bool {
    let body = id.hasPrefix("pl.") ? id.dropFirst(3) : Substring(id)
    return !body.isEmpty
      && body.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
  }
}
