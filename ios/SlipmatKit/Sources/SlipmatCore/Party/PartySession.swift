import Foundation
import Observation

/// Whatever party is running on a Slipmat server, kept live for the party screen.
///
/// Paired, it watches the paired server and sends the device's token, so the server treats it as
/// the host. Unpaired, it browses Bonjour for Slipmat servers and watches one, preferring a server
/// with a party on, as a guest. Either way it holds the party WebSocket open while started (the
/// server sends the state on connect and on every change), reconnects with backoff, and polls
/// `GET /api/party` while the socket is down. No server, or no party, leaves `party` nil, and the
/// rest of the app carries on as if this didn't exist.
@MainActor
@Observable
public final class PartySession {
  public private(set) var state: PartyState?
  /// The server `state` came from.
  public private(set) var server: ServerEndpoint?
  /// Tracks whose vote is on its way to the server. They ignore further taps until it lands.
  public private(set) var voting: Set<String> = []

  public var party: PartyView? { state?.party }
  public var isHost: Bool { state?.isHost ?? false }
  /// The page guests open to join: the web app's party screen.
  public var inviteURL: URL? { server?.baseURL.appending(path: "party") }

  public func artURL(_ track: PartyTrack) -> URL? {
    server.flatMap { track.artURL(relativeTo: $0.baseURL) }
  }

  public func artURL(_ result: PartySearchResult) -> URL? {
    server.flatMap { result.artURL(relativeTo: $0.baseURL) }
  }

  @ObservationIgnored public let deviceID: String
  @ObservationIgnored private let connection: ServerConnection
  @ObservationIgnored private let transport: any HTTPTransport
  @ObservationIgnored private let eventSource: any EventSource
  @ObservationIgnored private let browses: Bool
  @ObservationIgnored private let reconnectDelays: [Duration]
  @ObservationIgnored private let pollInterval: Duration

  @ObservationIgnored private var running = false
  @ObservationIgnored private var loop: Task<Void, Never>?
  @ObservationIgnored private var browser: ServerBrowser?
  /// The server a guest watches, chosen from what Bonjour finds.
  @ObservationIgnored private var guestServer: ServerEndpoint?
  @ObservationIgnored private var probe: Task<Void, Never>?
  /// The vote a tapped track should show until the server answers, laid over anything the socket
  /// sends meanwhile so the badge doesn't flicker back.
  @ObservationIgnored private var pendingVotes: [String: Bool] = [:]

  public convenience init(connection: ServerConnection, defaults: UserDefaults) {
    self.init(
      connection: connection, deviceID: PartyDeviceID.current(in: defaults),
      transport: URLSession.shared, eventSource: WebSocketEventSource())
  }

