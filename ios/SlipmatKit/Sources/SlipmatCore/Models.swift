import Foundation

// Swift mirrors of `packages/shared/src/{presets,sources,rules,blocklist}.ts`. Field names match
// the JSON the server sends, so these encode and decode against the sync API directly.

public enum SourceKind: String, Codable, Sendable, CaseIterable {
  case sonosPlaylist = "sonos_playlist"  // SQ:n
  case sonosFavorite = "sonos_favorite"  // FV:2/…
  case libraryContainer = "library_container"  // A:ALBUM/…, A:ARTIST/…, A:GENRE/…
  case serviceURL = "service_url"  // pasted Spotify / Apple Music URL, or spotify: / apple: ref
  case rawURI = "raw_uri"
}

/// Where a preset's music comes from. `id` is local only; the server regenerates child ids.
public struct PresetSource: Codable, Sendable, Hashable, Identifiable {
  public var id: UUID
  public var kind: SourceKind
  /// Object id, service URI or pasted URL, interpreted per `kind`.
  public var ref: String
  public var label: String

  public init(id: UUID = UUID(), kind: SourceKind, ref: String, label: String) {
    self.id = id
    self.kind = kind
    self.ref = ref
    self.label = label
  }

  enum CodingKeys: String, CodingKey { case kind, ref, label }
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = UUID()
    kind = try c.decode(SourceKind.self, forKey: .kind)
    ref = try c.decode(String.self, forKey: .ref)
    label = try c.decode(String.self, forKey: .label)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(kind, forKey: .kind)
    try c.encode(ref, forKey: .ref)
    try c.encode(label, forKey: .label)
  }

  /// Rule effects reference sources by kind + ref; equal keys are the same music.
  public var key: String { "\(kind.rawValue):\(ref)" }
}

public struct PresetZone: Codable, Sendable, Hashable, Identifiable {
  public var zoneId: String
  /// Captured at save time so a preset still reads sensibly if a room vanishes.
  public var zoneName: String
  public var volume: Int
  public var isCoordinator: Bool
  public var id: String { zoneId }

  public init(zoneId: String, zoneName: String, volume: Int, isCoordinator: Bool = false) {
    self.zoneId = zoneId
    self.zoneName = zoneName
    self.volume = volume
    self.isCoordinator = isCoordinator
  }
}

/// Wind-down: after `afterMinutes`, drop to `keepZoneIds`. Needs a server to run the timer.
public struct PresetShrink: Codable, Sendable, Hashable {
  public var afterMinutes: Int
  public var keepZoneIds: [String]

  public init(afterMinutes: Int, keepZoneIds: [String]) {
    self.afterMinutes = afterMinutes
    self.keepZoneIds = keepZoneIds
  }
}

public struct RuleCondition: Codable, Sendable, Hashable {
  public struct DateRange: Codable, Sendable, Hashable {
    /// `MM-DD`
    public var from: String
    public var to: String
    public init(from: String, to: String) {
      self.from = from
      self.to = to
    }
  }
  public struct TimeRange: Codable, Sendable, Hashable {
    /// `HH:MM`, 24-hour
    public var from: String
    public var to: String
    public init(from: String, to: String) {
      self.from = from
      self.to = to
    }
  }

  /// 0 = Sunday … 6 = Saturday. Empty or nil means any day.
  public var daysOfWeek: [Int]?
  /// 1 = January … 12 = December.
  public var months: [Int]?
  public var dateRange: DateRange?
  public var timeOfDay: TimeRange?

  public init(
    daysOfWeek: [Int]? = nil, months: [Int]? = nil, dateRange: DateRange? = nil,
    timeOfDay: TimeRange? = nil
  ) {
    self.daysOfWeek = daysOfWeek
    self.months = months
    self.dateRange = dateRange
    self.timeOfDay = timeOfDay
  }

  public var isUnconditional: Bool {
    (daysOfWeek ?? []).isEmpty && (months ?? []).isEmpty && dateRange == nil && timeOfDay == nil
  }
}

