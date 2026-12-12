import Foundation
import SonosKit

@testable import SlipmatCore

typealias Zones = FakeSonosHousehold.ZoneID

func source(_ ref: String, _ kind: SourceKind = .sonosPlaylist, label: String? = nil)
  -> PresetSource
{
  PresetSource(kind: kind, ref: ref, label: label ?? ref)
}

func makePreset(
  id: String = "p1", name: String = "Morning",
  zones: [PresetZone] = [
    PresetZone(zoneId: "kitchen", zoneName: "Kitchen", volume: 30, isCoordinator: true),
    PresetZone(zoneId: "bedroom", zoneName: "Bedroom", volume: 20),
  ],
  sources: [PresetSource] = [source("SQ:1", label: "Sunday Morning")],
  rules: [PresetRule] = [], shuffle: Bool = true, repeatAll: Bool = true, dedupe: Bool = true,
  pauseOthers: Bool = false, crossfade: Bool = false, shrink: PresetShrink? = nil,
  position: Int = 0, updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
) -> Preset {
  Preset(
    id: id, name: name, zones: zones, sources: sources, rules: rules, shuffle: shuffle,
    repeatAll: repeatAll, dedupe: dedupe, pauseOthers: pauseOthers, crossfade: crossfade,
    shrink: shrink, position: position, createdAt: Date(timeIntervalSince1970: 1_600_000_000),
    updatedAt: updatedAt)
}

func temporaryDirectory() -> URL {
  let url = FileManager.default.temporaryDirectory.appending(path: "slipmat-tests-\(UUID().uuidString)")
  try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  return url
}

/// A clock tests can move by hand.
final class TestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: Date

  init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }

  var now: Date { lock.withLock { current } }
  func advance(_ seconds: TimeInterval) { lock.withLock { current += seconds } }
  var function: @Sendable () -> Date { { [self] in now } }
}
