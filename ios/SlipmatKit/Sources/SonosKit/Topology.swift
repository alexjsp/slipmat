import Foundation

/// The household's rooms and groups, as `ZoneGroupTopology.GetZoneGroupState` describes them,
/// folded into zones the way the server models them:
///
/// - Bonded satellites and subs (`<Satellite>` elements, or members with `Invisible="1"`) are
///   part of a zone, never a zone of their own.
/// - A stereo pair is one visible member whose `ChannelMapSet` names both devices.
/// - Boosts and Bridges (`IsZoneBridge="1"`) are skipped.
struct Topology: Sendable, Hashable {
  struct ZoneInfo: Sendable, Hashable {
    var id: String
    var name: String
    var baseURL: URL
    var bondedDeviceCount: Int
    var isHomeTheater: Bool
  }

  struct GroupInfo: Sendable, Hashable {
    /// The coordinating zone's id (the group id the app uses).
    var coordinatorZoneID: String
    /// The device that actually coordinates. Usually the zone id itself; for a bonded zone it
    /// can be the partner device.
    var coordinatorDeviceID: String
    var coordinatorURL: URL
    /// Coordinator first, then the rest in name order.
    var memberZoneIDs: [String]
  }

  var zones: [String: ZoneInfo]
  var groups: [GroupInfo]

  func group(containing zoneID: String) -> GroupInfo? {
    groups.first { $0.memberZoneIDs.contains(zoneID) }
  }

  func group(_ coordinatorZoneID: String) -> GroupInfo? {
    groups.first { $0.coordinatorZoneID == coordinatorZoneID }
  }

  /// Every visible speaker, for the location cache.
  var locations: [SpeakerLocation] {
    zones.values.sorted { $0.name < $1.name }.map { SpeakerLocation(uuid: $0.id, baseURL: $0.baseURL) }
  }

  /// Parses the `ZoneGroupState` document (S2's `<ZoneGroupState><ZoneGroups>…` or S1's
  /// `<ZoneGroups>…`). Nil when it isn't one.
  static func parse(_ xml: String) -> Topology? {
    guard let tree = XMLTree.parse(xml) else { return nil }
    let zoneGroups = tree.all("ZoneGroup")
    guard tree.name == "ZoneGroupState" || tree.name == "ZoneGroups" || !zoneGroups.isEmpty
    else { return nil }

    var zones: [String: ZoneInfo] = [:]
    var groups: [GroupInfo] = []

    for zoneGroup in zoneGroups {
      let members = zoneGroup.children("ZoneGroupMember")
      let visible = members.filter {
        $0.attributes["Invisible"] != "1" && $0.attributes["IsZoneBridge"] != "1"
      }
      guard !visible.isEmpty else { continue }

      var zoneForDevice: [String: String] = [:]
      for member in visible {
        guard let uuid = member.attributes["UUID"],
          let location = member.attributes["Location"],
          let baseURL = SonosURL.base(fromLocation: location)
        else { continue }
        let channelMap = member.attributes["ChannelMapSet"]
        let htMap = member.attributes["HTSatChanMapSet"]
        var bonded: Set<String> = [uuid]
        bonded.formUnion(devices(inChannelMap: channelMap))
        bonded.formUnion(devices(inChannelMap: htMap))
        let satellites = member.children("Satellite").compactMap { $0.attributes["UUID"] }
        bonded.formUnion(satellites)
        for device in bonded { zoneForDevice[device] = uuid }

        let isHomeTheater =
          htMap != nil || !satellites.isEmpty || member.attributes["HdmiCecAvailable"] != nil
          || member.attributes["TVConfigurationError"] != nil
        zones[uuid] = ZoneInfo(
          id: uuid, name: member.attributes["ZoneName"] ?? uuid,
          baseURL: baseURL, bondedDeviceCount: bonded.count, isHomeTheater: isHomeTheater)
      }

      // The coordinator can be a bonded partner device; the group belongs to its zone.
      let coordinatorDevice = zoneGroup.attributes["Coordinator"] ?? visible[0].attributes["UUID"] ?? ""
      guard let coordinatorZone = zoneForDevice[coordinatorDevice] ?? visible.first?.attributes["UUID"],
        zones[coordinatorZone] != nil
      else { continue }
      let coordinatorURL =
        members.first { $0.attributes["UUID"] == coordinatorDevice }
        .flatMap { $0.attributes["Location"] }.flatMap(SonosURL.base(fromLocation:))
        ?? zones[coordinatorZone]!.baseURL
      let others = visible.compactMap { $0.attributes["UUID"] }
        .filter { $0 != coordinatorZone && zones[$0] != nil }
        .sorted { (zones[$0]!.name, $0) < (zones[$1]!.name, $1) }
      groups.append(
        GroupInfo(
          coordinatorZoneID: coordinatorZone, coordinatorDeviceID: coordinatorDevice,
          coordinatorURL: coordinatorURL, memberZoneIDs: [coordinatorZone] + others))
    }
    return Topology(zones: zones, groups: groups)
  }

  /// `RINCON_A:LF,LF;RINCON_B:RF,RF` → `[RINCON_A, RINCON_B]`.
  static func devices(inChannelMap map: String?) -> [String] {
    guard let map else { return [] }
    return map.split(separator: ";").compactMap { entry in
      entry.split(separator: ":").first.map(String.init)
    }
  }
}
