import Foundation
import SonosKit

/// Builds the household the app (or a Control Center control) talks to, seeded with the speakers
/// seen last time so the first snapshot doesn't have to wait for Bonjour.
enum HouseholdFactory {
  private static let locationsKey = "knownSpeakerLocations"
  private static let manualHostKey = "manualSpeakerHost"

  /// `subscribesToEvents: false` is for one-shot work (intents, controls): it reads state by
  /// polling rather than leaving GENA subscriptions on the speakers for a process that's about to die.
  static func make(subscribesToEvents: Bool = true) -> any SonosHousehold {
    if AppGroup.usesFakeHousehold { return FakeSonosHousehold.demo() }
    return RealSonosHousehold(
      knownLocations: knownLocations, seedHosts: manualHost.map { [$0] } ?? [],
      subscribesToEvents: subscribesToEvents)
  }

  private static var knownLocations: [SpeakerLocation] {
    guard let data = AppGroup.defaults.data(forKey: locationsKey) else { return [] }
    return (try? JSONDecoder().decode([SpeakerLocation].self, from: data)) ?? []
  }

  /// Remember where the speakers are for next launch.
  static func remember(_ household: any SonosHousehold) {
    guard let real = household as? RealSonosHousehold else { return }
    let locations = real.knownLocations
    guard !locations.isEmpty, locations != knownLocations,
      let data = try? JSONEncoder().encode(locations)
    else { return }
    AppGroup.defaults.set(data, forKey: locationsKey)
  }

  static var manualHost: String? {
    get { AppGroup.defaults.string(forKey: manualHostKey) }
    set { AppGroup.defaults.set(newValue?.isEmpty == false ? newValue : nil, forKey: manualHostKey) }
  }
}
