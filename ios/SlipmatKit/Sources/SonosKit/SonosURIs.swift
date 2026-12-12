import Foundation

/// What a group is doing, read off the URIs it is playing. A port of the server's `uris.ts`.
public enum SonosURIs {
  static let tvPrefix = "x-sonos-htastream:"
  static let lineInPrefixes = ["x-rincon-stream:", "x-sonos-vli:"]
  static let queuePrefix = "x-rincon-queue:"
  static let followerPrefix = "x-rincon:"
  // `x-sonosapi-hls-static:` is deliberately absent: it is a fixed-length track delivered in
  // segments (Apple Music queue tracks once Sonos has resolved them), not radio.
  static let streamPrefixes = [
    "x-sonosapi-stream:", "x-sonosapi-radio:", "x-sonosapi-hls:", "x-rincon-mp3radio:", "aac:",
    "hls-radio:",
  ]

  public static func isTV(_ uri: String?) -> Bool { uri?.hasPrefix(tvPrefix) ?? false }

  public static func isLineIn(_ uri: String?) -> Bool {
    guard let uri else { return false }
    return lineInPrefixes.contains { uri.hasPrefix($0) }
  }

  public static func isFollower(_ uri: String?) -> Bool {
    guard let uri else { return false }
    return uri.hasPrefix(followerPrefix) && !uri.hasPrefix(queuePrefix)
  }

  public static func isStream(_ uri: String?) -> Bool {
    guard let uri else { return false }
    return streamPrefixes.contains { uri.hasPrefix($0) }
  }

  /// Containers make Sonos expand them before `AddURIToQueue` answers, which can take minutes.
  public static func isContainer(_ uri: String) -> Bool {
    uri.hasPrefix("x-rincon-cpcontainer:") || uri.hasPrefix("x-rincon-playlist:")
      || uri.hasPrefix("file:///jffs/settings/savedqueues.rsq")
  }

  /// `transportURI` is what the group is pointed at (`AVTransportURI`); `trackURI` is the
  /// track coming out of it. TV and line-in only show up reliably in the track URI.
  public static func classify(transportURI: String?, trackURI: String?) -> PlaybackKind {
    let transport = transportURI.flatMap { $0.isEmpty ? nil : $0 }
    let track = trackURI.flatMap { $0.isEmpty ? nil : $0 }
    if isTV(track) || isTV(transport) { return .tv }
    if isLineIn(track) || isLineIn(transport) { return .lineIn }
    if transport?.hasPrefix(queuePrefix) == true { return .queue }
    if isStream(track) || isStream(transport) { return .stream }
    if transport == nil && track == nil { return .idle }
    return .unknown
  }

  public static func queueURI(coordinator: String) -> String { "\(queuePrefix)\(coordinator)#0" }

  /// Matched by prefix: the fragment is a position, not part of the identity.
  public static func isOwnQueue(_ uri: String?, coordinator: String) -> Bool {
    uri?.hasPrefix("\(queuePrefix)\(coordinator)") ?? false
  }

  public static func followURI(coordinator: String) -> String { "\(followerPrefix)\(coordinator)" }

  /// A Sonos playlist (`SQ:12`) as one enqueueable container: `file:///jffs/settings/savedqueues.rsq#12`.
  /// Nil for anything that isn't `SQ:<number>`.
  public static func savedQueueURI(objectID: String) -> String? {
    guard objectID.hasPrefix("SQ:"), let number = Int(objectID.dropFirst(3)) else { return nil }
    return "file:///jffs/settings/savedqueues.rsq#\(number)"
  }

  /// A music-library container (`A:ALBUM/…`, `A:GENRE/…`, …) as one enqueueable container, the
  /// way Sonos itself gives it in `res`: `x-rincon-playlist:<device>#<object id>`.
  public static func libraryContainerURI(deviceID: String, objectID: String) -> String {
    "x-rincon-playlist:\(deviceID)#\(objectID)"
  }

  /// The `sn=` of a URI's query for a service id, e.g. `…?sid=204&flags=8232&sn=2` → 2.
  public static func accountSerial(in uri: String, serviceID: Int) -> Int? {
    guard let query = uri.split(separator: "?", maxSplits: 1).dropFirst().first else { return nil }
    var sid: Int?
    var sn: Int?
    for pair in query.replacingOccurrences(of: "&amp;", with: "&").split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1)
      guard parts.count == 2 else { continue }
      if parts[0] == "sid" { sid = Int(parts[1]) }
      if parts[0] == "sn" { sn = Int(parts[1]) }
    }
    return sid == serviceID ? sn : nil
  }

  /// Encodes a URI for a `…URI` SOAP argument, matching @svrooij/sonos (and the server's
  /// `encodeTrackUri`): XML-escaped, with colons after the scheme percent-encoded, because a
  /// service id like `librarytrack:a.123` is one opaque token to Sonos.
  static func encodeForSOAP(_ uri: String) -> String {
    if uri.hasPrefix("http") {
      return XMLEntities.encode(
        uri.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed.union(["#", "%"]))
          ?? uri)
    }
    if uri.hasPrefix("x-sonos-hta") || uri.hasPrefix("x-rincon-mp3radio") {
      return XMLEntities.encode(uri)
    }
    if uri.hasPrefix("x-rincon-playlist:"), let slash = uri.firstIndex(of: "/") {
      return String(uri[..<slash])
        + XMLEntities.encode(String(uri[slash...]))
        .replacingOccurrences(of: ":", with: "%3a")
        .replacingOccurrences(of: " ", with: "%20")
    }
    guard let colon = uri.firstIndex(of: ":") else { return XMLEntities.encode(uri) }
    let afterScheme = uri.index(after: colon)
    return String(uri[..<afterScheme])
      + XMLEntities.encode(String(uri[afterScheme...])).replacingOccurrences(of: ":", with: "%3a")
  }
}
