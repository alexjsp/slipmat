import Foundation

/// The one thing the sync code needs from the network, so it can run against an in-memory server
/// in tests. `URLSession` conforms.
public protocol HTTPTransport: Sendable {
  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

extension URLSession: HTTPTransport {
  public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (data, response) = try await data(for: request)
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    return (data, http)
  }
}

public enum SlipmatAPIError: Error, Sendable, Equatable, LocalizedError {
  /// The token was revoked, or the password was wrong.
  case unauthorized(String?)
  case http(status: Int, message: String?)
  case invalidResponse(String)
  /// The address answered, but not as a Slipmat server.
  case notASlipmatServer

  public var errorDescription: String? {
    switch self {
    case .unauthorized(let message): message ?? "The server didn't accept this device."
    case .http(let status, let message): message ?? "The server returned HTTP \(status)."
    case .invalidResponse(let what): "The server sent something unexpected (\(what))."
    case .notASlipmatServer: "That address isn't a Slipmat server."
    }
  }
}

// MARK: - Wire types (docs/IOS.md, packages/shared/src/sync.ts)

struct SyncResponse: Decodable {
  var cursor: String
  var presets: [Preset]
  var deletedPresetIds: [SyncTombstone]
  var blocklist: SyncBlocklist?
  var full: Bool
}

struct SyncTombstone: Codable {
  var id: String
  var deletedAt: Date
}

struct SyncBlocklist: Codable {
  var rules: [BlockRule]
  var updatedAt: Date
}

struct PresetPushResponse: Decodable {
  var applied: Bool
  var preset: Preset?
  var cursor: String
}

struct DeleteResponse: Decodable {
  var applied: Bool
  var cursor: String
}

struct BlocklistPushResponse: Decodable {
  var applied: Bool
  var blocklist: SyncBlocklist
  var cursor: String
}

struct PairResponse: Decodable {
  var deviceId: String
  var token: String
}

struct HealthResponse: Decodable {
  var status: String
  var version: String?
}

struct AuthStatusResponse: Decodable {
  var required: Bool
}

/// `PresetInput` + `rules` + `position` + `updatedAt`, the body of `PUT /api/sync/presets/:id`.
struct PresetPushBody: Encodable {
  var preset: Preset

  enum CodingKeys: String, CodingKey {
    case name, icon, color, zones, sources, rules, shuffle, repeatAll, dedupe, pauseOthers,
      crossfade, shrink, homekitEnabled, partyMode, partyHideExplicit, position, updatedAt
  }

  func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(preset.name, forKey: .name)
    // Explicit nulls: absent would mean "default", which is the same, but null is unambiguous.
    try c.encode(preset.icon, forKey: .icon)
    try c.encode(preset.color, forKey: .color)
    try c.encode(preset.zones, forKey: .zones)
    try c.encode(preset.sources, forKey: .sources)
    try c.encode(preset.rules, forKey: .rules)
    try c.encode(preset.shuffle, forKey: .shuffle)
    try c.encode(preset.repeatAll, forKey: .repeatAll)
    try c.encode(preset.dedupe, forKey: .dedupe)
    try c.encode(preset.pauseOthers, forKey: .pauseOthers)
    try c.encode(preset.crossfade, forKey: .crossfade)
    try c.encode(preset.shrink, forKey: .shrink)
    try c.encode(preset.homekitEnabled, forKey: .homekitEnabled)
    // The server only changes these when a push includes them, so always send them.
    try c.encode(preset.partyMode, forKey: .partyMode)
    try c.encode(preset.partyHideExplicit, forKey: .partyHideExplicit)
    try c.encode(preset.position, forKey: .position)
    try c.encode(preset.updatedAt, forKey: .updatedAt)
  }
}

private struct ErrorBody: Decodable {
  var error: String?
  var message: String?
}

// MARK: - Client

/// Typed calls to a Slipmat server. Stateless; build one per request batch.
struct SlipmatAPI: Sendable {
  var baseURL: URL
  var token: String?
  var transport: any HTTPTransport
  /// Party requests identify the device with this (`x-slipmat-device`), paired or not.
  var deviceID: String? = nil
  /// The party's invite token (`x-slipmat-invite`), which the guest port needs on party requests.
  var inviteToken: String? = nil

