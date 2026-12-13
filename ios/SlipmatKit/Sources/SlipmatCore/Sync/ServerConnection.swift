import Foundation
import Observation

/// A Slipmat server the app can pair with.
public struct ServerEndpoint: Codable, Sendable, Hashable, Identifiable {
  public var name: String
  public var baseURL: URL
  /// From the Bonjour TXT record or `/api/auth/status`; nil when not known yet.
  public var authRequired: Bool?
  /// The Bonjour service name (`_slipmat._tcp`) it was found under; nil for a typed address. A
  /// paired server that stops answering is looked up again by this, in case its address moved.
  public var serviceName: String?

  public var id: String { baseURL.absoluteString }

  public init(name: String, baseURL: URL, authRequired: Bool? = nil, serviceName: String? = nil) {
    self.name = name
    self.baseURL = baseURL
    self.authRequired = authRequired
    self.serviceName = serviceName
  }
}

/// Server-sent events, as raw text frames. A WebSocket in the app; scripted in tests.
protocol EventSource: Sendable {
  func events(_ request: URLRequest) -> AsyncThrowingStream<String, any Error>
}

struct WebSocketEventSource: EventSource {
  func events(_ request: URLRequest) -> AsyncThrowingStream<String, any Error> {
    AsyncThrowingStream { continuation in
      let task = URLSession.shared.webSocketTask(with: request)
      task.resume()
      let reader = Task {
        do {
          while !Task.isCancelled {
            switch try await task.receive() {
            case .string(let text): continuation.yield(text)
            case .data(let data): continuation.yield(String(decoding: data, as: UTF8.self))
            @unknown default: break
            }
          }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in
        reader.cancel()
        task.cancel(with: .goingAway, reason: nil)
      }
    }
  }
}

/// Pairing with, and syncing to, a Slipmat server.
///
/// While started it holds a WebSocket to `/api/events` and syncs when it connects, when the
/// server says `syncChanged`, and about a second after any local edit. Sync is two-way and newest
/// edit wins (see `SyncEngine` and docs/IOS.md). The token is kept in the Keychain.
@MainActor
@Observable
public final class ServerConnection {
  public enum Status: Equatable, Sendable {
    case unpaired
    case connecting
    case connected(lastSync: Date?)
    case offline(String)
    /// The token was revoked. Pair again.
    case unauthorized
  }

  public private(set) var discovered: [ServerEndpoint] = []
  public private(set) var pairedEndpoint: ServerEndpoint?
  public private(set) var status: Status = .unpaired

  public var isPaired: Bool { pairedEndpoint != nil && tokens.read() != nil }

  @ObservationIgnored private let store: PresetStore
  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let tokens: any TokenStore
  @ObservationIgnored private let transport: any HTTPTransport
  @ObservationIgnored private let eventSource: any EventSource
  @ObservationIgnored private let deviceName: String
  @ObservationIgnored private let debounce: Duration
  @ObservationIgnored private let reconnectDelays: [Duration]

  @ObservationIgnored private var browser: ServerBrowser?
  /// Settings is showing discovered servers.
  @ObservationIgnored private var discoveryRequested = false
  /// Browsing to find the paired server again after it stopped answering.
  @ObservationIgnored private var rediscovering = false
  @ObservationIgnored private var running = false
  @ObservationIgnored private var eventsTask: Task<Void, Never>?
  @ObservationIgnored private var debounceTask: Task<Void, Never>?
  /// The sync in flight. Calls that arrive during it set `syncAgain` and wait for the extra pass.
  @ObservationIgnored private var syncTask: Task<Void, Never>?
  @ObservationIgnored private var syncAgain = false
  @ObservationIgnored private var lastSync: Date?

  private static let endpointKey = "slipmat.server.endpoint"
  private static let deviceIDKey = "slipmat.server.deviceID"
  public static let defaultPort = 5544

