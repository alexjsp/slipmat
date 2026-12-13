import Foundation

@testable import SlipmatCore

/// An in-memory Slipmat server implementing the sync contract in docs/IOS.md (and
/// `packages/server/src/routes/sync.ts`): a change counter, strictly-newer-wins pushes, deletes
/// that win ties, tombstones, and bearer auth.
final class FakeSyncServer: HTTPTransport, @unchecked Sendable {
  struct Row {
    var preset: Preset
    var seq: Int
  }

  private let lock = NSLock()
  private var seq = 0
  private var rows: [String: Row] = [:]
  private var tombstones: [String: (deletedAt: Date, seq: Int)] = [:]
  private var blocklist: (rules: [BlockRule], updatedAt: Date?, seq: Int) = ([], nil, 0)
  private var tokens: Set<String> = []
  private(set) var requests: [String] = []
  /// Every request's full URL, in order.
  private(set) var requestURLs: [URL] = []
  private var holds: [(prefix: String, hold: Hold)] = []
  var password: String?

  static let baseURL = URL(string: "http://slipmat.test:5544")!

  // MARK: Server-side edits (as if made in the web UI)

  func edit(_ preset: Preset) {
    lock.withLock {
      seq += 1
      rows[preset.id] = Row(preset: preset, seq: seq)
      tombstones[preset.id] = nil
    }
  }

  func delete(id: String, at date: Date) {
    lock.withLock {
      seq += 1
      rows[id] = nil
      tombstones[id] = (date, seq)
    }
  }

  func setBlocklist(_ rules: [BlockRule], at date: Date) {
    lock.withLock {
      seq += 1
      blocklist = (rules, date, seq)
    }
  }

  func preset(_ id: String) -> Preset? { lock.withLock { rows[id]?.preset } }
  var presetIDs: Set<String> { lock.withLock { Set(rows.keys) } }
  var blocklistRules: [BlockRule] { lock.withLock { blocklist.rules } }
  func issueToken(_ token: String) { lock.withLock { _ = tokens.insert(token) } }
  func revokeAll() { lock.withLock { tokens.removeAll() } }

  // MARK: HTTPTransport