public struct Rotation: Codable, Sendable, Hashable {
  public enum Period: String, Codable, Sendable { case day, week }
  public var sources: [PresetSource]
  public var period: Period

  public init(sources: [PresetSource], period: Period = .day) {
    self.sources = sources
    self.period = period
  }
}

public struct RuleEffect: Codable, Sendable, Hashable {
  public var addSources: [PresetSource]?
  public var replaceSources: [PresetSource]?
  public var rotateSources: Rotation?
  public var volumeDelta: Int?
  /// Wins over `volumeDelta` when both are set.
  public var volumeAbsolute: Int?
  public var shuffle: Bool?
  public var repeatAll: Bool?
  public var crossfade: Bool?
  public var pauseOthers: Bool?

  public init(
    addSources: [PresetSource]? = nil, replaceSources: [PresetSource]? = nil,
    rotateSources: Rotation? = nil, volumeDelta: Int? = nil, volumeAbsolute: Int? = nil,
    shuffle: Bool? = nil, repeatAll: Bool? = nil, crossfade: Bool? = nil, pauseOthers: Bool? = nil
  ) {
    self.addSources = addSources
    self.replaceSources = replaceSources
    self.rotateSources = rotateSources
    self.volumeDelta = volumeDelta
    self.volumeAbsolute = volumeAbsolute
    self.shuffle = shuffle
    self.repeatAll = repeatAll
    self.crossfade = crossfade
    self.pauseOthers = pauseOthers
  }
}

public struct PresetRule: Codable, Sendable, Hashable, Identifiable {
  /// Local only; the server regenerates rule ids on every save.
  public var id: UUID
  public var label: String
  public var enabled: Bool
  public var condition: RuleCondition
  public var effect: RuleEffect

  public init(
    id: UUID = UUID(), label: String, enabled: Bool = true, condition: RuleCondition = .init(),
    effect: RuleEffect = .init()
  ) {
    self.id = id
    self.label = label
    self.enabled = enabled
    self.condition = condition
    self.effect = effect
  }

  enum CodingKeys: String, CodingKey { case label, enabled, condition, effect }
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = UUID()
    label = try c.decode(String.self, forKey: .label)
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    condition = try c.decode(RuleCondition.self, forKey: .condition)
    effect = try c.decode(RuleEffect.self, forKey: .effect)
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(label, forKey: .label)
    try c.encode(enabled, forKey: .enabled)
    try c.encode(condition, forKey: .condition)
    try c.encode(effect, forKey: .effect)
  }
}

public struct Preset: Codable, Sendable, Hashable, Identifiable {
  public var id: String
  public var name: String
  /// Lucide icon name on the web; mapped to an SF Symbol for display.
  public var icon: String?
  /// `#rrggbb` or a named colour.
  public var color: String?
  public var zones: [PresetZone]
  public var sources: [PresetSource]
  public var rules: [PresetRule]
  public var shuffle: Bool
  public var repeatAll: Bool
  public var dedupe: Bool
  public var pauseOthers: Bool
  public var crossfade: Bool
  public var shrink: PresetShrink?
  /// Server-only; carried so a push doesn't clear it.
  public var homekitEnabled: Bool
  /// Playing it starts a party: guests vote on the queue and add songs. Only the server runs
  /// parties, so a preset with this on always starts through the server.
  public var partyMode: Bool
  /// Party guests' search leaves out explicit songs.
  public var partyHideExplicit: Bool
  public var position: Int
  public var createdAt: Date
  public var updatedAt: Date

