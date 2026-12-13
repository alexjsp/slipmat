import Foundation
import Testing

@testable import SlipmatCore

/// Waits (briefly) for something the connection does in the background.
@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
  for _ in 0..<200 {
    if condition() { return true }
    try? await Task.sleep(for: .milliseconds(10))
  }
  return condition()
}

@MainActor
@Suite struct ServerConnectionTests {
  let server = FakeSyncServer()
  let events = ScriptedEvents()
  let tokens = InMemoryTokenStore()
  let store = PresetStore(directory: temporaryDirectory())
  let defaults = UserDefaults(suiteName: "slipmat-tests-\(UUID().uuidString)")!
  let endpoint = ServerEndpoint(name: "Slipmat", baseURL: FakeSyncServer.baseURL)

  func makeConnection() -> ServerConnection {
    ServerConnection(
      store: store, defaults: defaults, tokens: tokens, transport: server, eventSource: events,
      deviceName: "Test iPhone", debounce: .milliseconds(20), reconnectDelays: [.milliseconds(10)])
  }

  @Test func probesATypedAddress() async throws {
    server.password = "secret"
    let found = try await makeConnection().endpoint(forManualAddress: "slipmat.test")
    #expect(found.baseURL == FakeSyncServer.baseURL)
    #expect(found.authRequired == true)
  }

  @Test func pairsAndPushesWhatIsAlreadyOnTheDevice() async throws {
    server.password = "secret"
    store.save(makePreset(id: "local"))
    let connection = makeConnection()
    #expect(connection.status == .unpaired)

    try await connection.pair(with: endpoint, password: "secret")
    #expect(connection.isPaired)
    #expect(await eventually { server.presetIDs == ["local"] })
    #expect(await eventually { if case .connected = connection.status { true } else { false } })

    // Remembered across launches.
    #expect(makeConnection().pairedEndpoint == endpoint)
  }

