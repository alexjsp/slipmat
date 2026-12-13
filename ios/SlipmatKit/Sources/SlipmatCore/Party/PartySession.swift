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
///
/// An "Open in app" link (`open(_:)`) overrides both: the session follows that party as a guest
/// at the link's address, paired or not, until the person leaves it (`leave()`). When that party
/// ends, or its link stops working, it says so in `ended` and stops trying, rather than looking
/// for another. The link is kept, so the app opens on that party again after it restarts.
@MainActor
@Observable
public final class PartySession {
  public private(set) var state: PartyState?
  /// The server `state` came from.
  public private(set) var server: ServerEndpoint?
  /// Tracks whose vote is on its way to the server. They ignore further taps until it lands.
  public private(set) var voting: Set<String> = []

  /// The party opened from a link, followed as a guest. Its token follows the host's new links.
  public private(set) var link: PartyLink?
  /// Why the linked party is gone, for the person to read: it ended, or the link was changed.
  public private(set) var ended: String?
  /// Set while the linked party can't be reached, and cleared when it answers again.
  public private(set) var linkProblem: String?

  public var party: PartyView? { state?.party }
  public var isHost: Bool { state?.isHost ?? false }
  /// The invite token to send: the link's, or the one the server last gave.
  public var inviteToken: String? { link?.token ?? state?.party?.inviteToken }
  /// The page guests open to join: the web app's party screen for this party's invite.
  public var inviteURL: URL? {
    server.map { PartyInvite.url(server: $0.baseURL, publicUrl: state?.publicUrl, token: inviteToken) }
  }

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
  /// The party the link let this device into. Another party at the same address isn't it.
  @ObservationIgnored private var linkedPartyID: String?
  /// Where the link, and the party it let this device into, are kept between launches.
  @ObservationIgnored private let defaults: UserDefaults?
  private static let savedLinkKey = "slipmat.party.link"

  private struct SavedLink: Codable {
    var link: PartyLink
    var partyID: String?
  }

  public convenience init(connection: ServerConnection, defaults: UserDefaults) {
    self.init(
      connection: connection, deviceID: PartyDeviceID.current(in: defaults),
      transport: URLSession.shared, eventSource: WebSocketEventSource(), defaults: defaults)
  }

  init(
    connection: ServerConnection, deviceID: String, transport: any HTTPTransport,
    eventSource: any EventSource, defaults: UserDefaults? = nil, browses: Bool = true,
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
    self.defaults = defaults
    if let data = defaults?.data(forKey: Self.savedLinkKey),
      let saved = try? JSONDecoder().decode(SavedLink.self, from: data)
    {
      link = saved.link
      linkedPartyID = saved.partyID
    }
  }

  private func saveLink() {
    guard let defaults else { return }
    if let link, let data = try? JSONEncoder().encode(SavedLink(link: link, partyID: linkedPartyID)) {
      defaults.set(data, forKey: Self.savedLinkKey)
    } else {
      defaults.removeObject(forKey: Self.savedLinkKey)
    }
  }

  // MARK: - Lifecycle