  /// The next request starting with `prefix` (`"PUT /api/sync/presets/"`) waits until the hold
  /// is released.
  func hold(_ prefix: String) -> Hold {
    let hold = Hold()
    lock.withLock { holds.append((prefix, hold)) }
    return hold
  }

  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let line = "\(request.httpMethod ?? "GET") \(request.url!.path)"
    let held: Hold? = lock.withLock {
      guard let index = holds.firstIndex(where: { line.hasPrefix($0.prefix) }) else { return nil }
      return holds.remove(at: index).hold
    }
    if let held { await held.wait() }
    return lock.withLock { handle(request) }
  }

  private func handle(_ request: URLRequest) -> (Data, HTTPURLResponse) {
    let url = request.url!
    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
    let path = components.path
    let method = request.httpMethod ?? "GET"
    let query = Dictionary(
      (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
    requests.append("\(method) \(path)")
    requestURLs.append(url)

    switch (method, path) {
    case ("GET", "/api/health"): return json(["status": "ok", "version": "test"])
    case ("GET", "/api/auth/status"): return json(["required": password != nil])
    case ("POST", "/api/devices/pair"):
      let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
      if let password, body["password"] as? String != password {
        return json(["error": "unauthorized", "message": "Incorrect password"], status: 401)
      }
      let token = UUID().uuidString
      tokens.insert(token)
      return json(["deviceId": "device-1", "token": token])
    default: break
    }

    guard let auth = request.value(forHTTPHeaderField: "Authorization"),
      tokens.contains(String(auth.dropFirst("Bearer ".count)))
    else { return json(["error": "unauthorized", "message": "Sign in required"], status: 401) }

    if method == "GET", path == "/api/sync" {
      let since = query["since"].flatMap(Int.init).flatMap { $0 <= seq ? $0 : nil }
      let after = since ?? 0
      let full = since == nil
      let changed = rows.values.filter { $0.seq > after }.map(\.preset)
      let deleted = tombstones.filter { $0.value.seq > after }.map {
        ["id": $0.key, "deletedAt": $0.value.deletedAt.slipmatISOString]
      }
      let blocklistChanged = full ? blocklist.updatedAt != nil : blocklist.seq > after
      return json([
        "cursor": String(seq),
        "presets": changed.map(encode),
        "deletedPresetIds": deleted,
        "blocklist": blocklistChanged ? blocklistJSON() : NSNull(),
        "full": full,
      ])
    }

    if path.hasPrefix("/api/sync/presets/") {
      let id = String(path.dropFirst("/api/sync/presets/".count))
      if method == "PUT" {
        let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
        let incoming = Date(slipmatISOString: body["updatedAt"] as! String)!
        let applied: Bool
        if let existing = rows[id] {
          applied = incoming > existing.preset.updatedAt
        } else if let tombstone = tombstones[id] {
          applied = incoming > tombstone.deletedAt
        } else {
          applied = true
        }
        if applied {
          var full = body
          full["id"] = id
          full["createdAt"] = (rows[id]?.preset.createdAt ?? incoming).slipmatISOString
          // Server-only field kept from the stored row.
          if let existing = rows[id] { full["homekitEnabled"] = existing.preset.homekitEnabled }
          let data = try! JSONSerialization.data(withJSONObject: full)
          var preset = try! JSONDecoder.slipmat.decode(Preset.self, from: data)
          // The server doesn't promise zone order.
          preset.zones.reverse()
          seq += 1
          rows[id] = Row(preset: preset, seq: seq)
          tombstones[id] = nil
        }
        return json([
          "applied": applied, "preset": rows[id].map { encode($0.preset) } ?? NSNull(),
          "cursor": String(seq),
        ])
      }
      if method == "DELETE" {
        let at = Date(slipmatISOString: query["deletedAt"]!)!
        if let existing = rows[id], at < existing.preset.updatedAt {
          return json(["applied": false, "cursor": String(seq)])
        }
        seq += 1
        rows[id] = nil
        tombstones[id] = (at, seq)
        return json(["applied": true, "cursor": String(seq)])
      }
    }

    if method == "PUT", path == "/api/sync/blocklist" {
      let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
      let incoming = Date(slipmatISOString: body["updatedAt"] as! String)!
      let applied = blocklist.updatedAt.map { incoming > $0 } ?? true
      if applied {
        let rules = try! JSONDecoder.slipmat.decode(
          [BlockRule].self, from: JSONSerialization.data(withJSONObject: body["rules"]!))
        seq += 1
        blocklist = (rules, incoming, seq)
      }
      return json(["applied": applied, "blocklist": blocklistJSON(), "cursor": String(seq)])
    }

    if method == "POST", path.hasPrefix("/api/presets/"), path.hasSuffix("/activate") {
      return json(["activationId": "a1", "noop": false, "warnings": [String]()])
    }
    if method == "DELETE", path.hasPrefix("/api/devices/") { return (Data(), response(204)) }

    return json(["error": "not_found"], status: 404)
  }

  private func blocklistJSON() -> [String: Any] {
    [
      "rules": try! JSONSerialization.jsonObject(with: JSONEncoder.slipmat.encode(blocklist.rules)),
      "updatedAt": (blocklist.updatedAt ?? Date(timeIntervalSince1970: 0)).slipmatISOString,
    ]
  }

  private func encode(_ preset: Preset) -> Any {
    var object =
      try! JSONSerialization.jsonObject(with: JSONEncoder.slipmat.encode(preset)) as! [String: Any]
    object["webhookToken"] = "secret"
    return object
  }

  private func json(_ object: Any, status: Int = 200) -> (Data, HTTPURLResponse) {
    (try! JSONSerialization.data(withJSONObject: object), response(status))
  }

  private func response(_ status: Int) -> HTTPURLResponse {
    HTTPURLResponse(url: Self.baseURL, statusCode: status, httpVersion: nil, headerFields: nil)!
  }
}

/// A request parked by `FakeSyncServer.hold(_:)`.
final class Hold: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Void, Never>?
  private var released = false
  private var reached = false

  var isReached: Bool { lock.withLock { reached } }

  func wait() async {
    await withCheckedContinuation { continuation in
      let resumeNow = lock.withLock {
        reached = true
        if released { return true }
        self.continuation = continuation
        return false
      }
      if resumeNow { continuation.resume() }
    }
  }

  func release() {
    let continuation = lock.withLock {
      released = true
      defer { self.continuation = nil }
      return self.continuation
    }
    continuation?.resume()
  }
}

/// Server events, pushed by the test.
final class ScriptedEvents: EventSource, @unchecked Sendable {
  private let lock = NSLock()
  private var continuations: [AsyncThrowingStream<String, any Error>.Continuation] = []
  private var refusing = false
  private var requests: [URLRequest] = []

  /// While set, connections fail before the server's first frame, as a WebSocket handshake
  /// refused with a 401 (or to an unreachable host) does.
  func refuseConnections(_ refuse: Bool) { lock.withLock { refusing = refuse } }

  func events(_ request: URLRequest) -> AsyncThrowingStream<String, any Error> {
    let (stream, continuation) = AsyncThrowingStream<String, any Error>.makeStream()
    let refused = lock.withLock {
      requests.append(request)
      continuations.append(continuation)
      return refusing
    }
    if refused {
      continuation.finish(throwing: URLError(.badServerResponse))
    } else {
      continuation.yield(#"{"type":"snapshot"}"#)
    }
    return stream
  }

  func send(_ text: String) {
    for continuation in lock.withLock({ continuations }) { continuation.yield(text) }
  }

  var connections: Int { lock.withLock { continuations.count } }
  var lastRequest: URLRequest? { lock.withLock { requests.last } }

  /// Ends every open connection, as the server closing the socket does.
  func close() {
    for continuation in lock.withLock({ continuations }) { continuation.finish() }
  }
}