  public convenience init(
    store: PresetStore, defaults: UserDefaults, keychainService: String,
    keychainAccessGroup: String?, deviceName: String
  ) {
    self.init(
      store: store, defaults: defaults,
      tokens: KeychainTokenStore(service: keychainService, accessGroup: keychainAccessGroup),
      transport: URLSession.shared, eventSource: WebSocketEventSource(), deviceName: deviceName)
  }

  init(
    store: PresetStore, defaults: UserDefaults, tokens: any TokenStore,
    transport: any HTTPTransport, eventSource: any EventSource, deviceName: String,
    debounce: Duration = .seconds(1),
    reconnectDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(15), .seconds(30)]
  ) {
    self.store = store
    self.defaults = defaults
    self.tokens = tokens
    self.transport = transport
    self.eventSource = eventSource
    self.deviceName = deviceName
    self.debounce = debounce
    self.reconnectDelays = reconnectDelays

    if let data = defaults.data(forKey: Self.endpointKey),
      let endpoint = try? JSONDecoder().decode(ServerEndpoint.self, from: data)
    {
      pairedEndpoint = endpoint
      // Cursors used to be keyed by the server's URL, which changes when its address does.
      if let key = cursorKey, key != endpoint.id, store.cursor(for: key) == nil,
        let old = store.cursor(for: endpoint.id)
      {
        store.setCursor(old, for: key)
        store.setCursor(nil, for: endpoint.id)
      }
    }
    status = isPaired ? .offline("Not connected yet") : .unpaired
    store.onLocalChange = { [weak self] in self?.localChange() }
  }

  // MARK: - Discovery

  public func startDiscovery() {
    discoveryRequested = true
    ensureBrowser().start()
  }

  public func stopDiscovery() {
    discoveryRequested = false
    if !rediscovering { browser?.stop() }
  }

  private func ensureBrowser() -> ServerBrowser {
    if let browser { return browser }
    let browser = ServerBrowser { [weak self] endpoints in self?.serversDiscovered(endpoints) }
    self.browser = browser
    return browser
  }

  /// Bonjour's current list. Also follows the paired server to a new address: same service name,
  /// different URL.
  func serversDiscovered(_ endpoints: [ServerEndpoint]) {
    discovered = endpoints
    guard var paired = pairedEndpoint else { return }
    guard let name = pairedServiceName,
      let found = endpoints.first(where: { $0.serviceName == name })
    else { return }
    guard found.baseURL != paired.baseURL else {
      // Still where it was. Remember the service name if this endpoint predates it.
      if paired.serviceName == nil {
        paired.serviceName = name
        savePairedEndpoint(paired)
      }
      return
    }
    paired.baseURL = found.baseURL
    paired.serviceName = name
    if let auth = found.authRequired { paired.authRequired = auth }
    savePairedEndpoint(paired)
    stopRediscovery()
    guard running else { return }
    // Reconnect to the new address now rather than after the next backoff.
    eventsTask?.cancel()
    eventsTask = Task { [weak self] in await self?.listen() }
  }

  /// The paired server's Bonjour name. Endpoints saved before it was stored fall back to their
  /// display name, which was the service name for discovered servers (and the host for typed ones).
  private var pairedServiceName: String? {
    guard let paired = pairedEndpoint else { return nil }
    if let name = paired.serviceName { return name }
    return paired.name == paired.baseURL.host() ? nil : paired.name
  }

  private func savePairedEndpoint(_ endpoint: ServerEndpoint) {
    pairedEndpoint = endpoint
    if let data = try? JSONEncoder().encode(endpoint) { defaults.set(data, forKey: Self.endpointKey) }
  }

  /// The server stopped answering: browse for it in case it came back on another address.
  private func rediscoverPairedServer() {
    guard let name = pairedServiceName else { return }
    rediscovering = true
    let browser = ensureBrowser()
    browser.start()
    browser.reresolve(name)
  }

  private func stopRediscovery() {
    guard rediscovering else { return }
    rediscovering = false
    if !discoveryRequested { browser?.stop() }
  }

