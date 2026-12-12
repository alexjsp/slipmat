import Foundation
import Network

/// Finds Slipmat servers advertising `_slipmat._tcp` (TXT `version`, `auth=required|none`) and
/// resolves each to an `http://host:port` base URL.
///
/// The app needs `_slipmat._tcp` in `NSBonjourServices` and an `NSLocalNetworkUsageDescription`.
@MainActor
final class ServerBrowser {
  static let serviceType = "_slipmat._tcp"

  private var browser: NWBrowser?
  private var found: [String: ServerEndpoint] = [:]
  private var resolving: [String: NWConnection] = [:]
  /// What Bonjour currently lists, by service name, so a service can be resolved again.
  private var services: [String: (endpoint: NWEndpoint, authRequired: Bool?)] = [:]
  /// Names to resolve again when they next appear (asked for before the browser saw them).
  private var pendingReresolve: Set<String> = []
  private let onChange: @MainActor ([ServerEndpoint]) -> Void

  init(onChange: @escaping @MainActor ([ServerEndpoint]) -> Void) {
    self.onChange = onChange
  }

  func start() {
    guard browser == nil else { return }
    let browser = NWBrowser(
      for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: .tcp)
    browser.browseResultsChangedHandler = { [weak self] results, _ in
      Task { @MainActor in self?.update(results) }
    }
    browser.start(queue: .main)
    self.browser = browser
  }

  func stop() {
    browser?.cancel()
    browser = nil
    for connection in resolving.values { connection.cancel() }
    resolving.removeAll()
    services.removeAll()
    pendingReresolve.removeAll()
  }

  /// Look up where `name` is now, even if it was resolved before: a server that got a new
  /// address keeps its service name, and Bonjour doesn't announce the move.
  func reresolve(_ name: String) {
    guard let service = services[name] else {
      pendingReresolve.insert(name)
      return
    }
    guard resolving[name] == nil else { return }
    resolve(name: name, endpoint: service.endpoint, authRequired: service.authRequired)
  }

  private func update(_ results: Set<NWBrowser.Result>) {
    var names = Set<String>()
    for result in results {
      guard case .service(let name, _, _, _) = result.endpoint else { continue }
      names.insert(name)
      var authRequired: Bool?
      if case .bonjour(let txt) = result.metadata, let auth = txt["auth"] {
        authRequired = auth == "required"
      }
      services[name] = (result.endpoint, authRequired)
      let wanted = found[name] == nil || pendingReresolve.remove(name) != nil
      if wanted && resolving[name] == nil {
        resolve(name: name, endpoint: result.endpoint, authRequired: authRequired)
      }
    }
    for name in services.keys where !names.contains(name) { services[name] = nil }
    let gone = found.keys.filter { !names.contains($0) }
    for name in gone { found[name] = nil }
    if !gone.isEmpty { publish() }
  }

  /// Bonjour gives a service name, not an address. Connecting is the supported way to resolve
  /// it; the connection is dropped as soon as it knows where it went.
  private func resolve(name: String, endpoint: NWEndpoint, authRequired: Bool?) {
    let parameters = NWParameters.tcp
    if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
      ip.version = .v4
    }
    let connection = NWConnection(to: endpoint, using: parameters)
    resolving[name] = connection
    connection.stateUpdateHandler = { [weak self] state in
      switch state {
      case .ready:
        let remote = connection.currentPath?.remoteEndpoint
        connection.cancel()
        Task { @MainActor in self?.resolved(name: name, remote: remote, authRequired: authRequired) }
      case .failed, .cancelled:
        Task { @MainActor in self?.resolving[name] = nil }
      default: break
      }
    }
    connection.start(queue: .main)
  }

  private func resolved(name: String, remote: NWEndpoint?, authRequired: Bool?) {
    resolving[name] = nil
    guard case .hostPort(let host, let port) = remote else { return }
    var hostString: String
    switch host {
    case .ipv4(let address): hostString = "\(address)"
    case .ipv6(let address): hostString = "[\(address)]"
    case .name(let value, _): hostString = value
    @unknown default: return
    }
    // Drop an interface scope such as "%en0".
    if let percent = hostString.firstIndex(of: "%") { hostString = String(hostString[..<percent]) }
    guard let url = URL(string: "http://\(hostString):\(port.rawValue)") else { return }
    found[name] = ServerEndpoint(name: name, baseURL: url, authRequired: authRequired, serviceName: name)
    publish()
  }

  private func publish() {
    onChange(found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
  }
}
