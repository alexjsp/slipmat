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

@Suite struct PartyInviteTests {
  @Test func decodesTheInviteAndPublicAddress() throws {
    let json = """
      {"party":{"id":"x","presetId":null,"presetName":"Party","groupId":"RINCON_1",
        "groupName":"Kitchen","transportState":"PLAYING","positionSeconds":null,
        "positionAt":"2026-12-12T17:21:37.262Z","current":null,"played":[],"upcoming":[],
        "canAdd":true,"hideExplicit":false,"inviteToken":"abc123"},
        "isHost":false,"publicUrl":"https://slipmat.tailnet.ts.net"}
      """
    let state = try JSONDecoder.slipmat.decode(PartyState.self, from: Data(json.utf8))
    #expect(state.party?.inviteToken == "abc123")
    #expect(state.publicUrl == "https://slipmat.tailnet.ts.net")
  }

  @Test func decodesWhatTheHostIsToldAboutPublicAccess() throws {
    let json = """
      {"url":"https://slipmat.tailnet.ts.net","source":"tailscale","guestPort":5545,
        "settingsUrl":null,"tailscale":{"url":"https://slipmat.tailnet.ts.net","funnel":true,
        "problem":null},"check":{"status":"failed","message":"It timed out",
        "checkedAt":"2026-12-13T10:00:00.000Z"}}
      """
    let access = try JSONDecoder.slipmat.decode(PublicAccess.self, from: Data(json.utf8))
    #expect(access.url == "https://slipmat.tailnet.ts.net")
    #expect(access.check == PublicAccess.Check(status: "failed", message: "It timed out"))
  }

  @Test func readsTheOpenInAppLink() throws {
    let url = try #require(
      URL(string: "slipmat://party?url=https%3A%2F%2Fslipmat.tailnet.ts.net%2F&token=abc_123"))
    let link = try #require(PartyLink(url: url))
    #expect(link.baseURL.absoluteString == "https://slipmat.tailnet.ts.net")
    #expect(link.token == "abc_123")
  }

  @Test func keepsTheGuestPortAndAnyPathPrefix() throws {
    let lan = try #require(
      PartyLink(url: URL(string: "slipmat://party?url=http%3A%2F%2F192.168.1.5%3A5545&token=t")!))
    #expect(lan.baseURL.absoluteString == "http://192.168.1.5:5545")
    let proxied = try #require(
      PartyLink(
        url: URL(string: "slipmat://party?token=t&url=https%3A%2F%2Fexample.com%2Fslipmat%2F")!))
    #expect(proxied.baseURL.absoluteString == "https://example.com/slipmat")
  }

  @Test(arguments: [
    "slipmat://party?url=https%3A%2F%2Fexample.com",
    "slipmat://party?url=https%3A%2F%2Fexample.com&token=",
    "slipmat://party?token=t",
    "slipmat://party?url=ftp%3A%2F%2Fexample.com&token=t",
    "slipmat://party?url=javascript%3Aalert(1)&token=t",
    "slipmat://party?url=%2Fparty&token=t",
    "slipmat://preset?url=https%3A%2F%2Fexample.com&token=t",
    "https://party?url=https%3A%2F%2Fexample.com&token=t",
  ])
  func refusesLinksItCantUse(_ string: String) throws {
    #expect(PartyLink(url: try #require(URL(string: string))) == nil)
  }

  @Test func invitesThroughThePublicAddressWhenThereIsOne() {
    let server = URL(string: "http://192.168.1.5:5544")!
    #expect(
      PartyInvite.url(server: server, publicUrl: "https://slipmat.tailnet.ts.net", token: "abc")
        .absoluteString == "https://slipmat.tailnet.ts.net/party/abc")
    #expect(
      PartyInvite.url(server: server, publicUrl: nil, token: "abc").absoluteString
        == "http://192.168.1.5:5544/party/abc")
    // A server from before invite tokens has one party page.
    #expect(
      PartyInvite.url(server: server, publicUrl: nil, token: nil).absoluteString
        == "http://192.168.1.5:5544/party")
  }

  @Test func sendsTheInviteOnTheSocket() throws {
    let api = SlipmatAPI(
      baseURL: URL(string: "https://slipmat.tailnet.ts.net")!, token: nil,
      transport: URLSession.shared, deviceID: "device-1234", inviteToken: "abc")
    let request = api.partyEventsRequest()
    let components = try #require(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
    #expect(components.scheme == "wss")
    #expect(components.queryItems?.first { $0.name == "invite" }?.value == "abc")
    #expect(components.queryItems?.first { $0.name == "device" }?.value == "device-1234")
    #expect(request.value(forHTTPHeaderField: "x-slipmat-invite") == "abc")
    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
  }
}

/// "Open in app" links, on a session that's paired with another server.
extension PartySessionTests {
  var link: PartyLink { PartyLink(baseURL: URL(string: "https://slipmat.tailnet.ts.net")!, token: "tok-1") }