  init(
    connection: ServerConnection, deviceID: String, transport: any HTTPTransport,
    eventSource: any EventSource, browses: Bool = true,
    reconnectDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(5), .seconds(15)],
    pollInterval: Duration = .seconds(4)
  ) {
    self.connection = connection
    self.deviceID = deviceID
    self.transport = transport
    self.eventSource = eventSource
    self.browses = browses
    self.reconnectDelays = reconnectDelays
    self.pollInterval = pollInterval
  }

  // MARK: - Lifecycle

  /// Call when the app becomes active, and again (`restart`) when pairing changes.
  public func start() {
    guard !running else { return }
    running = true
    if connection.partyCredentials == nil, browses {
      let browser = browser ?? ServerBrowser { [weak self] in self?.serversDiscovered($0) }
      self.browser = browser
      browser.start()
    }
    connect()
  }

  /// Call when the app goes to the background. The last state stays on screen until the next
  /// connection replaces it.
  public func suspend() {
    running = false
    loop?.cancel()
    loop = nil
    probe?.cancel()
    probe = nil
    browser?.stop()
  }

  /// Paired, unpaired or moved to another server: start again against the right one.
  public func restart() {
    suspend()
    state = nil
    server = nil
    guestServer = nil
    pendingVotes = [:]
    start()
  }

  private func connect() {
    loop?.cancel()
    loop = Task { [weak self] in await self?.run() }
  }

  // MARK: - Guests

  /// Bonjour's current list of servers. A guest watches the first one with a party on, or else
  /// the first one, so a party that starts later still shows up.
  func serversDiscovered(_ endpoints: [ServerEndpoint]) {
    guard running, connection.partyCredentials == nil else { return }
    probe?.cancel()
    probe = Task { [weak self, transport, deviceID] in
      var withParty: ServerEndpoint?
      for endpoint in endpoints {
        let api = SlipmatAPI(
          baseURL: endpoint.baseURL, token: nil, transport: transport, deviceID: deviceID)
        if (try? await api.partyState())?.party != nil {
          withParty = endpoint
          break
        }
      }
      guard let self, !Task.isCancelled, self.running else { return }
      let current = self.guestServer.flatMap { server in endpoints.first { $0.id == server.id } }
      let choice = withParty ?? current ?? endpoints.first
      guard choice?.id != self.guestServer?.id else { return }
      self.guestServer = choice
      self.state = nil
      self.server = nil
      self.connect()
    }
  }

  // MARK: - Actions

  /// Vote for a track, or take the vote back. Shows at once, then settles on the server's answer.
  public func toggleVote(_ trackID: String) async throws {
    guard let api = currentAPI(), !voting.contains(trackID),
      let track = party?.upcoming.first(where: { $0.id == trackID }), !track.locked
    else { return }
    voting.insert(trackID)
    pendingVotes[trackID] = !track.votedByMe
    if let state { apply(state) }
    defer { voting.remove(trackID) }
    do {
      let fresh = try await api.partyVote(trackID: trackID)
      pendingVotes[trackID] = nil
      apply(fresh)
    } catch {
      pendingVotes[trackID] = nil
      // Put the track back as it was, then read what the server really has.
      if var reverted = state, var party = reverted.party,
        let index = party.upcoming.firstIndex(where: { $0.id == trackID })
      {
        party.upcoming[index].votedByMe = track.votedByMe
        party.upcoming[index].votes = track.votes
        reverted.party = party
        state = reverted
      }
      await refresh()
      throw error
    }
  }

  public func search(_ query: String) async throws -> [PartySearchResult] {
    guard let api = currentAPI() else { return [] }
    return try await api.partySearch(query)
  }

  /// Add a song from search, with this device's vote. One already coming up gets the vote instead.
  public func add(_ result: PartySearchResult) async throws {
    if let queued = result.queuedTrackId {
      guard let track = party?.upcoming.first(where: { $0.id == queued }), !track.votedByMe else {
        return
      }
      try await toggleVote(queued)
      return
    }
    guard let api = currentAPI() else { return }
    apply(try await api.partyAdd(appleMusicID: result.appleMusicId))
  }

  /// Host only.
  public func remove(_ trackID: String) async throws {
    guard let api = currentAPI() else { return }
    apply(try await api.partyRemove(trackID: trackID))
  }

  /// Paired only, as it needs host rights. Turns what `groupID` is playing from its queue into a
  /// party without stopping the music. Throws the server's refusal (a party already on, nothing
  /// playing from the queue) as `SlipmatAPIError.http`, whose description is the server's message.
  public func startParty(groupID: String, hideExplicit: Bool, shuffle: Bool) async throws {
    guard connection.partyCredentials != nil, let api = currentAPI() else {
      throw SlipmatAPIError.unauthorized("Pair with your Slipmat server to start a party.")
    }
    apply(
      try await api.partyStart(groupID: groupID, hideExplicit: hideExplicit, shuffle: shuffle))
  }

  /// Host only. The music keeps playing; it just stops being a party.
  public func end() async throws {
    guard let api = currentAPI() else { return }
    apply(try await api.partyEnd())
  }

  /// Read the state now, outside the socket.
  public func refresh() async {
    guard let api = currentAPI() else { return }
    await poll(api)
  }

  // MARK: - Internals

  private func currentAPI() -> SlipmatAPI? {
    if let paired = connection.partyCredentials {
      return SlipmatAPI(
        baseURL: paired.endpoint.baseURL, token: paired.token, transport: transport,
        deviceID: deviceID)
    }
    guard let guestServer else { return nil }
    return SlipmatAPI(baseURL: guestServer.baseURL, token: nil, transport: transport, deviceID: deviceID)
  }

  private var currentEndpoint: ServerEndpoint? {
    connection.partyCredentials?.endpoint ?? guestServer
  }

  private func apply(_ incoming: PartyState) {
    var fresh = incoming
    if fresh.party?.id != state?.party?.id { pendingVotes = [:] }
    if !pendingVotes.isEmpty, var party = fresh.party {
      for index in party.upcoming.indices {
        let track = party.upcoming[index]
        guard let wanted = pendingVotes[track.id], wanted != track.votedByMe else { continue }
        party.upcoming[index].votedByMe = wanted
        party.upcoming[index].votes = max(0, track.votes + (wanted ? 1 : -1))
      }
      fresh.party = party
    }
    if fresh != state { state = fresh }
  }

  /// Hold the socket open, and while it's down, poll until it's time to try it again.
  private func run() async {
    var failures = 0
    while running, !Task.isCancelled, let api = currentAPI(), let endpoint = currentEndpoint {
      server = endpoint
      do {
        for try await text in eventSource.events(api.partyEventsRequest()) {
          failures = 0
          if let event = try? JSONDecoder.slipmat.decode(PartyEvent.self, from: Data(text.utf8)),
            event.type == "party", let state = event.state
          {
            apply(state)
          }
          if !running || Task.isCancelled { break }
        }
      } catch {}
      guard running, !Task.isCancelled else { return }
      var wait = reconnectDelays[min(failures, reconnectDelays.count - 1)]
      failures += 1
      await poll(api)
      while wait > .zero, running, !Task.isCancelled {
        let step = min(wait, pollInterval)
        try? await Task.sleep(for: step)
        wait -= step
        if wait > .zero { await poll(api) }
      }
    }
  }

  /// A server that doesn't answer has no party as far as this device can tell.
  private func poll(_ api: SlipmatAPI) async {
    do {
      apply(try await api.partyState())
    } catch is CancellationError {
    } catch {
      if (error as? URLError)?.code == .cancelled { return }
      state = nil
    }
  }
}
