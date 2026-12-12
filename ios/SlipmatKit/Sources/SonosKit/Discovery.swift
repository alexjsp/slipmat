import Foundation
import Network

/// Where a speaker answers, cached between launches so the app can read the household without
/// waiting for Bonjour.
public struct SpeakerLocation: Codable, Sendable, Hashable {
  public var uuid: String
  /// `http://<ip>:1400`
  public var baseURL: URL
  public var householdID: String?

  public init(uuid: String, baseURL: URL, householdID: String? = nil) {
    self.uuid = uuid
    self.baseURL = baseURL
    self.householdID = householdID
  }

  /// A speaker typed in by hand: `10.0.0.5`, `10.0.0.5:1400` or a full URL.
  public init?(host: String) {
    let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
    let url =
      trimmed.contains("://")
      ? URL(string: trimmed) : URL(string: "http://\(trimmed.contains(":") ? trimmed : trimmed + ":1400")")
    guard let url, let host = url.host(), !host.isEmpty,
      let base = URL(string: "http://\(host):\(url.port ?? 1400)")
    else { return nil }
    self.init(uuid: "", baseURL: base)
  }
}

/// Finds speakers with Bonjour (`_sonos._tcp`). Its TXT record carries
/// `location=http://<ip>:1400/xml/device_description.xml`, `uuid` and `hhid`.
///
/// The app needs `NSBonjourServices` = `_sonos._tcp` and `NSLocalNetworkUsageDescription` in its
/// Info.plist; no multicast entitlement.
public enum SonosDiscovery {
  public static let serviceType = "_sonos._tcp"

  /// Every speaker as it is found. Runs until the stream's consumer stops iterating.
  public static func speakers() -> AsyncStream<SpeakerLocation> {
    AsyncStream { continuation in
      let browser = NWBrowser(
        for: .bonjourWithTXTRecord(type: serviceType, domain: "local."), using: .tcp)
      browser.browseResultsChangedHandler = { _, changes in
        for change in changes {
          guard case .added(let result) = change, let location = location(from: result) else {
            continue
          }
          continuation.yield(location)
        }
      }
      browser.stateUpdateHandler = { state in
        if case .failed = state { continuation.finish() }
      }
      continuation.onTermination = { _ in browser.cancel() }
      browser.start(queue: DispatchQueue(label: "SonosKit.Discovery"))
    }
  }

  static func location(from result: NWBrowser.Result) -> SpeakerLocation? {
    guard case .bonjour(let txt) = result.metadata else { return nil }
    return location(txt: txt.dictionary, serviceName: serviceName(result.endpoint))
  }

  /// Builds a location from TXT entries. The service name is `RINCON_…@Room`, a fallback uuid.
  static func location(txt: [String: String], serviceName: String?) -> SpeakerLocation? {
    guard let location = txt["location"], let base = SonosURL.base(fromLocation: location) else {
      return nil
    }
    let uuid = txt["uuid"] ?? serviceName?.split(separator: "@").first.map(String.init) ?? ""
    return SpeakerLocation(uuid: uuid, baseURL: base, householdID: txt["hhid"])
  }

  private static func serviceName(_ endpoint: NWEndpoint) -> String? {
    if case .service(let name, _, _, _) = endpoint { return name }
    return nil
  }
}