  @Test func refusesAWrongPassword() async {
    server.password = "secret"
    await #expect(throws: SlipmatAPIError.unauthorized("Incorrect password")) {
      try await makeConnection().pair(with: endpoint, password: "nope")
    }
    #expect(!makeConnection().isPaired)
  }

  @Test func pullsWhenTheServerSaysSomethingChanged() async throws {
    let connection = makeConnection()
    try await connection.pair(with: endpoint, password: nil)
    #expect(await eventually { events.connections == 1 })

    server.edit(makePreset(id: "web", name: "From the web"))
    events.send(#"{"type":"syncChanged","cursor":"1"}"#)
    #expect(await eventually { store.preset(id: "web")?.name == "From the web" })
  }

  @Test func pushesLocalEditsShortlyAfterTheyHappen() async throws {
    let connection = makeConnection()
    try await connection.pair(with: endpoint, password: nil)
    #expect(await eventually { if case .connected = connection.status { true } else { false } })

    store.save(makePreset(id: "new"))
    #expect(await eventually { server.presetIDs.contains("new") && !store.hasPendingChanges })
  }

  @Test func reportsARevokedToken() async throws {
    let connection = makeConnection()
    try await connection.pair(with: endpoint, password: nil)
    #expect(await eventually { if case .connected = connection.status { true } else { false } })

    server.revokeAll()
    await connection.syncNow()
    #expect(connection.status == .unauthorized)
  }

  @Test func unpairingForgetsTheServer() async throws {
    let connection = makeConnection()
    try await connection.pair(with: endpoint, password: nil)
    connection.unpair()
    #expect(!connection.isPaired)
    #expect(connection.status == .unpaired)
    #expect(tokens.read() == nil)
    #expect(makeConnection().pairedEndpoint == nil)
  }

  @Test func surfacesATokenTheKeychainWontKeepAndGivesThePairingBack() async {
    tokens.failNextWrite = .keychain(-25308)
    let connection = makeConnection()
    await #expect(throws: TokenStoreError.keychain(-25308)) {
      try await connection.pair(with: endpoint, password: nil)
    }
    #expect(!connection.isPaired)
    #expect(connection.pairedEndpoint == nil)
    #expect(await eventually { server.requests.contains("DELETE /api/devices/device-1") })
  }

  @Test func syncsWhenTheEventStreamConnects() async throws {
    let connection = makeConnection()
    try await connection.pair(with: endpoint, password: nil)
    #expect(await eventually { if case .connected = connection.status { true } else { false } })
    connection.suspend()

    // Changed while the app was away, and never announced to it.
    server.edit(makePreset(id: "web", name: "From the web"))
    connection.start()
    #expect(await eventually { store.preset(id: "web")?.name == "From the web" })
  }

  @Test func aRefusedEventStreamFindsOutTheTokenWasRevoked() async throws {
    let connection = makeConnection()
    try await connection.pair(with: endpoint, password: nil)
    #expect(await eventually { if case .connected = connection.status { true } else { false } })
    connection.suspend()

    server.revokeAll()
    events.refuseConnections(true)
    connection.start()
    #expect(await eventually { connection.status == .unauthorized })
  }

  @Test func followsThePairedServerToANewAddressKeepingItsCursor() async throws {
    let paired = ServerEndpoint(name: "Slipmat", baseURL: FakeSyncServer.baseURL, serviceName: "Slipmat")
    let connection = makeConnection()
    try await connection.pair(with: paired, password: nil)
    #expect(await eventually { if case .connected = connection.status { true } else { false } })
    let cursor = try #require(store.cursor(for: "device:device-1"))

    let moved = URL(string: "http://10.0.0.9:5544")!
    connection.serversDiscovered([
      ServerEndpoint(name: "Other", baseURL: URL(string: "http://10.0.0.7:5544")!, serviceName: "Other"),
      ServerEndpoint(name: "Slipmat", baseURL: moved, authRequired: false, serviceName: "Slipmat"),
    ])
    #expect(connection.pairedEndpoint?.baseURL == moved)
    #expect(makeConnection().pairedEndpoint?.baseURL == moved)

    await connection.syncNow()
    let pull = try #require(server.requestURLs.last { $0.path == "/api/sync" })
    #expect(pull.host() == "10.0.0.9")
    #expect(pull.query()?.contains("since=\(cursor)") == true)
  }

  @Test func movesACursorKeyedByTheOldURLToThePairing() async throws {
    let connection = makeConnection()
    try await connection.pair(with: endpoint, password: nil)
    #expect(await eventually { if case .connected = connection.status { true } else { false } })
    connection.suspend()
    // How an earlier version left it.
    let cursor = store.cursor(for: "device:device-1")
    store.setCursor(nil, for: "device:device-1")
    store.setCursor(cursor, for: endpoint.id)

    _ = makeConnection()
    #expect(store.cursor(for: "device:device-1") == cursor)
    #expect(store.cursor(for: endpoint.id) == nil)
  }

  @Test func activationWaitsForASyncAlreadyUnderWay() async throws {
    let connection = makeConnection()
    try await connection.pair(with: endpoint, password: nil)
    #expect(await eventually { if case .connected = connection.status { true } else { false } })
    connection.suspend()

    // A sync is pushing one edit when another is made and the preset is activated.
    store.save(makePreset(id: "first"))
    let push = server.hold("PUT /api/sync/presets/")
    let sync = Task { await connection.syncNow() }
    #expect(await eventually { push.isReached })
    store.save(makePreset(id: "bedtime"))
    let activation = Task { try await connection.activateOnServer("bedtime") }
    try await Task.sleep(for: .milliseconds(50))
    #expect(!server.requests.contains("POST /api/presets/bedtime/activate"))

    push.release()
    try await activation.value
    await sync.value
    let requests = server.requests
    let pushed = try #require(requests.firstIndex(of: "PUT /api/sync/presets/bedtime"))
    let activated = try #require(requests.firstIndex(of: "POST /api/presets/bedtime/activate"))
    #expect(pushed < activated)
  }

  @Test func activatesOnTheServerAfterSendingUnsyncedEdits() async throws {
    let connection = makeConnection()
    try await connection.pair(with: endpoint, password: nil)
    connection.suspend()
    store.save(makePreset(id: "bedtime"))
    try await connection.activateOnServer("bedtime")
    #expect(server.presetIDs.contains("bedtime"))
    #expect(server.requests.last == "POST /api/presets/bedtime/activate")
  }
}
