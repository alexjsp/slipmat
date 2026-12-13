import Foundation

/// Track identity helpers ported from `packages/server/src/sonos/uris.ts` and
/// `packages/server/src/presets/duplicates.ts`.
enum TrackIdentity {
  private static let audioExtensions = [
    "mp3", "mp4", "m4a", "aac", "flac", "ogg", "opus", "wav", "wma", "alac",
  ]

  /// The service item a URI points at, whatever scheme delivers it. Sonos rewrites URIs once it
  /// resolves them (`x-sonos-http:librarytrack%3aa.123.mp4?sid=204` comes back as
  /// `x-sonosapi-hls-static:librarytrack:a.123?sid=204`), so compare these, not raw URIs.
  static func identity(of uri: String?) -> String? {
    guard let uri, !uri.isEmpty else { return nil }
    var rest = Substring(uri)
    if let colon = rest.firstIndex(of: ":"),
      rest[..<colon].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
      colon != rest.startIndex
    {
      rest = rest[rest.index(after: colon)...]
    }
    if let query = rest.firstIndex(of: "?") { rest = rest[..<query] }
    var value = String(rest)
    if let dot = value.lastIndex(of: "."),
      audioExtensions.contains(value[value.index(after: dot)...].lowercased())
    {
      value = String(value[..<dot])
    }
    guard !value.isEmpty else { return nil }
    return (value.removingPercentEncoding ?? value).lowercased()
  }

  /// Identifies a song by title and artist, so the same recording reached through two playlists
  /// (which Apple Music gives different ids) is still a duplicate. Nil when either is missing.
  static func songKey(title: String?, artist: String?) -> String? {
    let title = normalise(title)
    let artist = normalise(artist)
    guard !title.isEmpty, !artist.isEmpty else { return nil }
    return "\(title) \(artist)"
  }

  private static func normalise(_ value: String?) -> String {
    guard let value, !value.isEmpty else { return "" }
    return decodeEntities(value).lowercased()
      .split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  static func decodeEntities(_ input: String) -> String {
    input
      .replacingOccurrences(of: "&lt;", with: "<")
      .replacingOccurrences(of: "&gt;", with: ">")
      .replacingOccurrences(of: "&quot;", with: "\"")
      .replacingOccurrences(of: "&apos;", with: "'")
      .replacingOccurrences(of: "&amp;", with: "&")
  }

  static func escapeXML(_ input: String) -> String {
    input
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }
}
