import Foundation
import SonosKit
import Testing

@testable import SlipmatCore

@Suite struct PresetValidationTests {
  @Test func acceptsAnOrdinaryPreset() {
    #expect(PresetValidation.problems(makePreset()).isEmpty)
  }

  @Test func needsANameAndARoom() {
    let problems = PresetValidation.problems(makePreset(name: " ", zones: []))
    #expect(problems.contains("Give the preset a name"))
    #expect(problems.contains("Choose at least one room"))
  }

  @Test func needsSomethingToPlay() {
    #expect(
      PresetValidation.problems(makePreset(sources: [])) == [PresetValidation.nothingToPlayMessage])
    let rotation = PresetRule(
      label: "Rotate", effect: .init(rotateSources: Rotation(sources: [source("SQ:1")])))
    #expect(PresetValidation.problems(makePreset(sources: [], rules: [rotation])).isEmpty)
  }

  @Test func checksRuleFormats() {
    let bad = PresetRule(
      label: "Late",
      condition: .init(dateRange: .init(from: "13-01", to: "12-31"), timeOfDay: .init(from: "24:00", to: "5:00")),
      effect: .init(volumeAbsolute: 120))
    let problems = PresetValidation.problems(makePreset(rules: [bad]))
    #expect(problems.contains("“Late”: use HH:MM, 24-hour, for times"))
    #expect(problems.contains("“Late”: use MM-DD for dates"))
    #expect(problems.contains("“Late”: a volume must be between 0 and 100"))
  }

  @Test func windDownMustKeepTheCoordinatorAndDropSomething() {
    let dropsCoordinator = makePreset(shrink: PresetShrink(afterMinutes: 30, keepZoneIds: ["bedroom"]))
    #expect(
      PresetValidation.problems(dropsCoordinator)
        == ["The speaker holding the queue has to be one of the ones you keep"])
    let keepsAll = makePreset(shrink: PresetShrink(afterMinutes: 30, keepZoneIds: ["kitchen", "bedroom"]))
    #expect(
      PresetValidation.problems(keepsAll)
        == ["Keep fewer speakers than the preset starts with, or there is nothing to drop"])
    let stranger = makePreset(shrink: PresetShrink(afterMinutes: 30, keepZoneIds: ["attic"]))
    #expect(PresetValidation.problems(stranger) == ["Keep only speakers this preset uses"])
    let fine = makePreset(shrink: PresetShrink(afterMinutes: 30, keepZoneIds: ["kitchen"]))
    #expect(PresetValidation.problems(fine).isEmpty)
  }
}

@Suite struct BlocklistMatcherTests {
  let track = Track(
    uri: "x", title: "Last Christmas", artist: "Wham!", album: "Music from the Edge of Heaven")

  func blocks(_ rules: [BlockRule], _ candidate: Track? = nil) -> Bool {
    BlocklistMatcher.blocks(candidate ?? track, rules: rules)
  }

  @Test func matchesPlainTextAnywhereIgnoringCase() {
    #expect(blocks([BlockRule(pattern: "christmas")]))
    #expect(blocks([BlockRule(pattern: "WHAM")]))
    #expect(blocks([BlockRule(pattern: "edge of heaven")]))
    #expect(!blocks([BlockRule(pattern: "jazz")]))
  }

  @Test func confinesARuleToItsField() {
    #expect(!blocks([BlockRule(field: .artist, pattern: "christmas")]))
    #expect(blocks([BlockRule(field: .title, pattern: "christmas")]))
  }

  @Test func isMatchesTheWholeField() {
    #expect(blocks([BlockRule(field: .artist, match: .is, pattern: "wham!")]))
    #expect(!blocks([BlockRule(field: .artist, match: .is, pattern: "Wham")]))
  }

  @Test func anchorsBeginsAndEndsIgnoringPadding() {
    let padded = Track(uri: "x", title: "  Last Christmas ")
    #expect(blocks([BlockRule(field: .title, match: .begins, pattern: "last chr")], padded))
    #expect(blocks([BlockRule(field: .title, match: .ends, pattern: "Christmas")], padded))
    #expect(!blocks([BlockRule(field: .title, match: .begins, pattern: "Christmas")]))
    #expect(!blocks([BlockRule(field: .title, match: .ends, pattern: "Last")]))
  }

  @Test func treatsMatchesAsARegularExpression() {
    #expect(blocks([BlockRule(match: .matches, pattern: #"^last\b"#)]))
    #expect(!blocks([BlockRule(match: .matches, pattern: "^christmas")]))
  }

  @Test func dropsAnInvalidExpressionAndKeepsTheRest() {
    #expect(!blocks([BlockRule(match: .matches, pattern: "([unclosed")]))
    #expect(blocks([BlockRule(match: .matches, pattern: "([unclosed"), BlockRule(pattern: "wham")]))
  }

  @Test func ignoresDisabledRulesAndMissingFields() {
    #expect(!blocks([BlockRule(pattern: "christmas", enabled: false)]))
    let unknown = Track(uri: "x", title: "Untitled")
    #expect(!blocks([BlockRule(field: .artist, pattern: "a")], unknown))
    #expect(!blocks([BlockRule(field: .album, pattern: "")], unknown))
  }
}

