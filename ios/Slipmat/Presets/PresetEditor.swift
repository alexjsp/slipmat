import SlipmatCore
import SonosKit
import SwiftUI

struct PresetEditor: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var draft: Preset
  @State private var addingSource = false
  @State private var editingRule: PresetRule?
  @State private var confirmDelete = false
  let isNew: Bool

  init(preset: Preset, isNew: Bool) {
    _draft = State(initialValue: preset)
    self.isNew = isNew
  }

  var body: some View {
    NavigationStack {
      Form {
        identity
        rooms
        music
        playback
        if model.server.isPaired || draft.shrink != nil { windDown }
        if model.server.isPaired || draft.partyMode { party }
        rules
        preview
        if !isNew {
          Section {
            Button("Delete Preset", role: .destructive) { confirmDelete = true }
          }
        }
      }
      .scrollDismissesKeyboard(.interactively)
      .navigationTitle(isNew ? "New Preset" : draft.name)
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", systemImage: "xmark") { dismiss() }
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Save", systemImage: "checkmark") {
            draft.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
            model.store.save(draft)
            dismiss()
          }
          .disabled(!problems.isEmpty)
        }
      }
      .sheet(isPresented: $addingSource) {
        SourcePicker { source in draft.sources.append(source) }
      }
      .sheet(item: $editingRule) { rule in
        RuleEditor(rule: rule) { updated in
          if let index = draft.rules.firstIndex(where: { $0.id == updated.id }) {
            draft.rules[index] = updated
          } else {
            draft.rules.append(updated)
          }
        }
      }
      .confirmationDialog("Delete \(draft.name)?", isPresented: $confirmDelete, titleVisibility: .visible) {
        Button("Delete", role: .destructive) {
          model.store.delete(id: draft.id)
          dismiss()
        }
      }
    }
  }

  private var problems: [String] {
    var problems = PresetValidation.problems(draft)
    if draft.name.trimmingCharacters(in: .whitespaces).isEmpty { problems.insert("Give it a name", at: 0) }
    return Array(NSOrderedSet(array: problems)) as? [String] ?? problems
  }

  // MARK: Sections

  private var identity: some View {
    Section {
      HStack(spacing: 14) {
        Image(systemName: PresetIcon.symbol(for: draft.icon))
          .font(.title2)
          .foregroundStyle(.white)
          .frame(width: 52, height: 52)
          .background((Color(slipmat: draft.color) ?? .accentColor).gradient, in: .circle)
        TextField("Name", text: $draft.name)
          .font(.title3.weight(.semibold))
      }
      ScrollView(.horizontal) {
        HStack(spacing: 10) {
          ForEach(PresetIcon.choices, id: \.self) { symbol in
            Button {
              draft.icon = symbol
            } label: {
              Image(systemName: symbol)
                .frame(width: 40, height: 40)
                .background(draft.icon == symbol ? AnyShapeStyle(.tint.opacity(0.25)) : AnyShapeStyle(.fill.tertiary), in: .circle)
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.vertical, 4)
      }
      .scrollIndicators(.hidden)
      ScrollView(.horizontal) {
        HStack(spacing: 10) {
          ForEach(Self.colors, id: \.self) { name in
            let color = Color(slipmat: name) ?? .gray
            Button {
              draft.color = name
            } label: {
              Circle().fill(color.gradient)
                .frame(width: 32, height: 32)
                .overlay { if draft.color == name { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) } }
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.vertical, 4)
      }
      .scrollIndicators(.hidden)
    }
  }

  static let colors = ["red", "orange", "amber", "green", "emerald", "teal", "sky", "blue", "indigo", "violet", "pink", "rose", "slate"]

  private var rooms: some View {
    Section {
      ForEach(allZones, id: \.id) { zone in
        RoomRow(
          zoneID: zone.id,
          name: zone.name,
          offline: zone.offline,
          entry: Binding(
            get: { draft.zones.first { $0.zoneId == zone.id } },
            set: { entry in
              if let entry {
                if let index = draft.zones.firstIndex(where: { $0.zoneId == zone.id }) {
                  draft.zones[index] = entry
                } else {
                  draft.zones.append(entry)
                }
              } else {
                draft.zones.removeAll { $0.zoneId == zone.id }
                draft.shrink?.keepZoneIds.removeAll { $0 == zone.id }
              }
            }),
          defaultVolume: model.snapshot.zone(zone.id)?.volume ?? 25,
          isCoordinator: draft.coordinatorZone?.zoneId == zone.id,
          makeCoordinator: {
            for index in draft.zones.indices {
              draft.zones[index].isCoordinator = draft.zones[index].zoneId == zone.id
            }
          })
      }
    } header: {
      Text("Rooms")
    } footer: {
      Text("The starred room holds the queue. The others join it.")
    }
  }

  /// Every room in the house, plus any the preset names that aren't around right now.
  private var allZones: [(id: String, name: String, offline: Bool)] {
    var zones = model.snapshot.zones.map { (id: $0.id, name: $0.name, offline: false) }
    for zone in draft.zones where !zones.contains(where: { $0.id == zone.zoneId }) {
      zones.append((id: zone.zoneId, name: zone.zoneName, offline: true))
    }
    return zones
  }

  private var music: some View {
    Section {
      ForEach(draft.sources) { source in
        SourceRow(source: source)
      }
      .onDelete { draft.sources.remove(atOffsets: $0) }
      .onMove { draft.sources.move(fromOffsets: $0, toOffset: $1) }
      Button {
        addingSource = true
      } label: {
        Label("Add Music", systemImage: "plus.circle.fill")
      }
    } header: {
      Text("Music")
    } footer: {
      if draft.sources.isEmpty && !draft.rules.isEmpty {
        Text("No music of its own is fine if a rule always supplies some.")
      }
    }
  }

  private var playback: some View {
    Section("Playback") {
      Toggle("Shuffle", systemImage: "shuffle", isOn: $draft.shuffle)
      Toggle("Repeat", systemImage: "repeat", isOn: $draft.repeatAll)
      Toggle("Skip duplicate tracks", systemImage: "square.on.square.dashed", isOn: $draft.dedupe)
      Toggle("Crossfade", systemImage: "wave.3.right", isOn: $draft.crossfade)
      Toggle("Pause other rooms", systemImage: "pause.circle", isOn: $draft.pauseOthers)
    }
  }

  private var windDown: some View {
    Section {
      Toggle(
        "Wind down", systemImage: "moon.zzz",
        isOn: Binding(
          get: { draft.shrink != nil },
          set: { on in
            draft.shrink = on ? PresetShrink(afterMinutes: 30, keepZoneIds: draft.coordinatorZone.map { [$0.zoneId] } ?? []) : nil
          }))
      if let shrink = draft.shrink {
        Stepper(
          "After \(shrink.afterMinutes) minutes",
          value: Binding(get: { shrink.afterMinutes }, set: { draft.shrink?.afterMinutes = $0 }),
          in: 1...(24 * 60), step: 5)
        ForEach(draft.zones) { zone in
          let kept = shrink.keepZoneIds.contains(zone.zoneId)
          Button {
            if kept {
              draft.shrink?.keepZoneIds.removeAll { $0 == zone.zoneId }
            } else {
              draft.shrink?.keepZoneIds.append(zone.zoneId)
            }
          } label: {
            HStack {
              Text("Keep \(model.snapshot.zone(zone.zoneId)?.name ?? zone.zoneName)")
              Spacer()
              if kept { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
        }
      }
    } header: {
      Text("Wind Down")
    } footer: {
      Text(model.server.isPaired
        ? "Your Slipmat server runs the timer, so this preset always starts through the server."
        : "Wind down needs a paired Slipmat server. This preset won't run from the phone alone.")
    }
  }

  private var party: some View {
    Section {
      Toggle("Party Mode", systemImage: "party.popper", isOn: $draft.partyMode.animation())
        .accessibilityIdentifier("partyModeToggle")
      if draft.partyMode {
        Toggle("Hide explicit songs", systemImage: "e.square", isOn: $draft.partyHideExplicit)
        // With no password, the server makes everyone the host.
        if model.server.pairedEndpoint?.authRequired == false {
          Label {
            Text("Your server has no password, so every guest also gets host controls: skipping, removing songs and ending the party.")
          } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
          }
          .font(.footnote)
        }
      }
    } header: {
      Text("Party")
    } footer: {
      Text(model.server.isPaired
        ? "Guests on your Wi-Fi vote on what plays next and add songs. Party presets start through your server."
        : "Party mode needs a paired Slipmat server. This preset won't run from the phone alone.")
    }
  }

  private var rules: some View {
    Section {
      ForEach(draft.rules) { rule in
        Button {
          editingRule = rule
        } label: {
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(rule.label.isEmpty ? "Rule" : rule.label)
              Text(RuleDescription.summary(rule)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer()
            if !rule.enabled { Text("Off").font(.caption).foregroundStyle(.secondary) }
          }
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
      }
      .onDelete { draft.rules.remove(atOffsets: $0) }
      .onMove { draft.rules.move(fromOffsets: $0, toOffset: $1) }
      Button {
        editingRule = PresetRule(label: "")
      } label: {
        Label("Add Rule", systemImage: "plus.circle.fill")
      }
    } header: {
      Text("Rules")
    } footer: {
      Text("Rules change what plays by day, date or time. Every matching rule applies, in order.")
    }
  }

  @ViewBuilder private var preview: some View {
    let effective = RulesEngine.evaluate(draft, at: .now, timeZone: .current)
    Section("If you tapped it now") {
      if !problems.isEmpty {
        ForEach(problems, id: \.self) { problem in
          Label(problem, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
      } else {
        LabeledContent("Plays", value: effective.sources.map(\.label).joined(separator: ", ").nilIfEmpty ?? "Nothing")
        if !effective.appliedRuleLabels.isEmpty {
          LabeledContent("Rules applied", value: effective.appliedRuleLabels.joined(separator: ", "))
        }
        LabeledContent(
          "Mode",
          value: [effective.shuffle ? "Shuffle" : "In order", effective.repeatAll ? "Repeat" : nil]
            .compactMap { $0 }.joined(separator: " · "))
      }
    }
  }
}

private struct RoomRow: View {
  var zoneID: String
  var name: String
  var offline: Bool
  @Binding var entry: PresetZone?
  var defaultVolume: Int
  var isCoordinator: Bool
  var makeCoordinator: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Toggle(
          offline ? "\(name) (offline)" : name,
          isOn: Binding(
            get: { entry != nil },
            set: { on in
              entry = on ? PresetZone(zoneId: zoneID, zoneName: name, volume: defaultVolume) : nil
            }))
      }
      if let current = entry {
        HStack(spacing: 10) {
          Button(action: makeCoordinator) {
            Image(systemName: isCoordinator ? "star.fill" : "star")
              .foregroundStyle(isCoordinator ? .yellow : .secondary)
          }
          .buttonStyle(.plain)
          .accessibilityLabel(isCoordinator ? "Holds the queue" : "Make this room hold the queue")
          Image(systemName: "speaker.wave.1").foregroundStyle(.secondary)
          Slider(
            value: Binding(get: { Double(current.volume) }, set: { entry?.volume = Int($0) }),
            in: 0...100, step: 1)
          Text("\(current.volume)").font(.caption.monospacedDigit()).frame(width: 28)
        }
      }
    }
    .animation(.snappy, value: entry != nil)
  }
}

struct SourceRow: View {
  var source: PresetSource

  var body: some View {
    Label {
      VStack(alignment: .leading, spacing: 2) {
        Text(source.label).lineLimit(1)
        Text(kindName).font(.caption).foregroundStyle(.secondary)
      }
    } icon: {
      Image(systemName: symbol)
    }
  }

  private var kindName: String {
    switch source.kind {
    case .sonosFavorite: "Sonos Favourite"
    case .sonosPlaylist: "Sonos Playlist"
    case .libraryContainer: "Music Library"
    case .serviceURL: source.ref.contains("spotify") ? "Spotify" : "Apple Music"
    case .rawURI: "URI"
    }
  }

  private var symbol: String {
    switch source.kind {
    case .sonosFavorite: "star"
    case .sonosPlaylist: "music.note.list"
    case .libraryContainer: "externaldrive"
    case .serviceURL: "link"
    case .rawURI: "chevron.left.forwardslash.chevron.right"
    }
  }
}

extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}
