import Foundation
import Testing

@testable import SlipmatCore

private func clock(
  dayOfWeek: Int = 1, month: Int = 6, day: Int = 15, minutes: Int = 12 * 60,
  epochDay: Int = 20_619
) -> RuleClock {
  RuleClock(dayOfWeek: dayOfWeek, month: month, day: day, minutes: minutes, epochDay: epochDay)
}

private func rule(
  _ label: String = "Rule", enabled: Bool = true, condition: RuleCondition = .init(),
  effect: RuleEffect = .init()
) -> PresetRule {
  PresetRule(label: label, enabled: enabled, condition: condition, effect: effect)
}

private func epochDay(_ year: Int, _ month: Int, _ day: Int) -> Int {
  var utc = Calendar(identifier: .gregorian)
  utc.timeZone = TimeZone(identifier: "UTC")!
  let date = utc.date(from: DateComponents(year: year, month: month, day: day))!
  return Int(date.timeIntervalSince1970 / 86_400)
}

@Suite struct ConditionMatchingTests {
  @Test func matchesEverythingWithNoClauses() {
    #expect(RulesEngine.conditionMatches(.init(), clock: clock()))
  }

  @Test func matchesDaysAndMonths() {
    #expect(RulesEngine.conditionMatches(.init(daysOfWeek: [4]), clock: clock(dayOfWeek: 4)))
    #expect(!RulesEngine.conditionMatches(.init(daysOfWeek: [4]), clock: clock(dayOfWeek: 5)))
    #expect(RulesEngine.conditionMatches(.init(months: [12]), clock: clock(month: 12)))
    #expect(!RulesEngine.conditionMatches(.init(months: [12]), clock: clock(month: 11)))
  }

  @Test func requiresEveryClause() {
    let condition = RuleCondition(daysOfWeek: [4], months: [12])
    #expect(RulesEngine.conditionMatches(condition, clock: clock(dayOfWeek: 4, month: 12)))
    #expect(!RulesEngine.conditionMatches(condition, clock: clock(dayOfWeek: 3, month: 12)))
  }

  @Test func timeWindowsIncludeBothEnds() {
    let condition = RuleCondition(timeOfDay: .init(from: "09:00", to: "17:00"))
    #expect(RulesEngine.conditionMatches(condition, clock: clock(minutes: 9 * 60)))
    #expect(RulesEngine.conditionMatches(condition, clock: clock(minutes: 17 * 60)))
    #expect(!RulesEngine.conditionMatches(condition, clock: clock(minutes: 8 * 60)))
    #expect(!RulesEngine.conditionMatches(condition, clock: clock(minutes: 18 * 60)))
  }

  @Test func timeWindowsWrapMidnight() {
    let condition = RuleCondition(timeOfDay: .init(from: "21:00", to: "05:00"))
    for minutes in [22 * 60, 2 * 60, 0] {
      #expect(RulesEngine.conditionMatches(condition, clock: clock(minutes: minutes)))
    }
    for minutes in [12 * 60, 20 * 60 + 59] {
      #expect(!RulesEngine.conditionMatches(condition, clock: clock(minutes: minutes)))
    }
  }

  @Test func dateRangesWrapTheNewYear() {
    let within = RuleCondition(dateRange: .init(from: "12-20", to: "12-26"))
    #expect(RulesEngine.conditionMatches(within, clock: clock(month: 12, day: 25)))
    #expect(!RulesEngine.conditionMatches(within, clock: clock(month: 12, day: 27)))

    let wrapping = RuleCondition(dateRange: .init(from: "12-20", to: "01-05"))
    #expect(RulesEngine.conditionMatches(wrapping, clock: clock(month: 12, day: 31)))
    #expect(RulesEngine.conditionMatches(wrapping, clock: clock(month: 1, day: 2)))
    #expect(!RulesEngine.conditionMatches(wrapping, clock: clock(month: 6, day: 15)))
  }
}

@Suite struct EvaluateTests {
  @Test func leavesThePresetAloneWhenNothingMatches() {
    let result = RulesEngine.evaluate(makePreset(), clock: clock())
    #expect(result.sources.map(\.ref) == ["SQ:1"])
    #expect(result.zoneVolumes == ["kitchen": 30, "bedroom": 20])
    #expect(result.appliedRuleLabels.isEmpty)
  }

