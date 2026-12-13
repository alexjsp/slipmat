import Foundation
import Network
import Synchronization

/// Parsing for UPnP GENA `NOTIFY` bodies.
enum GENA {
  /// `<e:propertyset><e:property><Name>value</Name></e:property>…` → `[Name: value]`, each value
  /// entity-decoded once (so `LastChange` comes back as an XML document).
  static func properties(_ body: Data) -> [String: String] {
    guard let tree = XMLTree.parse(body) else { return [:] }
    var values: [String: String] = [:]
    for property in tree.all("property") {
      for child in property.children { values[child.name] = child.text }
    }
    return values
  }

  /// A `LastChange` document → `[Variable: val]` for instance 0. Channelled variables
  /// (`Volume`, `Mute`) only keep the `Master` channel.
  static func lastChange(_ xml: String) -> [String: String] {
    guard let tree = XMLTree.parse(xml) else { return [:] }
    let instance = tree.all("InstanceID").first { $0.attributes["val"] == "0" } ?? tree.first("InstanceID")
    guard let instance else { return [:] }
    var values: [String: String] = [:]
    for child in instance.children {
      if let channel = child.attributes["channel"], channel != "Master" { continue }
      if let value = child.attributes["val"] { values[child.name] = value }
    }
    return values
  }
}

/// A `NOTIFY` a speaker sent us. The path is the one we subscribed with: `/<uuid>/<service>`.
struct EventNotification: Sendable {
  var path: String
  var sid: String?
  var body: Data

  var target: (deviceID: String, service: SonosService)? {
    let parts = path.split(separator: "/")
    guard parts.count >= 2, let service = SonosService(rawValue: String(parts[parts.count - 1]))
    else { return nil }
    return (String(parts[parts.count - 2]), service)
  }
}

/// A tiny HTTP/1.1 server for GENA callbacks. Answers every request `200 OK` and hands
/// `NOTIFY`s to the handler.
final class EventServer: Sendable {
  private let listener: NWListener
  private let queue = DispatchQueue(label: "SonosKit.EventServer")
  private let handler: @Sendable (EventNotification) -> Void

  init(handler: @escaping @Sendable (EventNotification) -> Void) throws {
    let parameters = NWParameters.tcp
    parameters.allowLocalEndpointReuse = true
    listener = try NWListener(using: parameters, on: .any)
    self.handler = handler
  }

  /// Starts listening and returns the port.
  func start() async throws -> UInt16 {
    let resumed = Mutex(false)
    return try await withCheckedThrowingContinuation { continuation in
      listener.stateUpdateHandler = { [listener] state in
        switch state {
        case .ready:
          guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
          continuation.resume(returning: listener.port?.rawValue ?? 0)
        case .failed(let error):
          guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
          continuation.resume(throwing: error)
        case .cancelled:
          guard resumed.withLock({ let was = $0; $0 = true; return !was }) else { return }
          continuation.resume(throwing: CancellationError())
        default: break
        }
      }
      listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
      listener.start(queue: queue)
    }
  }

  func stop() { listener.cancel() }

  private func accept(_ connection: NWConnection) {
    connection.start(queue: queue)
    receive(connection, buffer: Data())
  }

  private func receive(_ connection: NWConnection, buffer: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
      [weak self] content, _, isComplete, error in
      guard let self else { return }
      var buffer = buffer
      if let content { buffer.append(content) }
      if let request = Self.parseRequest(buffer) {
        self.respond(connection)
        if request.method == "NOTIFY" {
          self.handler(EventNotification(path: request.path, sid: request.headers["sid"], body: request.body))
        }
      } else if isComplete || error != nil || buffer.count > 4 * 1024 * 1024 {
        connection.cancel()
      } else {
        self.receive(connection, buffer: buffer)
      }
    }
  }

  private func respond(_ connection: NWConnection) {
    let response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    connection.send(
      content: Data(response.utf8),
      completion: .contentProcessed { _ in connection.cancel() })
  }

  /// A complete request, or nil if more bytes are needed.
  static func parseRequest(_ data: Data) -> (method: String, path: String, headers: [String: String], body: Data)? {
    guard let separator = data.firstRange(of: Data("\r\n\r\n".utf8)) else { return nil }
    guard let head = String(data: data[data.startIndex..<separator.lowerBound], encoding: .utf8) else {
      return nil
    }
    let lines = head.components(separatedBy: "\r\n")
    let requestLine = lines[0].split(separator: " ")
    guard requestLine.count >= 2 else { return nil }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[line[..<colon].lowercased()] =
        line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    let body = data[separator.upperBound...]
    let length = headers["content-length"].flatMap(Int.init) ?? 0
    guard body.count >= length else { return nil }
    return (String(requestLine[0]), String(requestLine[1]), headers, Data(body.prefix(length)))
  }
}

