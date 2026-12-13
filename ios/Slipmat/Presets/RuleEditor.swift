import SlipmatCore
import SwiftUI

struct RuleEditor: View {
  @Environment(\.dismiss) private var dismiss
  @State private var rule: PresetRule
  @State private var picking: SourceTarget?
  var onSave: (PresetRule) -> Void

  enum SourceTarget: String, Identifiable { case add, replace, rotate; var id: String { rawValue } }

  init(rule: PresetRule, onSave: @escaping (PresetRule) -> Void) {
    _rule = State(initialValue: rule)
    self.onSave = onSave
  }

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("Label, e.g. Weekday mornings", text: $rule.label)
          Toggle("Enabled", isOn: $rule.enabled)
        }
        whenSection
        musicSection
        settingsSection
      }
      .navigationTitle(rule.label.isEmpty ? "Rule" : rule.label)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          Button("Done", systemImage: "checkmark") {
            if rule.label.isEmpty { rule.label = RuleDescription.conditionSummary(rule.condition) }
            onSave(rule)
            dismiss()
          }
        }
      }
      .sheet(item: $picking) { target in
        SourcePicker { source in
          switch target {
          case .add: rule.effect.addSources = (rule.effect.addSources ?? []) + [source]
          case .replace: rule.effect.replaceSources = (rule.effect.replaceSources ?? []) + [source]
          case .rotate:
            var rotation = rule.effect.rotateSources ?? Rotation(sources: [])
            rotation.sources.append(source)
            rule.effect.rotateSources = rotation
          }
        }
      }
    }
  }

  // MARK: When

  private var whenSection: some View {
    Section {
      DaysPicker(days: Binding(get: { rule.condition.daysOfWeek ?? [] }, set: { rule.condition.daysOfWeek = $0.isEmpty ? nil : $0 }))
      Toggle(
        "Time of day",
        isOn: Binding(
          get: { rule.condition.timeOfDay != nil },
          set: { rule.condition.timeOfDay = $0 ? .init(from: "06:00", to: "11:00") : nil }))
      if let time = rule.condition.timeOfDay {
        DatePicker("From", selection: timeBinding(time.from) { rule.condition.timeOfDay?.from = $0 }, displayedComponents: .hourAndMinute)
        DatePicker("To", selection: timeBinding(time.to) { rule.condition.timeOfDay?.to = $0 }, displayedComponents: .hourAndMinute)
      }
      Toggle(
        "Date range",
        isOn: Binding(
          get: { rule.condition.dateRange != nil },
          set: { rule.condition.dateRange = $0 ? .init(from: "12-01", to: "12-31") : nil }))
      if let range = rule.condition.dateRange {
        DatePicker("From", selection: dateBinding(range.from) { rule.condition.dateRange?.from = $0 }, displayedComponents: .date)
        DatePicker("To", selection: dateBinding(range.to) { rule.condition.dateRange?.to = $0 }, displayedComponents: .date)
      }
    } header: {
      Text("When")
    } footer: {
      Text("Leave everything off to apply every time. Times and dates can wrap past midnight or the new year.")
    }
  }

  // MARK: Music

  private var musicSection: some View {
    Section {
      sourceList("Add", sources: Binding(get: { rule.effect.addSources ?? [] }, set: { rule.effect.addSources = $0.isEmpty ? nil : $0 }), target: .add)
      sourceList("Replace everything with", sources: Binding(get: { rule.effect.replaceSources ?? [] }, set: { rule.effect.replaceSources = $0.isEmpty ? nil : $0 }), target: .replace)
      sourceList(
        "Rotate through (one per \(rule.effect.rotateSources?.period.rawValue ?? "day"))",
        sources: Binding(
          get: { rule.effect.rotateSources?.sources ?? [] },
          set: { rule.effect.rotateSources = $0.isEmpty ? nil : Rotation(sources: $0, period: rule.effect.rotateSources?.period ?? .day) }),
        target: .rotate)
      if rule.effect.rotateSources != nil {
        Picker(
          "Rotate every",
          selection: Binding(get: { rule.effect.rotateSources?.period ?? .day }, set: { rule.effect.rotateSources?.period = $0 })
        ) {
          Text("Day").tag(Rotation.Period.day)
          Text("Week").tag(Rotation.Period.week)
        }
      }
    } header: {
      Text("Music")
    }
  }

  @ViewBuilder
  private func sourceList(_ title: String, sources: Binding<[PresetSource]>, target: SourceTarget) -> some View {
    DisclosureGroup {
      ForEach(sources.wrappedValue) { SourceRow(source: $0) }
        .onDelete { sources.wrappedValue.remove(atOffsets: $0) }
      Button("Add Music", systemImage: "plus") { picking = target }
    } label: {
      LabeledContent(title, value: sources.wrappedValue.isEmpty ? "—" : "\(sources.wrappedValue.count)")
    }
  }

  // MARK: Settings

  private var settingsSection: some View {
    Section("Also") {
      OptionalBoolPicker(title: "Shuffle", value: $rule.effect.shuffle)
      OptionalBoolPicker(title: "Repeat", value: $rule.effect.repeatAll)
      OptionalBoolPicker(title: "Crossfade", value: $rule.effect.crossfade)
      OptionalBoolPicker(title: "Pause other rooms", value: $rule.effect.pauseOthers)
      Toggle(
        "Set volume",
        isOn: Binding(get: { rule.effect.volumeAbsolute != nil }, set: { rule.effect.volumeAbsolute = $0 ? 20 : nil }))
      if let volume = rule.effect.volumeAbsolute {
        Slider(value: Binding(get: { Double(volume) }, set: { rule.effect.volumeAbsolute = Int($0) }), in: 0...100, step: 1) {
          Text("Volume")
        } minimumValueLabel: {
          Text("\(volume)").monospacedDigit()
        } maximumValueLabel: {
          Text("100").foregroundStyle(.secondary)
        }
      } else {
        Stepper(
          "Volume \(rule.effect.volumeDelta.map { $0 > 0 ? "+\($0)" : "\($0)" } ?? "unchanged")",
          value: Binding(get: { rule.effect.volumeDelta ?? 0 }, set: { rule.effect.volumeDelta = $0 == 0 ? nil : $0 }),
          in: -50...50, step: 5)
      }
    }
  }

  // MARK: Bindings for HH:MM and MM-DD strings

  private func timeBinding(_ value: String, set: @escaping (String) -> Void) -> Binding<Date> {
    Binding(
      get: {
        let parts = value.split(separator: ":").compactMap { Int($0) }
        return Calendar.current.date(bySettingHour: parts.first ?? 0, minute: parts.last ?? 0, second: 0, of: .now) ?? .now
      },
      set: { date in
        let c = Calendar.current.dateComponents([.hour, .minute], from: date)
        set(String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0))
      })
  }

  private func dateBinding(_ value: String, set: @escaping (String) -> Void) -> Binding<Date> {
    Binding(
      get: {
        let parts = value.split(separator: "-").compactMap { Int($0) }
        var c = DateComponents()
        c.year = Calendar.current.component(.year, from: .now)
        c.month = parts.first
        c.day = parts.last
        return Calendar.current.date(from: c) ?? .now
      },
      set: { date in
        let c = Calendar.current.dateComponents([.month, .day], from: date)
        set(String(format: "%02d-%02d", c.month ?? 1, c.day ?? 1))
      })
  }
}