  /// Call when the app becomes active, and again (`restart`) when pairing changes.
  public func start() {
    guard !running else { return }
    running = true
    if link == nil, connection.partyCredentials == nil, browses {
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

  /// What `open(_:)` did with a link.
  public enum LinkOutcome: Sendable, Equatable {
    /// Following the link's party as a guest.
    case joining
    /// The link is for the party already on screen; nothing changed.
    case alreadyHere
  }

  /// Follow the party from an "Open in app" link as a guest. A link for the party already showing
  /// (the host's own, say) leaves things as they are; any other replaces what was showing, a
  /// linked party included.
  @discardableResult
  public func open(_ newLink: PartyLink) -> LinkOutcome {
    if ended == nil, let token = inviteToken, token == newLink.token, party != nil,
      link == nil || link?.baseURL == newLink.baseURL
    {
      return .alreadyHere
    }
    let wasRunning = running
    suspend()
    link = newLink
    resetLink()
    saveLink()
    if wasRunning { start() }
    return .joining
  }

  /// Stop following the linked party and go back to the paired server, or to Bonjour.
  public func leave() {
    guard link != nil else { return }
    let wasRunning = running
    suspend()
    link = nil
    resetLink()
    saveLink()
    if wasRunning { start() }
  }

  private func resetLink() {
    ended = nil
    linkProblem = nil
    linkedPartyID = nil
    state = nil
    server = nil
    guestServer = nil
    pendingVotes = [:]
  }

  /// The linked party is over, or its link no longer lets anyone in: say so and stop asking.
  private func linkEnded(_ message: String?) {
    guard link != nil, ended == nil else { return }
    ended = message ?? "The host has ended the party."
    linkProblem = nil
    state = nil
    loop?.cancel()
    loop = nil
  }

  /// A 404 through the guest port means the party is over or the link changed.
  private func noticeEnd(_ error: any Error) {
    guard link != nil, case .http(404, let message) = error as? SlipmatAPIError else { return }
    linkEnded(message)
  }

  private func connect() {
    loop?.cancel()
    loop = Task { [weak self] in await self?.run() }
  }

  // MARK: - Guests

  /// Bonjour's current list of servers. A guest watches the first one with a party on, or else
  /// the first one, so a party that starts later still shows up.
  func serversDiscovered(_ endpoints: [ServerEndpoint]) {
    guard running, link == nil, connection.partyCredentials == nil else { return }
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
      noticeEnd(error)
      await refresh()
      throw error
    }
  }

  public func search(_ query: String) async throws -> [PartySearchResult] {
    guard let api = currentAPI() else { return [] }
    do {
      return try await api.partySearch(query)
    } catch {
      noticeEnd(error)
      throw error
    }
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
    do {
      apply(try await api.partyAdd(appleMusicID: result.appleMusicId))
    } catch {
      noticeEnd(error)
      throw error
    }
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

  /// Host only. A new invite link: the old one stops working, and guests already in stay in.
  public func resetInvite() async throws {
    guard link == nil, let api = currentAPI() else { return }
    apply(try await api.partyResetInvite())
  }

  /// Whether guests outside the house can reach the party, for the paired host. Nil when it
  /// isn't paired, or the server is too old to say.
  public func publicAccess() async -> PublicAccess? {
    guard let paired = connection.partyCredentials else { return nil }
    let api = SlipmatAPI(
      baseURL: paired.endpoint.baseURL, token: paired.token, transport: transport,
      deviceID: deviceID)
    return try? await api.publicAccess()
  }

  /// Read the state now, outside the socket.
  public func refresh() async {
    guard let api = currentAPI() else { return }
    await poll(api)
  }

  // MARK: - Internals

  private func currentAPI() -> SlipmatAPI? {
    if let link {
      // A guest, even on a server this app is paired with: no bearer token.
      return SlipmatAPI(
        baseURL: link.baseURL, token: nil, transport: transport, deviceID: deviceID,
        inviteToken: link.token)
    }
    if let paired = connection.partyCredentials {
      return SlipmatAPI(
        baseURL: paired.endpoint.baseURL, token: paired.token, transport: transport,
        deviceID: deviceID, inviteToken: inviteToken)
    }
    guard let guestServer else { return nil }
    return SlipmatAPI(
      baseURL: guestServer.baseURL, token: nil, transport: transport, deviceID: deviceID,
      inviteToken: inviteToken)
  }

  private var currentEndpoint: ServerEndpoint? {
    if let link { return ServerEndpoint(name: link.baseURL.host() ?? "Party", baseURL: link.baseURL) }
    return connection.partyCredentials?.endpoint ?? guestServer
  }

  private func apply(_ incoming: PartyState) {
    var fresh = incoming
    if link != nil {
      guard ended == nil else { return }
      // No party, or a different one (on the main port, where any party shows): this one is over.
      guard let party = fresh.party, linkedPartyID == nil || linkedPartyID == party.id else {
        linkEnded(nil)
        return
      }
      linkedPartyID = party.id
      linkProblem = nil
      // The link makes this device a guest, whatever the server would let it do.
      fresh.isHost = false
      if let token = party.inviteToken, !token.isEmpty { link?.token = token }
      saveLink()
    }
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
    while running, !Task.isCancelled, ended == nil, let api = currentAPI(),
      let endpoint = currentEndpoint
    {
      server = endpoint
      do {
        for try await text in eventSource.events(api.partyEventsRequest()) {
          failures = 0
          if let event = try? JSONDecoder.slipmat.decode(PartyEvent.self, from: Data(text.utf8)),
            event.type == "party", let state = event.state
          {
            apply(state)
          }
          if !running || Task.isCancelled || ended != nil { break }
        }
      } catch {}
      guard running, !Task.isCancelled, ended == nil else { return }
      var wait = reconnectDelays[min(failures, reconnectDelays.count - 1)]
      failures += 1
      // Through the guest port a closed socket can mean the party is over: the poll finds out.
      await poll(api)
      while wait > .zero, running, !Task.isCancelled, ended == nil {
        let step = min(wait, pollInterval)
        try? await Task.sleep(for: step)
        wait -= step
        if wait > .zero, ended == nil { await poll(api) }
      }
    }
  }

  /// A server that doesn't answer has no party as far as this device can tell.
  private func poll(_ api: SlipmatAPI) async {
    // The request is built with the token known when it was sent.
    var api = api
    api.inviteToken = inviteToken
    do {
      apply(try await api.partyState())
    } catch is CancellationError {
    } catch {
      if (error as? URLError)?.code == .cancelled { return }
      if link != nil {
        noticeEnd(error)
        // Keep the party up through a blip on a phone's connection, and say so.
        if ended == nil { linkProblem = "Can’t reach the party right now. Still trying…" }
        return
      }
      state = nil
    }
  }
}
