import Foundation

/// Local wall-clock fields a rule is judged against, in the household's time zone.
/// A port of `Clock` in `packages/server/src/presets/rules.ts`.
public struct RuleClock: Sendable, Hashable {
  /// 0 = Sunday … 6 = Saturday.
  public var dayOfWeek: Int
  /// 1–12.
  public var month: Int
  /// 1–31.
  public var day: Int
  /// Minutes since local midnight.
  public var minutes: Int
  /// Whole local days since 1970-01-01. Rotations step on this, so a month boundary doesn't
  /// repeat a pick the way day-of-month would.
  public var epochDay: Int

  public init(dayOfWeek: Int, month: Int, day: Int, minutes: Int, epochDay: Int) {
    self.dayOfWeek = dayOfWeek
    self.month = month
    self.day = day
    self.minutes = minutes
    self.epochDay = epochDay
  }

  public init(date: Date, timeZone: TimeZone) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let parts = calendar.dateComponents([.year, .month, .day, .weekday, .hour, .minute], from: date)
    let year = parts.year ?? 1970
    let month = parts.month ?? 1
    let day = parts.day ?? 1

    // Counted through UTC purely as calendar arithmetic: these are the local date's fields, so
    // the result is a local day number, not a UTC one.
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(identifier: "UTC")!
    let midnight = utc.date(from: DateComponents(year: year, month: month, day: day)) ?? date
    let epochDay = Int((midnight.timeIntervalSince1970 / 86_400).rounded(.down))

    self.init(
      dayOfWeek: (parts.weekday ?? 1) - 1,
      month: month,
      day: day,
      minutes: (parts.hour ?? 0) * 60 + (parts.minute ?? 0),
      epochDay: epochDay
    )
  }
}

/// Rule evaluation, ported from `packages/server/src/presets/rules.ts` and
/// `packages/shared/src/rules.ts`. Pure: the same preset, rules and clock always give the same
/// answer, so the editor can preview "what would this do right now?" without a speaker.
public enum RulesEngine {
  /// Apply every matching enabled rule, in order, to a working copy of the preset.
  ///
  /// All matches apply rather than first-match-wins, so "December" and "Thursday" compose;
  /// `replaceSources` is there for when override semantics are wanted.
  public static func evaluate(_ preset: Preset, at date: Date, timeZone: TimeZone)
    -> EffectivePreset
  {
    evaluate(preset, clock: RuleClock(date: date, timeZone: timeZone))
  }

  public static func evaluate(_ preset: Preset, clock: RuleClock) -> EffectivePreset {
    var sources = preset.sources
    var volumes = Dictionary(
      preset.zones.map { ($0.zoneId, $0.volume) }, uniquingKeysWith: { first, _ in first })
    var shuffle = preset.shuffle
    var repeatAll = preset.repeatAll
    var crossfade = preset.crossfade
    var pauseOthers = preset.pauseOthers
    var applied: [String] = []

    for rule in preset.rules where rule.enabled && conditionMatches(rule.condition, clock: clock) {
      let effect = rule.effect
      if let replace = effect.replaceSources { sources = replace }
      if let add = effect.addSources { sources += add }
      if let rotation = effect.rotateSources, let pick = rotationPick(rotation, clock: clock) {
        sources.append(pick)
      }
      if let absolute = effect.volumeAbsolute {
        for key in volumes.keys { volumes[key] = clampVolume(absolute) }
      } else if let delta = effect.volumeDelta {
        for (key, value) in volumes { volumes[key] = clampVolume(value + delta) }
      }
      if let value = effect.shuffle { shuffle = value }
      if let value = effect.repeatAll { repeatAll = value }
      if let value = effect.crossfade { crossfade = value }
      if let value = effect.pauseOthers { pauseOthers = value }
      applied.append(rule.label)
    }

    // Two rules can contribute the same playlist; queueing it twice would skew the shuffle.
    var seen = Set<String>()
    sources = sources.filter { seen.insert($0.key).inserted }

    return EffectivePreset(
      sources: sources, zoneVolumes: volumes, shuffle: shuffle, repeatAll: repeatAll,
      crossfade: crossfade, pauseOthers: pauseOthers, appliedRuleLabels: applied)
  }