  /// Probe a typed address (`host`, `host:port` or a URL; port defaults to 5544) and return it as
  /// an endpoint if a Slipmat server answers there.
  public func endpoint(forManualAddress address: String) async throws -> ServerEndpoint {
    let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      var components = URLComponents(
        string: trimmed.contains("://") ? trimmed : "http://\(trimmed)"),
      let host = components.host, !host.isEmpty
    else { throw SlipmatAPIError.notASlipmatServer }
    if components.port == nil { components.port = Self.defaultPort }
    components.path = ""
    components.query = nil
    components.fragment = nil
    guard let baseURL = components.url else { throw SlipmatAPIError.notASlipmatServer }

    let api = SlipmatAPI(baseURL: baseURL, token: nil, transport: transport)
    let health: HealthResponse
    do {
      health = try await api.health()
    } catch SlipmatAPIError.invalidResponse {
      throw SlipmatAPIError.notASlipmatServer
    }
    guard health.status == "ok" else { throw SlipmatAPIError.notASlipmatServer }
    let auth = try? await api.authStatus()
    return ServerEndpoint(name: host, baseURL: baseURL, authRequired: auth?.required)
  }

  // MARK: - Pairing

  /// Pair this device. `password` is needed when the server has one set. Everything already on
  /// the device is pushed on the first sync, so pairing merges rather than replaces.
  public func pair(with endpoint: ServerEndpoint, password: String?) async throws {
    let api = SlipmatAPI(baseURL: endpoint.baseURL, token: nil, transport: transport)
    let response = try await api.pair(name: deviceName, password: password)
    do {
      try tokens.write(response.token)
    } catch {
      // Without the token this device can never use the pairing; take it back off the server.
      let paired = SlipmatAPI(baseURL: endpoint.baseURL, token: response.token, transport: transport)
      Task { try? await paired.unpair(deviceID: response.deviceId) }
      throw error
    }
    defaults.set(response.deviceId, forKey: Self.deviceIDKey)
    savePairedEndpoint(endpoint)
    store.markAllDirty()
    status = .connecting
    start()
  }

  /// Forget the server. Revokes this device's token on the server if it can reach it.
  public func unpair() {
    suspend()
    if let endpoint = pairedEndpoint, let token = tokens.read(),
      let deviceID = defaults.string(forKey: Self.deviceIDKey)
    {
      let api = SlipmatAPI(baseURL: endpoint.baseURL, token: token, transport: transport)
      Task { try? await api.unpair(deviceID: deviceID) }
    }
    if let key = cursorKey { store.setCursor(nil, for: key) }
    if let endpoint = pairedEndpoint { store.setCursor(nil, for: endpoint.id) }
    tokens.delete()
    defaults.removeObject(forKey: Self.endpointKey)
    defaults.removeObject(forKey: Self.deviceIDKey)
    pairedEndpoint = nil
    lastSync = nil
    status = .unpaired
  }

  // MARK: - Lifecycle

  /// Connect and keep syncing. Call when the app becomes active.
  public func start() {
    guard isPaired else {
      status = .unpaired
      return
    }
    guard !running else { return }
    running = true
    if status != .unauthorized { status = .connecting }
    // Connecting syncs (and so does failing to connect), so there's no separate sync here.
    eventsTask = Task { [weak self] in await self?.listen() }
  }

  /// Drop the connection. Call when the app goes to the background. Unsent edits stay dirty
  /// and go on the next `start()`.
  public func suspend() {
    running = false
    eventsTask?.cancel()
    eventsTask = nil
    debounceTask?.cancel()
    debounceTask = nil
    stopRediscovery()
    if isPaired, case .connected = status { status = .offline("Paused") }
  }

  /// Pull then push now. Calls made while a sync is running fold into one more pass after it,
  /// and return once that pass is done.
  public func syncNow() async {
    guard currentAPI() != nil else { return }
    if let syncTask {
      syncAgain = true
      await syncTask.value
      return
    }
    let task = Task { await self.runSyncPasses() }
    syncTask = task
    await task.value
  }