/// SUBSCRIBE / renew / UNSUBSCRIBE over URLSession.
struct GENAClient: Sendable {
  static let requestedTimeout = 1800

  let session: URLSession

  struct Subscription: Sendable, Hashable {
    var sid: String
    var expires: Date
  }

  func subscribe(_ baseURL: URL, _ service: SonosService, callback: URL) async throws -> Subscription {
    var request = URLRequest(url: baseURL.appending(path: service.eventPath))
    request.httpMethod = "SUBSCRIBE"
    request.timeoutInterval = SOAPClient.defaultTimeout
    request.setValue("<\(callback.absoluteString)>", forHTTPHeaderField: "CALLBACK")
    request.setValue("upnp:event", forHTTPHeaderField: "NT")
    request.setValue("Second-\(Self.requestedTimeout)", forHTTPHeaderField: "TIMEOUT")
    return try await send(request, action: "SUBSCRIBE \(service.rawValue)")
  }

  func renew(_ baseURL: URL, _ service: SonosService, sid: String) async throws -> Subscription {
    var request = URLRequest(url: baseURL.appending(path: service.eventPath))
    request.httpMethod = "SUBSCRIBE"
    request.timeoutInterval = SOAPClient.defaultTimeout
    request.setValue(sid, forHTTPHeaderField: "SID")
    request.setValue("Second-\(Self.requestedTimeout)", forHTTPHeaderField: "TIMEOUT")
    return try await send(request, action: "RENEW \(service.rawValue)")
  }

  func unsubscribe(_ baseURL: URL, _ service: SonosService, sid: String) async {
    var request = URLRequest(url: baseURL.appending(path: service.eventPath))
    request.httpMethod = "UNSUBSCRIBE"
    request.timeoutInterval = 2
    request.setValue(sid, forHTTPHeaderField: "SID")
    _ = try? await session.data(for: request)
  }

  private func send(_ request: URLRequest, action: String) async throws -> Subscription {
    let response: URLResponse
    do {
      (_, response) = try await session.data(for: request)
    } catch {
      throw SonosError.unreachable(request.url?.host() ?? "speaker")
    }
    guard let http = response as? HTTPURLResponse else { throw SonosError.invalidResponse(action) }
    guard http.statusCode == 200 else { throw SonosError.http(status: http.statusCode, action: action) }
    guard let sid = http.value(forHTTPHeaderField: "SID") else {
      throw SonosError.invalidResponse(action)
    }
    let seconds = http.value(forHTTPHeaderField: "TIMEOUT")
      .flatMap { Int($0.replacingOccurrences(of: "Second-", with: "")) } ?? Self.requestedTimeout
    return Subscription(sid: sid, expires: Date().addingTimeInterval(TimeInterval(seconds)))
  }
}

enum LocalAddress {
  /// The IPv4 address this device uses to reach `host`, found by "connecting" a UDP socket
  /// (which sends nothing) and reading its local end.
  static func toward(_ host: String) -> String? {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var remote = sockaddr_in()
    remote.sin_family = sa_family_t(AF_INET)
    remote.sin_port = in_port_t(1400).bigEndian
    guard inet_pton(AF_INET, host, &remote.sin_addr) == 1 else { return nil }
    let connected = withUnsafePointer(to: &remote) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard connected == 0 else { return nil }
    var local = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &local) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    guard named == 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    guard inet_ntop(AF_INET, &local.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
      return nil
    }
    return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }
}