  @Test func addsASourceOnTheDayTheRuleNames() {
    let preset = makePreset(rules: [
      rule("Throwback Thursday", condition: .init(daysOfWeek: [4]),
        effect: .init(addSources: [source("SQ:9")]))
    ])
    let thursday = RulesEngine.evaluate(preset, clock: clock(dayOfWeek: 4))
    #expect(thursday.sources.map(\.ref) == ["SQ:1", "SQ:9"])
    #expect(thursday.appliedRuleLabels == ["Throwback Thursday"])
    #expect(RulesEngine.evaluate(preset, clock: clock(dayOfWeek: 5)).sources.map(\.ref) == ["SQ:1"])
  }

  @Test func replacesSourcesAndLowersVolumesForAWindDown() {
    let preset = makePreset(rules: [
      rule("Wind down", condition: .init(timeOfDay: .init(from: "21:00", to: "05:00")),
        effect: .init(replaceSources: [source("SQ:5")], volumeDelta: -12))
    ])
    let late = RulesEngine.evaluate(preset, clock: clock(minutes: 22 * 60))
    #expect(late.sources.map(\.ref) == ["SQ:5"])
    #expect(late.zoneVolumes == ["kitchen": 18, "bedroom": 8])
  }

  @Test func composesMatchingRulesInOrder() {
    let preset = makePreset(rules: [
      rule("Add", effect: .init(addSources: [source("early", .rawURI)])),
      rule("Replace", effect: .init(replaceSources: [source("final", .rawURI)])),
      rule("Christmas", condition: .init(months: [12]), effect: .init(addSources: [source("SQ:X")])),
    ])
    let result = RulesEngine.evaluate(preset, clock: clock(month: 12))
    #expect(result.sources.map(\.ref) == ["final", "SQ:X"])
    #expect(result.appliedRuleLabels == ["Add", "Replace", "Christmas"])
  }

  @Test func skipsDisabledRules() {
    let preset = makePreset(rules: [
      rule(enabled: false, effect: .init(addSources: [source("nope", .rawURI)]))
    ])
    #expect(RulesEngine.evaluate(preset, clock: clock()).sources.count == 1)
  }

  @Test func clampsVolumesAndPrefersAbsolute() {
    let down = RulesEngine.evaluate(makePreset(rules: [rule(effect: .init(volumeDelta: -80))]), clock: clock())
    #expect(down.zoneVolumes.values.allSatisfy { $0 == 0 })
    let up = RulesEngine.evaluate(makePreset(rules: [rule(effect: .init(volumeDelta: 90))]), clock: clock())
    #expect(up.zoneVolumes.values.allSatisfy { $0 == 100 })
    let absolute = RulesEngine.evaluate(
      makePreset(rules: [rule(effect: .init(volumeDelta: -10, volumeAbsolute: 5))]), clock: clock())
    #expect(absolute.zoneVolumes == ["kitchen": 5, "bedroom": 5])
  }

  @Test func doesNotQueueTheSameSourceTwice() {
    let preset = makePreset(rules: [
      rule("A", effect: .init(addSources: [source("SQ:9")])),
      rule("B", effect: .init(addSources: [source("SQ:9")])),
    ])
    #expect(RulesEngine.evaluate(preset, clock: clock()).sources.map(\.ref) == ["SQ:1", "SQ:9"])
  }

  @Test func overridesFlags() {
    let preset = makePreset(rules: [
      rule(effect: .init(shuffle: false, repeatAll: false, crossfade: true, pauseOthers: true))
    ])
    let result = RulesEngine.evaluate(preset, clock: clock())
    #expect(!result.shuffle)
    #expect(!result.repeatAll)
    #expect(result.crossfade)
    #expect(result.pauseOthers)
  }
}

@Suite struct RotationTests {
  let christmas = Rotation(
    sources: [source("SQ:great"), source("SQ:essential"), source("SQ:fun")], period: .day)

  func picks(_ rotation: Rotation, from: Int, count: Int) -> [String?] {
    (0..<count).map { RulesEngine.rotationPick(rotation, clock: clock(epochDay: from + $0))?.ref }
  }

