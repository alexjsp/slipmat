import Foundation

/// What the server would reject about a preset, checked before saving so a sync push never
/// bounces. Mirrors `presetInputSchema` (and its `superRefine`), `presetRuleInputSchema` and the
/// routes' `nothing_to_play` check.
public enum PresetValidation {
  public static let nothingToPlayMessage =
    "This preset has no sources of its own, so it needs a rule with no conditions that plays something"

  /// Human-readable problems, empty when the preset is fine to save.
  public static func problems(_ preset: Preset) -> [String] {
    var problems: [String] = []
    let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if name.isEmpty { problems.append("Give the preset a name") }
    if preset.name.count > 60 { problems.append("Keep the name to 60 characters or fewer") }

    if preset.zones.isEmpty { problems.append("Choose at least one room") }
    if preset.zones.contains(where: { !(0...100).contains($0.volume) }) {
      problems.append("Volumes must be between 0 and 100")
    }
    if Set(preset.zones.map(\.zoneId)).count != preset.zones.count {
      problems.append("A room appears more than once")
    }

    if preset.sources.contains(where: { $0.ref.isEmpty || $0.label.isEmpty }) {
      problems.append("Every source needs something to play and a name")
    }

    for (index, rule) in preset.rules.enumerated() {
      let label = rule.label.isEmpty ? "Rule \(index + 1)" : "“\(rule.label)”"
      problems += ruleProblems(rule).map { "\(label): \($0)" }
    }

    if let shrink = preset.shrink { problems += shrinkProblems(shrink, zones: preset.zones) }

    if preset.sources.isEmpty && !RulesEngine.guaranteesASource(preset.rules) {
      problems.append(nothingToPlayMessage)
    }
    return problems
  }

  static func ruleProblems(_ rule: PresetRule) -> [String] {
    var problems: [String] = []
    if rule.label.isEmpty { problems.append("give it a name") }
    if rule.label.count > 60 { problems.append("keep the name to 60 characters or fewer") }

    let condition = rule.condition
    if let days = condition.daysOfWeek, days.contains(where: { !(0...6).contains($0) }) {
      problems.append("days of the week must be Sunday to Saturday")
    }
    if let months = condition.months, months.contains(where: { !(1...12).contains($0) }) {
      problems.append("months must be January to December")
    }
    if let range = condition.timeOfDay, !isTime(range.from) || !isTime(range.to) {
      problems.append("use HH:MM, 24-hour, for times")
    }
    if let range = condition.dateRange, !isMonthDay(range.from) || !isMonthDay(range.to) {
      problems.append("use MM-DD for dates")
    }

    let effect = rule.effect
    if let delta = effect.volumeDelta, !(-100...100).contains(delta) {
      problems.append("a volume change must be between -100 and 100")
    }
    if let absolute = effect.volumeAbsolute, !(0...100).contains(absolute) {
      problems.append("a volume must be between 0 and 100")
    }
    if let rotation = effect.rotateSources, rotation.sources.isEmpty {
      problems.append("a rotation needs at least one source")
    }
    let sources =
      (effect.addSources ?? []) + (effect.replaceSources ?? [])
      + (effect.rotateSources?.sources ?? [])
    if sources.contains(where: { $0.ref.isEmpty || $0.label.isEmpty }) {
      problems.append("every source needs something to play and a name")
    }
    return problems
  }

  static func shrinkProblems(_ shrink: PresetShrink, zones: [PresetZone]) -> [String] {
    var problems: [String] = []
    if !(1...(24 * 60)).contains(shrink.afterMinutes) {
      problems.append("Wind down after between 1 minute and 24 hours")
    }
    if shrink.keepZoneIds.isEmpty {
      problems.append("Keep at least one speaker when winding down")
      return problems
    }
    let zoneIDs = Set(zones.map(\.zoneId))
    if shrink.keepZoneIds.contains(where: { !zoneIDs.contains($0) }) {
      problems.append("Keep only speakers this preset uses")
      return problems
    }
    let coordinator = zones.first(where: \.isCoordinator) ?? zones.first
    if let coordinator, !shrink.keepZoneIds.contains(coordinator.zoneId) {
      problems.append("The speaker holding the queue has to be one of the ones you keep")
    }
    if shrink.keepZoneIds.count >= zones.count {
      problems.append(
        "Keep fewer speakers than the preset starts with, or there is nothing to drop")
    }
    return problems
  }

  /// `HH:MM`, 24-hour, two digits each.
  static func isTime(_ value: String) -> Bool {
    let chars = Array(value)
    guard chars.count == 5, chars[2] == ":",
      chars.enumerated().allSatisfy({ $0.offset == 2 || $0.element.isASCII && $0.element.isNumber }),
      let hours = Int(String(chars[0...1])), let minutes = Int(String(chars[3...4]))
    else { return false }
    return hours <= 23 && minutes <= 59
  }

  /// `MM-DD`, two digits each.
  static func isMonthDay(_ value: String) -> Bool {
    let chars = Array(value)
    guard chars.count == 5, chars[2] == "-",
      chars.enumerated().allSatisfy({ $0.offset == 2 || $0.element.isASCII && $0.element.isNumber }),
      let month = Int(String(chars[0...1])), let day = Int(String(chars[3...4]))
    else { return false }
    return (1...12).contains(month) && (1...31).contains(day)
  }
}