@Suite struct ServiceURLParserTests {
  @Test func parsesSpotifyLinks() {
    let playlist = ServiceURLParser.parse("https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M")
    #expect(playlist == ServiceRef(service: .spotify, kind: .playlist, id: "37i9dQZF1DXcBWIGoYBM5M"))
    #expect(playlist?.uri == "spotify:playlist:37i9dQZF1DXcBWIGoYBM5M")

    let album = ServiceURLParser.parse(
      "https://open.spotify.com/album/4uLU6hMCjMI75M1A2tKUQC?si=abc123&utm_source=copy-link")
    #expect(album?.kind == .album)
    #expect(album?.id == "4uLU6hMCjMI75M1A2tKUQC")

    #expect(ServiceURLParser.parse("https://open.spotify.com/intl-de/track/4uLU6hMCjMI75M1A2tKUQC")?.kind == .track)
    #expect(ServiceURLParser.parse("spotify:playlist:37i9dQZF1DXcBWIGoYBM5M")?.kind == .playlist)
    #expect(ServiceURLParser.parse("open.spotify.com/artist/4uLU6hMCjMI75M1A2tKUQC")?.kind == .artist)
  }

  @Test func parsesAppleMusicLinks() {
    let album = ServiceURLParser.parse("https://music.apple.com/gb/album/windowlicker-ep/1440826303")
    #expect(
      album == ServiceRef(service: .appleMusic, kind: .album, id: "1440826303", storefront: "gb"))
    #expect(album?.uri == "apple:album:1440826303")
    #expect(
      ServiceURLParser.parse("https://music.apple.com/gb/playlist/chill-mix/pl.u-abc123")?.id
        == "pl.u-abc123")
    let song = ServiceURLParser.parse("https://music.apple.com/gb/album/windowlicker/1440826303?i=1440826305")
    #expect(song?.kind == .track)
    #expect(song?.id == "1440826305")
  }

  @Test(arguments: [
    "", "not a url", "https://example.com/playlist/123", "https://open.spotify.com/playlist",
    "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
    "https://open.spotify.com/episode/512ojhOuo1ktJprKbVcKyQ",
  ])
  func rejectsAnythingElse(_ input: String) {
    #expect(ServiceURLParser.parse(input) == nil)
  }
}

@Suite struct DateCodingTests {
  @Test func roundTripsTheServersFormatExactly() throws {
    let text = "2026-12-12T17:21:37.262Z"
    let date = try #require(Date(slipmatISOString: text))
    #expect(date.slipmatISOString == text)
    #expect(Date(slipmatISOString: "2026-12-12T17:21:37Z")?.slipmatISOString == "2026-12-12T17:21:37.000Z")
  }

  @Test func aTruncatedStampSurvivesJSON() throws {
    for offset in stride(from: 0.0, to: 2.0, by: 0.0137) {
      let stamp = Date(timeIntervalSince1970: 1_797_096_097 + offset).truncatedToMilliseconds
      let data = try JSONEncoder.slipmat.encode([stamp])
      #expect(try JSONDecoder.slipmat.decode([Date].self, from: data) == [stamp])
    }
  }

  @Test func decodesAServerSyncPreset() throws {
    let json = """
      {"id":"p1","name":"Bedtime","icon":null,"color":"#ff0000","webhookToken":"t",
       "zones":[{"zoneId":"b","zoneName":"Bedroom","volume":12,"isCoordinator":true}],
       "sources":[{"id":"s1","kind":"sonos_playlist","ref":"SQ:1","label":"Calm","position":0}],
       "rules":[{"label":"Late","enabled":true,"condition":{"timeOfDay":{"from":"21:00","to":"05:00"}},"effect":{"volumeDelta":-5}}],
       "shuffle":false,"repeatAll":true,"dedupe":true,"pauseOthers":false,"crossfade":false,
       "shrink":null,"homekitEnabled":true,"partyMode":true,"partyHideExplicit":true,"position":3,
       "createdAt":"2026-01-01T00:00:00.000Z","updatedAt":"2026-12-12T17:21:37.262Z"}
      """
    let preset = try JSONDecoder.slipmat.decode(Preset.self, from: Data(json.utf8))
    #expect(preset.icon == nil)
    #expect(preset.sources.map(\.ref) == ["SQ:1"])
    #expect(preset.rules.first?.effect.volumeDelta == -5)
    #expect(preset.homekitEnabled)
    #expect(preset.partyMode && preset.partyHideExplicit)
    #expect(preset.requiresServer)
    #expect(preset.updatedAt.slipmatISOString == "2026-12-12T17:21:37.262Z")
  }

  @Test func aPresetFromBeforePartiesIsNotOne() throws {
    let json = """
      {"id":"p1","name":"Bedtime","zones":[{"zoneId":"b","zoneName":"Bedroom","volume":12,"isCoordinator":true}]}
      """
    let preset = try JSONDecoder.slipmat.decode(Preset.self, from: Data(json.utf8))
    #expect(!preset.partyMode && !preset.partyHideExplicit)
    #expect(!preset.requiresServer)
  }
}