  @Test func takesTheNextEachDayAndComesBackRound() {
    #expect(
      picks(christmas, from: 20_000, count: 7) == [
        "SQ:fun", "SQ:great", "SQ:essential", "SQ:fun", "SQ:great", "SQ:essential", "SQ:fun",
      ])
  }

  @Test func keepsSteppingAcrossAMonthBoundary() {
    let pair = picks(christmas, from: epochDay(2026, 12, 31), count: 2)
    #expect(pair[0] != pair[1])
  }

  @Test func holdsAWeeklyRotationUntilMonday() {
    let weekly = Rotation(sources: christmas.sources, period: .week)
    let monday = epochDay(2026, 6, 15)
    #expect(picks(weekly, from: monday, count: 7) == Array(repeating: "SQ:great", count: 7))
    #expect(picks(weekly, from: monday + 7, count: 1) == ["SQ:essential"])
  }

  @Test func handlesDaysBefore1970() {
    #expect(RulesEngine.rotationPick(christmas, clock: clock(epochDay: -1))?.ref == "SQ:fun")
  }

  @Test func appendsTodaysPick() {
    let preset = makePreset(rules: [rule("Christmas", effect: .init(rotateSources: christmas))])
    let result = RulesEngine.evaluate(preset, clock: clock(epochDay: 20_001))
    #expect(result.sources.map(\.ref) == ["SQ:1", "SQ:great"])
  }

  @Test func rotatesOverWhatAReplaceLeft() {
    let preset = makePreset(rules: [
      rule(effect: .init(replaceSources: [], rotateSources: christmas))
    ])
    #expect(RulesEngine.evaluate(preset, clock: clock(epochDay: 20_002)).sources.map(\.ref) == ["SQ:essential"])
  }
}

@Suite struct GuaranteeTests {
  let unconditional = rule(effect: .init(addSources: [source("SQ:9")]))

  @Test func acceptsARuleThatAlwaysAppliesAndPlaysSomething() {
    #expect(RulesEngine.guaranteesASource([unconditional]))
    #expect(
      RulesEngine.guaranteesASource([
        rule(effect: .init(rotateSources: Rotation(sources: [source("SQ:9")])))
      ]))
    var empties = unconditional
    empties.condition = RuleCondition(daysOfWeek: [], months: [])
    #expect(RulesEngine.guaranteesASource([empties]))
  }

  @Test func rejectsAnythingThatCouldFailToApply() {
    #expect(!RulesEngine.guaranteesASource([]))
    var disabled = unconditional
    disabled.enabled = false
    #expect(!RulesEngine.guaranteesASource([disabled]))
    var december = unconditional
    december.condition = RuleCondition(months: [12])
    #expect(!RulesEngine.guaranteesASource([december]))
    #expect(!RulesEngine.guaranteesASource([rule()]))
  }

  @Test func rejectsASetWhereSomethingCouldReplaceWithNothing() {
    let wipe = rule(condition: .init(months: [12]), effect: .init(replaceSources: []))
    #expect(!RulesEngine.guaranteesASource([unconditional, wipe]))
  }

  @Test func listsEverySourceRulesCouldContributeOnce() {
    let rules = [
      rule(effect: .init(addSources: [source("SQ:1"), source("SQ:2")])),
      rule(effect: .init(replaceSources: [source("SQ:2")], rotateSources: Rotation(sources: [source("SQ:3"), source("SQ:1")]))),
    ]
    #expect(RulesEngine.sourcesFromRules(rules).map(\.ref) == ["SQ:1", "SQ:2", "SQ:3"])
  }
}

@Suite struct RuleClockTests {
  // 23:30 UTC on Thursday 18 June 2026 is 00:30 Friday in London (BST).
  let instant = Date(slipmatISOString: "2026-06-18T23:30:00.000Z")!

  @Test func readsWallClockFieldsInTheGivenZone() {
    let london = RuleClock(date: instant, timeZone: TimeZone(identifier: "Europe/London")!)
    #expect(london.dayOfWeek == 5)
    #expect(london.minutes == 30)
    let utc = RuleClock(date: instant, timeZone: TimeZone(identifier: "UTC")!)
    #expect(utc.dayOfWeek == 4)
    #expect(utc.minutes == 23 * 60 + 30)
  }

  @Test func countsTheEpochDayFromTheLocalDate() {
    let london = RuleClock(date: instant, timeZone: TimeZone(identifier: "Europe/London")!)
    #expect(london.epochDay == epochDay(2026, 6, 19))
  }

  @Test func reportsMidnightAsZero() {
    let midnight = Date(slipmatISOString: "2026-06-18T00:00:00.000Z")!
    #expect(RuleClock(date: midnight, timeZone: TimeZone(identifier: "UTC")!).minutes == 0)
  }
}
