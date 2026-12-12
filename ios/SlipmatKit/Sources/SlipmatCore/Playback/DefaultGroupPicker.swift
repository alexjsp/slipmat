import Foundation
import SonosKit

/// Remembers the last zone the app controlled, so the home screen can return to its group. A zone
/// rather than a group id, because groups come and go and a zone's group is what was meant.
/// `UserDefaults` is documented as thread-safe; it just isn't annotated `Sendable`.
public struct LastGroupMemory: @unchecked Sendable {
  private let defaults: UserDefaults
  private let key: String

  public init(defaults: UserDefaults = .standard, key: String = "slipmat.lastControlledZoneID") {
    self.defaults = defaults
    self.key = key
  }

  public var zoneID: String? { defaults.string(forKey: key) }

  /// Call whenever the user controls a group. Pass the group's coordinator id (any member works).
  public func remember(_ zoneID: String) { defaults.set(zoneID, forKey: key) }

  public func forget() { defaults.removeObject(forKey: key) }
}

/// Which group the home screen opens on.
public enum DefaultGroupPicker {
  /// - Exactly one group playing music: that one. TV and line-in audio aren't music, so a
  ///   soundbar on the telly doesn't stop the app landing on the kitchen's playlist.
  /// - Otherwise the group now holding the last-controlled zone, as long as it's playing or
  ///   nothing else is. If several groups are playing and it isn't one of them, nil.
  /// - No last-controlled zone, or it has gone: nil.
  ///
  /// Nil means "show the room picker".
  public static func pick(snapshot: HouseholdSnapshot, lastGroupZoneID: String?) -> String? {
    let playing = snapshot.playingGroups.filter { $0.playbackKind != .tv && $0.playbackKind != .lineIn }
    if playing.count == 1 { return playing[0].id }
    guard let lastGroupZoneID, let group = snapshot.group(containing: lastGroupZoneID) else {
      return nil
    }
    if playing.isEmpty || playing.contains(where: { $0.id == group.id }) { return group.id }
    return nil
  }
}