private struct DaysPicker: View {
  @Binding var days: [Int]

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("Days").font(.subheadline).foregroundStyle(.secondary)
      HStack(spacing: 6) {
        ForEach(0..<7, id: \.self) { day in
          let on = days.contains(day)
          Button {
            if on { days.removeAll { $0 == day } } else { days = (days + [day]).sorted() }
          } label: {
            Text(Calendar.current.veryShortWeekdaySymbols[day])
              .font(.subheadline.weight(.semibold))
              .frame(maxWidth: .infinity, minHeight: 36)
              .background(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.fill.tertiary), in: .circle)
              .foregroundStyle(on ? .white : .primary)
          }
          .buttonStyle(.plain)
        }
      }
    }
    .padding(.vertical, 4)
  }
}

private struct OptionalBoolPicker: View {
  var title: String
  @Binding var value: Bool?

  var body: some View {
    Picker(title, selection: $value) {
      Text("Unchanged").tag(Bool?.none)
      Text("On").tag(Bool?.some(true))
      Text("Off").tag(Bool?.some(false))
    }
  }
}

enum RuleDescription {
  static func summary(_ rule: PresetRule) -> String {
    [conditionSummary(rule.condition), effectSummary(rule.effect)].filter { !$0.isEmpty }.joined(separator: " → ")
  }

  static func conditionSummary(_ c: RuleCondition) -> String {
    var parts: [String] = []
    if let days = c.daysOfWeek, !days.isEmpty {
      let symbols = Calendar.current.shortWeekdaySymbols
      parts.append(days == [1, 2, 3, 4, 5] ? "Weekdays" : days == [0, 6] ? "Weekends" : days.map { symbols[$0] }.joined(separator: ", "))
    }
    if let t = c.timeOfDay { parts.append("\(t.from)–\(t.to)") }
    if let d = c.dateRange { parts.append("\(d.from) to \(d.to)") }
    if let months = c.months, !months.isEmpty {
      parts.append(months.map { Calendar.current.shortMonthSymbols[$0 - 1] }.joined(separator: ", "))
    }
    return parts.isEmpty ? "Always" : parts.joined(separator: ", ")
  }

  static func effectSummary(_ e: RuleEffect) -> String {
    var parts: [String] = []
    if let s = e.replaceSources, !s.isEmpty { parts.append("play " + s.map(\.label).joined(separator: ", ")) }
    if let s = e.addSources, !s.isEmpty { parts.append("add " + s.map(\.label).joined(separator: ", ")) }
    if let r = e.rotateSources { parts.append("rotate \(r.sources.count) by \(r.period.rawValue)") }
    if let v = e.volumeAbsolute { parts.append("volume \(v)") } else if let d = e.volumeDelta { parts.append("volume \(d > 0 ? "+" : "")\(d)") }
    if let s = e.shuffle { parts.append(s ? "shuffle" : "in order") }
    return parts.joined(separator: ", ")
  }
}
