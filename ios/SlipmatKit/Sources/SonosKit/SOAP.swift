import Foundation

/// The UPnP services SonosKit talks to, with their control and event paths on port 1400.
public enum SonosService: String, Sendable, CaseIterable {
  case avTransport = "AVTransport"
  case renderingControl = "RenderingControl"
  case groupRenderingControl = "GroupRenderingControl"
  case zoneGroupTopology = "ZoneGroupTopology"
  case contentDirectory = "ContentDirectory"
  case musicServices = "MusicServices"

  var basePath: String {
    switch self {
    case .avTransport: "/MediaRenderer/AVTransport"
    case .renderingControl: "/MediaRenderer/RenderingControl"
    case .groupRenderingControl: "/MediaRenderer/GroupRenderingControl"
    case .zoneGroupTopology: "/ZoneGroupTopology"
    case .contentDirectory: "/MediaServer/ContentDirectory"
    case .musicServices: "/MusicServices"
    }
  }

  var controlPath: String { basePath + "/Control" }
  var eventPath: String { basePath + "/Event" }
  var urn: String { "urn:schemas-upnp-org:service:\(rawValue):1" }
}

/// One SOAP argument. URI arguments are encoded the way Sonos expects (see
/// `SonosURIs.encodeForSOAP`); everything else is XML-escaped exactly once.
struct SOAPArgument: Sendable {
  var name: String
  var value: String
  var isURI = false

  init(_ name: String, _ value: String, isURI: Bool = false) {
    self.name = name
    self.value = value
    self.isURI = isURI
  }

  init(_ name: String, _ value: Int) { self.init(name, String(value)) }
  init(_ name: String, _ value: Bool) { self.init(name, value ? "1" : "0") }

  var encoded: String {
    let body = isURI ? SonosURIs.encodeForSOAP(value) : XMLEntities.encode(value)
    return "<\(name)>\(body)</\(name)>"
  }
}

/// Sends SOAP actions to speakers over URLSession.
struct SOAPClient: Sendable {
  /// Most actions answer in milliseconds; a speaker that has gone away should fail fast.
  static let defaultTimeout: TimeInterval = 3
  /// `AddURIToQueue` of a container makes Sonos expand it before answering.
  static let containerTimeout: TimeInterval = 300

  let session: URLSession

  init(session: URLSession = SOAPClient.makeSession()) {
    self.session = session
  }

  static func makeSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = defaultTimeout
    configuration.timeoutIntervalForResource = containerTimeout + 10
    configuration.httpMaximumConnectionsPerHost = 4
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.waitsForConnectivity = false
    return URLSession(configuration: configuration)
  }

  static func envelope(service: SonosService, action: String, arguments: [SOAPArgument]) -> String {
    #"<?xml version="1.0" encoding="utf-8"?>"#
      + #"<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/""#
      + #" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body>"#
      + #"<u:\#(action) xmlns:u="\#(service.urn)">"#
      + arguments.map(\.encoded).joined()
      + "</u:\(action)></s:Body></s:Envelope>"
  }

  /// Sends an action and returns the response's output arguments, entity-decoded once.
  @discardableResult
  func call(
    _ baseURL: URL, _ service: SonosService, _ action: String, _ arguments: [SOAPArgument] = [],
    timeout: TimeInterval = SOAPClient.defaultTimeout
  ) async throws -> [String: String] {
    var request = URLRequest(url: baseURL.appending(path: service.controlPath))
    request.httpMethod = "POST"
    request.timeoutInterval = timeout
    request.setValue(#"text/xml; charset="utf-8""#, forHTTPHeaderField: "Content-Type")
    request.setValue("\"\(service.urn)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
    request.httpBody = Data(Self.envelope(service: service, action: action, arguments: arguments).utf8)

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch {
      throw SonosError.unreachable(baseURL.host() ?? baseURL.absoluteString)
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    return try Self.parseResponse(data, status: status, action: action)
  }

  /// Output arguments of a successful response, or the UPnP fault as `SonosError`.
  static func parseResponse(_ data: Data, status: Int, action: String) throws -> [String: String] {
    if status != 200 {
      if let code = faultCode(data) { throw SonosError.upnp(code: code, action: action) }
      throw SonosError.http(status: status, action: action)
    }
    guard let tree = XMLTree.parse(data), let body = tree.first("Body"),
      let result = body.children.first
    else { throw SonosError.invalidResponse(action) }
    if result.name == "Fault" {
      throw SonosError.upnp(code: faultCode(data) ?? 0, action: action)
    }
    var values: [String: String] = [:]
    for child in result.children { values[child.name] = child.text }
    return values
  }

  static func faultCode(_ data: Data) -> Int? {
    guard let tree = XMLTree.parse(data), let code = tree.first("errorCode") else { return nil }
    return Int(code.text.trimmingCharacters(in: .whitespacesAndNewlines))
  }
}