  func health() async throws -> HealthResponse { try await get("/api/health") }
  func authStatus() async throws -> AuthStatusResponse { try await get("/api/auth/status") }

  func pair(name: String, password: String?) async throws -> PairResponse {
    struct Body: Encodable {
      var name: String
      var password: String?
    }
    return try await send("POST", "/api/devices/pair", body: Body(name: name, password: password))
  }

  func unpair(deviceID: String) async throws {
    let _: Empty? = try await send("DELETE", "/api/devices/\(escape(deviceID))", allowEmpty: true)
  }

  func sync(since cursor: String?) async throws -> SyncResponse {
    var query: [URLQueryItem] = []
    if let cursor { query.append(URLQueryItem(name: "since", value: cursor)) }
    return try await send("GET", "/api/sync", query: query)
  }

  func push(_ preset: Preset) async throws -> PresetPushResponse {
    try await send("PUT", "/api/sync/presets/\(escape(preset.id))", body: PresetPushBody(preset: preset))
  }

  func pushDeletion(id: String, deletedAt: Date) async throws -> DeleteResponse {
    try await send(
      "DELETE", "/api/sync/presets/\(escape(id))",
      query: [URLQueryItem(name: "deletedAt", value: deletedAt.slipmatISOString)])
  }

  func pushBlocklist(rules: [BlockRule], updatedAt: Date) async throws -> BlocklistPushResponse {
    try await send("PUT", "/api/sync/blocklist", body: SyncBlocklist(rules: rules, updatedAt: updatedAt))
  }

  func activate(presetID: String) async throws {
    let _: Empty? = try await send(
      "POST", "/api/presets/\(escape(presetID))/activate", allowEmpty: true)
  }

  func stop(presetID: String) async throws {
    let _: Empty? = try await send("POST", "/api/presets/\(escape(presetID))/stop", allowEmpty: true)
  }

  /// The WebSocket request for `/api/events`, with the bearer header.
  func eventsRequest() -> URLRequest {
    var components = URLComponents(url: url("/api/events"), resolvingAgainstBaseURL: false)!
    components.scheme = components.scheme == "https" ? "wss" : "ws"
    var request = URLRequest(url: components.url!)
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    return request
  }

  // MARK: Plumbing

  static let deviceHeader = "x-slipmat-device"
  static let inviteHeader = "x-slipmat-invite"

  struct Empty: Decodable {}

  func escape(_ segment: String) -> String {
    segment.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"]))
      ?? segment
  }

  func url(_ path: String) -> URL {
    baseURL.appending(path: String(path.dropFirst()))
  }

  private func get<T: Decodable>(_ path: String) async throws -> T {
    try await send("GET", path)
  }

  func send<T: Decodable>(
    _ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil
  ) async throws -> T {
    guard let value: T = try await send(method, path, query: query, body: body, allowEmpty: false)
    else { throw SlipmatAPIError.invalidResponse("empty body") }
    return value
  }

  private func send<T: Decodable>(
    _ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil,
    allowEmpty: Bool
  ) async throws -> T? {
    var components = URLComponents(url: url(path), resolvingAgainstBaseURL: false)!
    if !query.isEmpty { components.queryItems = query }
    var request = URLRequest(url: components.url!)
    request.httpMethod = method
    request.timeoutInterval = 20
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let deviceID { request.setValue(deviceID, forHTTPHeaderField: Self.deviceHeader) }
    if let inviteToken { request.setValue(inviteToken, forHTTPHeaderField: Self.inviteHeader) }
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONEncoder.slipmat.encode(body)
    }

    let (data, response) = try await transport.send(request)
    let errorMessage = { (try? JSONDecoder().decode(ErrorBody.self, from: data))?.message }
    switch response.statusCode {
    case 200..<300: break
    case 401: throw SlipmatAPIError.unauthorized(errorMessage())
    default: throw SlipmatAPIError.http(status: response.statusCode, message: errorMessage())
    }
    if data.isEmpty || response.statusCode == 204 {
      if allowEmpty { return nil }
      throw SlipmatAPIError.invalidResponse("empty body")
    }
    if allowEmpty, T.self == Empty.self { return nil }
    do {
      return try JSONDecoder.slipmat.decode(T.self, from: data)
    } catch {
      throw SlipmatAPIError.invalidResponse("\(method) \(path): \(error)")
    }
  }
}
