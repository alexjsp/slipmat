import Foundation
import Testing

@testable import SlipmatCore

/// Waits (briefly) for something the session does in the background.
@MainActor
private func eventually(_ condition: @MainActor () -> Bool) async -> Bool {
  for _ in 0..<200 {
    if condition() { return true }
    try? await Task.sleep(for: .milliseconds(10))
  }
  return condition()
}

/// The party routes, answering from a state the test sets. Votes toggle like the server's.
final class FakePartyServer: HTTPTransport, @unchecked Sendable {
  private let lock = NSLock()
  private var current: PartyState
  private(set) var requests: [URLRequest] = []
  /// Answer votes with this status instead.
  var voteFailure: Int?
  /// Every request fails as if the server had gone.
  var unreachable = false
  /// Votes take this long to answer.
  var voteDelay: Duration = .zero
  /// The party `POST /api/party/start` begins, when none is on.
  var startable: PartyView?
  /// Like the guest port: party requests without this invite get the server's 404.
  var requiredInvite: String?

  init(_ state: PartyState) { current = state }

  var state: PartyState {
    get { lock.withLock { current } }
    set { lock.withLock { current = newValue } }
  }

  func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (unreachable, voteFailure) = lock.withLock {
      requests.append(request)
      return (self.unreachable, self.voteFailure)
    }
    if unreachable { throw URLError(.cannotConnectToHost) }
    let path = request.url!.path()
    if let requiredInvite = lock.withLock({ self.requiredInvite }),
      request.value(forHTTPHeaderField: "x-slipmat-invite") != requiredInvite
    {
      return reply(
        404,
        #"{"error":"party","message":"This party is over, or the host has changed the invite link"}"#)
    }
    if path == "/api/party/invite", request.httpMethod == "POST" {
      lock.withLock { current.party?.inviteToken = "fresh-token" }
    }
    if path == "/api/party/start", request.httpMethod == "POST" {
      let refusal: String? = lock.withLock {
        if current.party != nil { return "There’s already a party on" }
        guard let startable else { return "A party needs music playing from the queue" }
        current.party = startable
        return nil
      }
      if let refusal { return reply(409, #"{"error":"party","message":"\#(refusal)"}"#) }
    }
    if path == "/api/party/votes", request.httpMethod == "POST" {
      try await Task.sleep(for: voteDelay)
      if let voteFailure {
        return reply(voteFailure, #"{"error":"party","message":"Slow down a little"}"#)
      }
      let body = try JSONDecoder().decode([String: String].self, from: request.httpBody!)
      lock.withLock {
        guard var party = current.party,
          let index = party.upcoming.firstIndex(where: { $0.id == body["trackId"] })
        else { return }
        party.upcoming[index].votedByMe.toggle()
        party.upcoming[index].votes += party.upcoming[index].votedByMe ? 1 : -1
        current.party = party
      }
    }
    let data = try JSONEncoder.slipmat.encode(state)
    return reply(200, String(decoding: data, as: UTF8.self))
  }

  private func reply(_ status: Int, _ body: String) -> (Data, HTTPURLResponse) {
    let response = HTTPURLResponse(
      url: FakeSyncServer.baseURL, statusCode: status, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    return (Data(body.utf8), response)
  }

  var requestCount: Int { lock.withLock { requests.count } }
  func requests(to path: String) -> [URLRequest] {
    lock.withLock { requests.filter { $0.url?.path() == path } }
  }
}

func makeParty(upcoming: [PartyTrack] = [
  PartyTrack(id: "t2", title: "Second", artist: "B", artUrl: "/api/art?u=2", votes: 1),
  PartyTrack(id: "t3", title: "Third", artist: "C", artUrl: "https://is1.mzstatic.com/3.jpg"),
]) -> PartyView {
  PartyView(
    id: "party1", presetId: "p1", presetName: "Saturday", groupId: "RINCON_KITCHEN",
    groupName: "Kitchen", transportState: "PLAYING", positionSeconds: 30,
    positionAt: Date(timeIntervalSince1970: 1_800_000_000),
    current: PartyTrack(id: "t1", title: "First", artist: "A", durationSeconds: 200),
    played: [], upcoming: upcoming, canAdd: true, hideExplicit: false)
}

@Suite struct PartyModelTests {
  @Test func decodesTheServersState() throws {
    let json = """
      {"party":{"id":"x","presetId":null,"presetName":"Party","groupId":"RINCON_1",
        "groupName":"Kitchen","transportState":"PAUSED_PLAYBACK","positionSeconds":null,
        "positionAt":"2026-12-12T17:21:37.262Z","current":null,
        "played":[{"id":"a","title":null,"artist":null,"album":null,"artUrl":null,
          "durationSeconds":null,"votes":0,"votedByMe":false,"addedByGuest":false,"locked":false}],
        "upcoming":[],"canAdd":false,"hideExplicit":true},"isHost":true}
      """
    let state = try JSONDecoder.slipmat.decode(PartyState.self, from: Data(json.utf8))
    #expect(state.isHost)
    #expect(state.party?.presetName == "Party")
    #expect(state.party?.presetId == nil)
    #expect(state.party?.played.first?.title == nil)
    #expect(state.party?.positionAt.slipmatISOString == "2026-12-12T17:21:37.262Z")
    #expect(state.party?.hideExplicit == true)
    #expect(state.party?.position(at: .now) == nil)
  }

  @Test func movesThePositionOnOnlyWhilePlayingAndKeepsItInTheTrack() {
    var party = makeParty()
    let at = party.positionAt
    #expect(party.position(at: at.addingTimeInterval(10)) == 40)
    #expect(party.position(at: at.addingTimeInterval(1000)) == 200)
    party.transportState = "PAUSED_PLAYBACK"
    #expect(party.position(at: at.addingTimeInterval(10)) == 30)
  }

  @Test func resolvesArtworkAgainstTheServer() {
    let server = URL(string: "http://192.168.1.5:5544")!
    let party = makeParty()
    #expect(
      party.upcoming[0].artURL(relativeTo: server)?.absoluteString
        == "http://192.168.1.5:5544/api/art?u=2")
    #expect(party.upcoming[1].artURL(relativeTo: server)?.absoluteString == "https://is1.mzstatic.com/3.jpg")
    #expect(party.current?.artURL(relativeTo: server) == nil)
  }

  @Test func keepsOneValidDeviceID() {
    let defaults = UserDefaults(suiteName: "slipmat-tests-\(UUID().uuidString)")!
    let id = PartyDeviceID.current(in: defaults)
    #expect(PartyDeviceID.isValid(id))
    #expect(PartyDeviceID.current(in: defaults) == id)
    defaults.set("no", forKey: PartyDeviceID.key)
    #expect(PartyDeviceID.current(in: defaults) != "no")
    #expect(!PartyDeviceID.isValid("has spaces in it"))
  }
}

@MainActor
@Suite struct PartySessionTests {
  let party = FakePartyServer(PartyState(party: makeParty(), isHost: true))
  let events = ScriptedEvents()
  let tokens = InMemoryTokenStore()
  let defaults = UserDefaults(suiteName: "slipmat-tests-\(UUID().uuidString)")!

  /// Paired, so the session watches `FakeSyncServer.baseURL` with a token.
  func makeSession() throws -> PartySession {
    try tokens.write("secret")
    let endpoint = ServerEndpoint(name: "Slipmat", baseURL: FakeSyncServer.baseURL)
    defaults.set(try JSONEncoder().encode(endpoint), forKey: "slipmat.server.endpoint")
    let connection = ServerConnection(
      store: PresetStore(directory: temporaryDirectory()), defaults: defaults, tokens: tokens,
      transport: FakeSyncServer(), eventSource: ScriptedEvents(), deviceName: "Test iPhone")
    return PartySession(
      connection: connection, deviceID: "device-1234", transport: party, eventSource: events,
      defaults: defaults, browses: false, reconnectDelays: [.milliseconds(30)], pollInterval: .milliseconds(10))
  }

  /// Started, with the server's first frame in.
  func startedSession() async throws -> PartySession {
    let session = try makeSession()
    session.start()
    #expect(await eventually { events.connections == 1 })
    events.send(event(party.state))
    #expect(await eventually { session.party != nil })
    return session
  }

  func event(_ state: PartyState) -> String {
    let data = try! JSONEncoder.slipmat.encode(state)
    return #"{"type":"party","state":"# + String(decoding: data, as: UTF8.self) + "}"
  }

  @Test func followsTheSocketAsTheHost() async throws {
    let session = try makeSession()
    session.start()
    #expect(await eventually { events.connections == 1 })
    events.send(event(party.state))
    #expect(await eventually { session.party?.id == "party1" })
    #expect(session.isHost)

    var reordered = party.state
    reordered.party?.upcoming.reverse()
    events.send(event(reordered))
    #expect(await eventually { session.party?.upcoming.map(\.id) == ["t3", "t2"] })
    #expect(session.inviteURL?.absoluteString == "http://slipmat.test:5544/party")
    session.suspend()
  }

  @Test func identifiesItselfOnEveryRequest() async throws {
    let session = try await startedSession()
    try await session.toggleVote("t2")
    let vote = try #require(party.requests(to: "/api/party/votes").first)
    #expect(vote.value(forHTTPHeaderField: "x-slipmat-device") == "device-1234")
    #expect(vote.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    session.suspend()
  }

  @Test func showsAVoteAtOnceAndSettlesOnTheServersAnswer() async throws {
    let session = try await startedSession()
    party.voteDelay = .milliseconds(300)
    let vote = Task { try await session.toggleVote("t3") }
    // Before the server has answered.
    #expect(await eventually { session.voting.contains("t3") })
    #expect(session.party?.upcoming.first { $0.id == "t3" }?.votedByMe == true)
    #expect(session.party?.upcoming.first { $0.id == "t3" }?.votes == 1)
    try await vote.value
    let track = try #require(session.party?.upcoming.first { $0.id == "t3" })
    #expect(track.votedByMe && track.votes == 1)
    #expect(session.voting.isEmpty)
    session.suspend()
  }

  @Test func putsAVoteBackWhenTheServerRefusesIt() async throws {
    let session = try await startedSession()
    party.voteFailure = 429
    await #expect(throws: SlipmatAPIError.http(status: 429, message: "Slow down a little")) {
      try await session.toggleVote("t3")
    }
    let track = try #require(session.party?.upcoming.first { $0.id == "t3" })
    #expect(!track.votedByMe && track.votes == 0)
    session.suspend()
  }

  @Test func pollsWhileTheSocketIsDown() async throws {
    events.refuseConnections(true)
    let session = try makeSession()
    session.start()
    #expect(await eventually { session.party?.id == "party1" })
    let before = party.requests(to: "/api/party").count
    party.state = PartyState(party: nil, isHost: true)
    #expect(await eventually { session.party == nil })
    #expect(party.requests(to: "/api/party").count > before)
    session.suspend()
  }

  @Test func dropsThePartyWhenTheServerGoes() async throws {
    events.refuseConnections(true)
    let session = try makeSession()
    session.start()
    #expect(await eventually { session.party != nil })
    party.unreachable = true
    #expect(await eventually { session.state == nil })
    session.suspend()
  }

  @Test func addingASongAlreadyComingUpVotesForIt() async throws {
    let session = try await startedSession()
    let result = PartySearchResult(
      appleMusicId: "123", title: "Third", artist: "C", queuedTrackId: "t3")
    try await session.add(result)
    #expect(party.requests(to: "/api/party/tracks").isEmpty)
    #expect(session.party?.upcoming.first { $0.id == "t3" }?.votedByMe == true)
    session.suspend()
  }

  @Test func startsAPartyOnWhatsPlayingAsTheHost() async throws {
    party.state = PartyState(party: nil, isHost: true)
    var adopted = makeParty()
    adopted.presetId = nil
    adopted.presetName = "Party"
    party.startable = adopted
    let session = try makeSession()
    try await session.startParty(groupID: "RINCON_DINING", hideExplicit: true, shuffle: false)
    #expect(session.party?.id == "party1")
    #expect(session.party?.presetId == nil)

    let request = try #require(party.requests(to: "/api/party/start").first)
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    let body = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any]
    #expect(body?["groupId"] as? String == "RINCON_DINING")
    #expect(body?["hideExplicit"] as? Bool == true)
    #expect(body?["shuffle"] as? Bool == false)
  }

  @Test func passesOnTheServersReasonForNotStartingAParty() async throws {
    let session = try makeSession()
    await #expect(throws: SlipmatAPIError.http(status: 409, message: "There’s already a party on")) {
      try await session.startParty(groupID: "RINCON_KITCHEN", hideExplicit: false, shuffle: false)
    }
  }
}
