import Foundation

/// The party routes (`packages/server/src/routes/party.ts`). All of them are public: a guest sends
/// only its device id, and a paired app sends its token too, which makes it the host. Through the
/// guest port every party request also needs the invite token (`inviteToken`), which `send` adds
/// as a header; it's harmless on the main port, so it goes whenever it's known.
extension SlipmatAPI {
  func partyState() async throws -> PartyState { try await send("GET", "/api/party") }

  func partySearch(_ query: String) async throws -> [PartySearchResult] {
    let response: PartySearchResponse = try await send(
      "GET", "/api/party/search", query: [URLQueryItem(name: "q", value: query)])
    return response.results
  }

  func partyVote(trackID: String) async throws -> PartyState {
    struct Body: Encodable { var trackId: String }
    return try await send("POST", "/api/party/votes", body: Body(trackId: trackID))
  }

  func partyAdd(appleMusicID: String) async throws -> PartyState {
    struct Body: Encodable { var appleMusicId: String }
    return try await send("POST", "/api/party/tracks", body: Body(appleMusicId: appleMusicID))
  }

  func partyRemove(trackID: String) async throws -> PartyState {
    try await send("DELETE", "/api/party/tracks/\(escape(trackID))")
  }

  /// Host only. Turns what the group is already playing from its queue into a party, without
  /// stopping it. A member zone of the group is accepted as well as its coordinator.
  func partyStart(groupID: String, hideExplicit: Bool, shuffle: Bool) async throws -> PartyState {
    struct Body: Encodable {
      var groupId: String
      var hideExplicit: Bool
      var shuffle: Bool
    }
    return try await send(
      "POST", "/api/party/start",
      body: Body(groupId: groupID, hideExplicit: hideExplicit, shuffle: shuffle))
  }

  func partyEnd() async throws -> PartyState { try await send("POST", "/api/party/end") }

  /// Host only. A new invite token: old links stop working, guests already in carry on.
  func partyResetInvite() async throws -> PartyState { try await send("POST", "/api/party/invite") }

  /// Host only (needs the pairing token).
  func publicAccess() async throws -> PublicAccess { try await send("GET", "/api/public-access") }

  /// The WebSocket for `/api/party/events`. The device and invite go in the query as well as the
  /// headers, as browsers can't set headers on a WebSocket and the server reads either (and a
  /// proxy in front of the guest port might not pass custom headers on an upgrade).
  func partyEventsRequest() -> URLRequest {
    var components = URLComponents(url: url("/api/party/events"), resolvingAgainstBaseURL: false)!
    components.scheme = components.scheme == "https" ? "wss" : "ws"
    var query: [URLQueryItem] = []
    if let deviceID { query.append(URLQueryItem(name: "device", value: deviceID)) }
    if let inviteToken { query.append(URLQueryItem(name: "invite", value: inviteToken)) }
    if !query.isEmpty { components.queryItems = query }
    var request = URLRequest(url: components.url!)
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let deviceID { request.setValue(deviceID, forHTTPHeaderField: Self.deviceHeader) }
    if let inviteToken { request.setValue(inviteToken, forHTTPHeaderField: Self.inviteHeader) }
    return request
  }
}

/// The random id a device sends on party requests, so the server can count its votes. Made once
/// and kept; it isn't an account and says nothing about the device.
public enum PartyDeviceID {
  static let key = "slipmat.party.deviceID"

  public static func current(in defaults: UserDefaults) -> String {
    if let saved = defaults.string(forKey: key), isValid(saved) { return saved }
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    defaults.set(id, forKey: key)
    return id
  }

  /// The server's rule: 8–64 of `[A-Za-z0-9_-]`.
  static func isValid(_ id: String) -> Bool {
    (8...64).contains(id.count)
      && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
  }
}