  public init(
    id: String = UUID().uuidString.lowercased(), name: String, icon: String? = nil,
    color: String? = nil, zones: [PresetZone], sources: [PresetSource] = [],
    rules: [PresetRule] = [], shuffle: Bool = true, repeatAll: Bool = true, dedupe: Bool = true,
    pauseOthers: Bool = false, crossfade: Bool = false, shrink: PresetShrink? = nil,
    homekitEnabled: Bool = false, partyMode: Bool = false, partyHideExplicit: Bool = false,
    position: Int = 0, createdAt: Date = .now, updatedAt: Date = .now
  ) {
    self.id = id
    self.name = name
    self.icon = icon
    self.color = color
    self.zones = zones
    self.sources = sources
    self.rules = rules
    self.shuffle = shuffle
    self.repeatAll = repeatAll
    self.dedupe = dedupe
    self.pauseOthers = pauseOthers
    self.crossfade = crossfade
    self.shrink = shrink
    self.homekitEnabled = homekitEnabled
    self.partyMode = partyMode
    self.partyHideExplicit = partyHideExplicit
    self.position = position
    self.createdAt = createdAt
    self.updatedAt = updatedAt
  }

  enum CodingKeys: String, CodingKey {
    case id, name, icon, color, zones, sources, rules, shuffle, repeatAll, dedupe, pauseOthers,
      crossfade, shrink, homekitEnabled, partyMode, partyHideExplicit, position, createdAt,
      updatedAt
  }
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    name = try c.decode(String.self, forKey: .name)
    icon = try c.decodeIfPresent(String.self, forKey: .icon)
    color = try c.decodeIfPresent(String.self, forKey: .color)
    zones = try c.decode([PresetZone].self, forKey: .zones)
    sources = try c.decodeIfPresent([PresetSource].self, forKey: .sources) ?? []
    rules = try c.decodeIfPresent([PresetRule].self, forKey: .rules) ?? []
    shuffle = try c.decodeIfPresent(Bool.self, forKey: .shuffle) ?? true
    repeatAll = try c.decodeIfPresent(Bool.self, forKey: .repeatAll) ?? true
    dedupe = try c.decodeIfPresent(Bool.self, forKey: .dedupe) ?? true
    pauseOthers = try c.decodeIfPresent(Bool.self, forKey: .pauseOthers) ?? false
    crossfade = try c.decodeIfPresent(Bool.self, forKey: .crossfade) ?? false
    shrink = try c.decodeIfPresent(PresetShrink.self, forKey: .shrink)
    homekitEnabled = try c.decodeIfPresent(Bool.self, forKey: .homekitEnabled) ?? false
    partyMode = try c.decodeIfPresent(Bool.self, forKey: .partyMode) ?? false
    partyHideExplicit = try c.decodeIfPresent(Bool.self, forKey: .partyHideExplicit) ?? false
    position = try c.decodeIfPresent(Int.self, forKey: .position) ?? 0
    createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? .now
    updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? .now
  }

  /// The zone that holds the queue: the explicit coordinator, else the first.
  public var coordinatorZone: PresetZone? { zones.first(where: \.isCoordinator) ?? zones.first }

  /// Wind-down runs on a timer, which only a server can keep, and a party only begins when the
  /// server itself starts the preset.
  public var requiresServer: Bool { shrink != nil || partyMode }
}

public enum BlockField: String, Codable, Sendable, CaseIterable { case any, title, artist, album }
public enum BlockMatch: String, Codable, Sendable, CaseIterable {
  case `is`, begins, ends, contains, matches
}

public struct BlockRule: Codable, Sendable, Hashable, Identifiable {
  public var id: UUID
  public var field: BlockField
  public var match: BlockMatch
  public var pattern: String
  public var enabled: Bool

  public init(
    id: UUID = UUID(), field: BlockField = .any, match: BlockMatch = .contains, pattern: String,
    enabled: Bool = true
  ) {
    self.id = id
    self.field = field
    self.match = match
    self.pattern = pattern
    self.enabled = enabled
  }