  /// Every clause the condition sets has to hold. Time and date windows are inclusive and wrap
  /// when `from` is after `to` ("21:00–05:00", "12-20 to 01-05").
  public static func conditionMatches(_ condition: RuleCondition, clock: RuleClock) -> Bool {
    if let days = condition.daysOfWeek, !days.isEmpty, !days.contains(clock.dayOfWeek) {
      return false
    }
    if let months = condition.months, !months.isEmpty, !months.contains(clock.month) {
      return false
    }
    if let range = condition.dateRange {
      guard let from = monthDayOrdinal(range.from), let to = monthDayOrdinal(range.to),
        inWrappingRange(clock.month * 100 + clock.day, from: from, to: to)
      else { return false }
    }
    if let range = condition.timeOfDay {
      guard let from = minutesOfDay(range.from), let to = minutesOfDay(range.to),
        inWrappingRange(clock.minutes, from: from, to: to)
      else { return false }
    }
    return true
  }

  /// Which entry of a rotation today lands on. Weekly rotations turn over on a Monday (epoch day
  /// 0 was a Thursday, hence the shift of three).
  public static func rotationPick(_ rotation: Rotation, clock: RuleClock) -> PresetSource? {
    let count = rotation.sources.count
    guard count > 0 else { return nil }
    let step: Int
    switch rotation.period {
    case .day: step = clock.epochDay
    case .week: step = Int((Double(clock.epochDay + 3) / 7).rounded(.down))
    }
    return rotation.sources[((step % count) + count) % count]
  }

  /// Will these rules put something in the queue on every day of the year? What lets a preset
  /// have no sources of its own.
  public static func guaranteesASource(_ rules: [PresetRule]) -> Bool {
    // An empty replace is "play nothing" and can sit behind any condition, so nothing downstream
    // of it is guaranteed.
    if rules.contains(where: { $0.enabled && $0.effect.replaceSources?.isEmpty == true }) {
      return false
    }
    return rules.contains { rule in
      guard rule.enabled, rule.condition.isUnconditional else { return false }
      let effect = rule.effect
      return !(effect.addSources ?? []).isEmpty || !(effect.replaceSources ?? []).isEmpty
        || !(effect.rotateSources?.sources ?? []).isEmpty
    }
  }

  /// Every source these rules could ever contribute, in order, without repeats.
  public static func sourcesFromRules(_ rules: [PresetRule]) -> [PresetSource] {
    var seen = Set<String>()
    var sources: [PresetSource] = []
    for rule in rules {
      let effect = rule.effect
      let all =
        (effect.addSources ?? []) + (effect.replaceSources ?? [])
        + (effect.rotateSources?.sources ?? [])
      for source in all where seen.insert(source.key).inserted {
        sources.append(source)
      }
    }
    return sources
  }

  // MARK: - Helpers

  static func clampVolume(_ value: Int) -> Int { max(0, min(100, value)) }

  private static func inWrappingRange(_ value: Int, from: Int, to: Int) -> Bool {
    from <= to ? (value >= from && value <= to) : (value >= from || value <= to)
  }

  /// `HH:MM` → minutes since midnight.
  static func minutesOfDay(_ value: String) -> Int? {
    let parts = value.split(separator: ":", omittingEmptySubsequences: false)
    guard parts.count == 2, let hours = Int(parts[0]), let minutes = Int(parts[1]) else {
      return nil
    }
    return hours * 60 + minutes
  }

  /// `MM-DD` → `month * 100 + day`, comparable without a real date.
  static func monthDayOrdinal(_ value: String) -> Int? {
    let parts = value.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 2, let month = Int(parts[0]), let day = Int(parts[1]) else { return nil }
    return month * 100 + day
  }
}
