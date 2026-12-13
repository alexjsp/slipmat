import Foundation
import SonosKit

/// What the household looked like when the app last went to the background, so the next launch
/// can draw the speakers and the playing track at once while the live state is read.
struct LastHouseholdState: Codable {
  var householdID: String?
  var zones: [Zone]
  var groups: [SonosKit.Group]
  var selectedZoneID: String?

  private static var file: URL { URL.cachesDirectory.appending(path: "last-household.json") }

  static func load() -> LastHouseholdState? {
    guard let data = try? Data(contentsOf: file) else { return nil }
    return try? JSONDecoder().decode(LastHouseholdState.self, from: data)
  }

  static func save(_ snapshot: HouseholdSnapshot, selectedZoneID: String?) {
    guard snapshot.ready, !snapshot.groups.isEmpty else { return }
    let state = LastHouseholdState(
      householdID: snapshot.householdID, zones: snapshot.zones, groups: snapshot.groups,
      selectedZoneID: selectedZoneID)
    guard let data = try? JSONEncoder().encode(state) else { return }
    try? data.write(to: file, options: .atomic)
  }

  /// A snapshot to show until the speakers answer. Positions carry on from where they were rather
  /// than from when they were saved, or a track playing then would show as long finished.
  var placeholder: HouseholdSnapshot {
    let now = Date.now
    let groups = groups.map { group in
      var group = group
      group.position = group.position(at: group.positionUpdatedAt)
      group.positionUpdatedAt = now
      return group
    }
    return HouseholdSnapshot(householdID: householdID, zones: zones, groups: groups, ready: true)
  }
}