  private func runSyncPasses() async {
    defer { syncTask = nil }
    repeat {
      syncAgain = false
      guard let api = currentAPI(), let key = cursorKey else { return }
      do {
        try await SyncEngine(store: store, api: api, serverKey: key).run()
        lastSync = Date()
        status = .connected(lastSync: lastSync)
      } catch {
        handle(error)
        return
      }
    } while syncAgain
  }

  /// What the sync cursor is stored under: this device's pairing, which outlives the server's
  /// address. Falls back to the URL for a pairing without a device id.
  private var cursorKey: String? {
    if let deviceID = defaults.string(forKey: Self.deviceIDKey) { return "device:\(deviceID)" }
    return pairedEndpoint?.id
  }

  // MARK: - Running presets on the server

  /// Start a preset on the server, e.g. one that winds down. Sends unsynced edits first so the
  /// server runs what's on screen, waiting out a sync already under way (it may have started
  /// before the latest edit).
  public func activateOnServer(_ presetID: String) async throws {
    guard let api = currentAPI() else { throw SlipmatAPIError.unauthorized("Not paired with a server.") }
    if store.hasPendingChanges || syncTask != nil { await syncNow() }
    do {
      try await api.activate(presetID: presetID)
    } catch {
      handle(error)
      throw error
    }
  }

  public func stopOnServer(_ presetID: String) async throws {
    guard let api = currentAPI() else { throw SlipmatAPIError.unauthorized("Not paired with a server.") }
    do {
      try await api.stop(presetID: presetID)
    } catch {
      handle(error)
      throw error
    }
  }

  // MARK: - Internals

  /// The paired server and token, for party requests: sending the token makes this device the
  /// party's host.
  var partyCredentials: (endpoint: ServerEndpoint, token: String)? {
    guard let endpoint = pairedEndpoint, let token = tokens.read() else { return nil }
    return (endpoint, token)
  }

  private func currentAPI() -> SlipmatAPI? {
    guard let endpoint = pairedEndpoint, let token = tokens.read() else { return nil }
    return SlipmatAPI(baseURL: endpoint.baseURL, token: token, transport: transport)
  }

  private func handle(_ error: any Error) {
    if case SlipmatAPIError.unauthorized = error {
      status = .unauthorized
      // Nothing will work until the device is paired again; stop hammering the server.
      running = false
      eventsTask?.cancel()
      eventsTask = nil
    } else if running || isPaired {
      status = .offline(error.localizedDescription)
    }
  }

  private func localChange() {
    guard running else { return }
    debounceTask?.cancel()
    let delay = debounce
    debounceTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard !Task.isCancelled else { return }
      await self?.syncNow()
    }
  }

  /// Hold the event stream open, reconnecting with backoff. Every connection syncs as soon as
  /// the server's first frame arrives, since nothing announced changes made while it wasn't open.
  /// A connection that never opens syncs too: that's how a revoked token (the WebSocket handshake
  /// only fails) turns into `.unauthorized`, and an unreachable server into `.offline`.
  private func listen() async {
    var failures = 0
    while running, !Task.isCancelled, let api = currentAPI() {
      var receivedAny = false
      do {
        for try await text in eventSource.events(api.eventsRequest()) {
          if !receivedAny {
            receivedAny = true
            failures = 0
            await syncNow()
          } else if Self.isSyncChanged(text) {
            await syncNow()
          }
          if !running || Task.isCancelled { break }
        }
      } catch {
        if receivedAny, running, !Task.isCancelled, case .connected = status {
          status = .offline("Lost connection to the server")
        }
      }
      guard running, !Task.isCancelled else { return }
      if !receivedAny {
        await syncNow()
        guard running, !Task.isCancelled else { return }
        if case .offline = status { rediscoverPairedServer() }
      }
      if receivedAny { failures = 0 }
      let delay = reconnectDelays[min(failures, reconnectDelays.count - 1)]
      failures += 1
      try? await Task.sleep(for: delay)
    }
  }

  static func isSyncChanged(_ text: String) -> Bool {
    struct Event: Decodable { var type: String }
    guard let event = try? JSONDecoder().decode(Event.self, from: Data(text.utf8)) else {
      return false
    }
    return event.type == "syncChanged"
  }
}