  enum CodingKeys: String, CodingKey { case field, match, pattern, enabled }
  public init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = UUID()
    field = try c.decodeIfPresent(BlockField.self, forKey: .field) ?? .any
    match = try c.decodeIfPresent(BlockMatch.self, forKey: .match) ?? .contains
    pattern = try c.decode(String.self, forKey: .pattern)
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
  }
  public func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(field, forKey: .field)
    try c.encode(match, forKey: .match)
    try c.encode(pattern, forKey: .pattern)
    try c.encode(enabled, forKey: .enabled)
  }
}

/// What a preset would actually do once its rules have been applied.
public struct EffectivePreset: Sendable, Hashable {
  public var sources: [PresetSource]
  public var zoneVolumes: [String: Int]
  public var shuffle: Bool
  public var repeatAll: Bool
  public var crossfade: Bool
  public var pauseOthers: Bool
  public var appliedRuleLabels: [String]

  public init(
    sources: [PresetSource], zoneVolumes: [String: Int], shuffle: Bool, repeatAll: Bool,
    crossfade: Bool, pauseOthers: Bool, appliedRuleLabels: [String]
  ) {
    self.sources = sources
    self.zoneVolumes = zoneVolumes
    self.shuffle = shuffle
    self.repeatAll = repeatAll
    self.crossfade = crossfade
    self.pauseOthers = pauseOthers
    self.appliedRuleLabels = appliedRuleLabels
  }
}

extension Date {
  /// The server's `toISOString()` form: UTC, millisecond precision, e.g. `2026-12-12T17:21:37.262Z`.
  ///
  /// Built by hand from a whole number of milliseconds because `ISO8601FormatStyle` truncates the
  /// fraction of a binary floating-point time, so `.008` could come out as `.007` and a timestamp
  /// would not survive its own round trip, which last-writer-wins comparisons depend on.
  public var slipmatISOString: String {
    let milliseconds = Int64((timeIntervalSince1970 * 1000).rounded())
    let seconds = Int64((Double(milliseconds) / 1000).rounded(.down))
    let fraction = milliseconds - seconds * 1000
    let whole = Date(timeIntervalSince1970: Double(seconds)).formatted(Date.ISO8601FormatStyle())
    // `whole` ends in "Z"; the fraction goes before it.
    return String(whole.dropLast()) + "." + String(format: "%03lld", fraction) + "Z"
  }

  /// Parses `toISOString()` output, with or without the fractional seconds. Any fraction is kept
  /// to the millisecond.
  public init?(slipmatISOString string: String) {
    var text = string
    var milliseconds: Int64 = 0
    if let dot = text.firstIndex(of: ".") {
      let digits = text[text.index(after: dot)...].prefix { $0.isASCII && $0.isNumber }
      guard !digits.isEmpty else { return nil }
      let padded = String((digits + "000").prefix(3))
      milliseconds = Int64(padded) ?? 0
      text.removeSubrange(dot..<text.index(dot, offsetBy: digits.count + 1))
    }
    guard let base = try? Date.ISO8601FormatStyle().parse(text) else { return nil }
    let seconds = Int64(base.timeIntervalSince1970.rounded(.down))
    self = Date(timeIntervalSince1970: Double(seconds * 1000 + milliseconds) / 1000)
  }

  /// Rounded down to the millisecond, which is all a timestamp keeps once it has been through
  /// JSON. Stamp edits with this so a local copy compares equal to its round-tripped self.
  public var truncatedToMilliseconds: Date {
    Date(timeIntervalSince1970: (timeIntervalSince1970 * 1000).rounded(.down) / 1000)
  }
}

extension JSONEncoder {
  /// ISO-8601 with fractional seconds, like the server's `toISOString()`.
  public static var slipmat: JSONEncoder {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .custom { date, encoder in
      var c = encoder.singleValueContainer()
      try c.encode(date.slipmatISOString)
    }
    return e
  }
}

extension JSONDecoder {
  public static var slipmat: JSONDecoder {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .custom { decoder in
      let c = try decoder.singleValueContainer()
      let s = try c.decode(String.self)
      guard let date = Date(slipmatISOString: s) else {
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "Bad date \(s)")
      }
      return date
    }
    return d
  }
}