  /// Paired, then sent into the linked party, with the server's first frame in.
  func linkedSession() async throws -> PartySession {
    party.state.party?.inviteToken = "tok-1"
    party.requiredInvite = "tok-1"
    let session = try makeSession()
    session.start()
    #expect(await eventually { events.connections == 1 })
    #expect(session.open(link) == .joining)
    #expect(await eventually { events.connections == 2 })
    events.send(event(party.state))
    #expect(await eventually { session.party != nil })
    return session
  }

  @Test func joinsALinkedPartyAsAGuestWhateverItsPairedTo() async throws {
    let session = try await linkedSession()
    // The server says host (it has no password), but the link makes this device a guest.
    #expect(!session.isHost)
    #expect(session.server?.baseURL == link.baseURL)
    let socket = try #require(events.lastRequest)
    #expect(socket.url?.host() == "slipmat.tailnet.ts.net")
    #expect(socket.url?.query()?.contains("invite=tok-1") == true)
    #expect(socket.value(forHTTPHeaderField: "Authorization") == nil)

    try await session.toggleVote("t2")
    let vote = try #require(party.requests(to: "/api/party/votes").last)
    #expect(vote.url?.host() == "slipmat.tailnet.ts.net")
    #expect(vote.value(forHTTPHeaderField: "x-slipmat-invite") == "tok-1")
    #expect(vote.value(forHTTPHeaderField: "Authorization") == nil)
    session.suspend()
  }

  @Test func followsTheHostToANewLink() async throws {
    let session = try await linkedSession()
    var changed = party.state
    changed.party?.inviteToken = "tok-2"
    party.state = changed
    party.requiredInvite = "tok-2"
    events.send(event(changed))
    #expect(await eventually { session.inviteToken == "tok-2" })
    try await session.toggleVote("t2")
    let vote = try #require(party.requests(to: "/api/party/votes").last)
    #expect(vote.value(forHTTPHeaderField: "x-slipmat-invite") == "tok-2")
    #expect(session.ended == nil)
    session.suspend()
  }

  @Test func saysSoAndStopsWhenTheLinkedPartyEnds() async throws {
    let session = try await linkedSession()
    events.send(#"{"type":"party","state":{"party":null,"isHost":false,"publicUrl":null}}"#)
    events.close()
    #expect(await eventually { session.ended != nil })
    #expect(session.party == nil)
    let connections = events.connections
    let requests = party.requestCount
    try await Task.sleep(for: .milliseconds(150))
    #expect(events.connections == connections)
    #expect(party.requestCount == requests)
    session.suspend()
  }

  @Test func passesOnTheServersWordsWhenTheLinkStopsWorking() async throws {
    events.refuseConnections(true)
    party.requiredInvite = "someone-elses"
    let session = try makeSession()
    session.open(link)
    session.start()
    #expect(
      await eventually {
        session.ended == "This party is over, or the host has changed the invite link"
      })
    let requests = party.requestCount
    try await Task.sleep(for: .milliseconds(150))
    #expect(party.requestCount == requests)
    session.suspend()
  }

  @Test func leavingGoesBackToThePairedServer() async throws {
    let session = try await linkedSession()
    party.requiredInvite = nil
    session.leave()
    #expect(session.link == nil)
    #expect(await eventually { events.connections == 3 })
    events.send(event(party.state))
    #expect(await eventually { session.isHost })
    #expect(session.server?.baseURL == FakeSyncServer.baseURL)
    session.suspend()
  }

  @Test func staysInTheLinkedPartyAfterARestartUntilLeaving() async throws {
    let session = try await linkedSession()
    session.suspend()

    let relaunched = try makeSession()
    #expect(relaunched.link == link)
    relaunched.start()
    #expect(await eventually { events.lastRequest?.url?.host() == "slipmat.tailnet.ts.net" })
    relaunched.leave()
    relaunched.suspend()

    #expect(try makeSession().link == nil)
  }

  @Test func aLinkToThePartyAlreadyShowingChangesNothing() async throws {
    party.state.party?.inviteToken = "tok-1"
    let session = try await startedSession()
    #expect(session.open(link) == .alreadyHere)
    #expect(session.link == nil)
    #expect(session.isHost)
    session.suspend()
  }

  @Test func theHostMakesANewLink() async throws {
    party.state.party?.inviteToken = "tok-1"
    party.state.publicUrl = "https://slipmat.tailnet.ts.net"
    let session = try await startedSession()
    #expect(session.inviteURL?.absoluteString == "https://slipmat.tailnet.ts.net/party/tok-1")
    try await session.resetInvite()
    #expect(session.inviteURL?.absoluteString == "https://slipmat.tailnet.ts.net/party/fresh-token")
    let request = try #require(party.requests(to: "/api/party/invite").first)
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    session.suspend()
  }
}
