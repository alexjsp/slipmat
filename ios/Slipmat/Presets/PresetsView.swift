import SlipmatCore
import SonosKit
import SwiftUI

struct PresetsView: View {
  @Environment(AppModel.self) private var model
  @State private var editing: Preset?
  @State private var creating = false
  @State private var reordering = false

  private let columns = [GridItem(.adaptive(minimum: 160), spacing: 14)]

  var body: some View {
    NavigationStack {
      Group {
        if reordering {
          List {
            ForEach(model.store.presets) { preset in
              Label(preset.name, systemImage: PresetIcon.symbol(for: preset.icon))
            }
            .onMove { model.store.move(fromOffsets: $0, toOffset: $1) }
            .onDelete { offsets in
              // Each delete republishes the list, so resolve every offset to an id first.
              let ids = offsets.map { model.store.presets[$0].id }
              for id in ids { model.store.delete(id: id) }
            }
          }
          .environment(\.editMode, .constant(.active))
        } else {
          ScrollView {
            LazyVGrid(columns: columns, spacing: 14) {
              ForEach(model.store.presets) { preset in
                PresetTile(preset: preset) { editing = preset }
              }
            }
            .padding(20)
          }
          .overlay {
            if model.store.presets.isEmpty {
              ContentUnavailableView {
                Label("No presets yet", systemImage: "square.grid.2x2")
              } description: {
                Text("A preset groups rooms, sets their volumes and starts your music in one tap.")
              } actions: {
                Button("New Preset") { creating = true }.buttonStyle(.glassProminent)
              }
            }
          }
        }
      }
      .navigationTitle("Presets")
      .toolbar {
        if !model.store.presets.isEmpty {
          ToolbarItem(placement: .topBarLeading) {
            Button(reordering ? "Done" : "Edit") { withAnimation { reordering.toggle() } }
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button("New Preset", systemImage: "plus") { creating = true }
        }
      }
      .sheet(item: $editing) { preset in
        PresetEditor(preset: preset, isNew: false)
      }
      .sheet(isPresented: $creating) {
        PresetEditor(preset: model.newPresetDraft(), isNew: true)
      }
    }
  }
}

private struct PresetTile: View {
  @Environment(AppModel.self) private var model
  var preset: Preset
  var edit: () -> Void

  var body: some View {
    let active = model.isActive(preset)
    let loading = model.activatingPresetID == preset.id
    let tint = Color(slipmat: preset.color) ?? .accentColor
    Button {
      if active { model.stop(preset) } else { model.activate(preset) }
    } label: {
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Image(systemName: PresetIcon.symbol(for: preset.icon))
            .font(.title2)
            .foregroundStyle(.white)
            .frame(width: 44, height: 44)
            .background(tint.gradient, in: .circle)
          Spacer()
          if loading {
            ProgressView()
          } else if active {
            Image(systemName: "waveform")
              .symbolEffect(.variableColor.iterative, options: .repeating)
              .foregroundStyle(tint)
          }
        }
        Spacer(minLength: 0)
        Text(preset.name).font(.headline).lineLimit(2).multilineTextAlignment(.leading)
        Text(roomSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
      .padding(16)
      .frame(maxWidth: .infinity, minHeight: 140, alignment: .topLeading)
      .background {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
          .fill(active ? AnyShapeStyle(tint.opacity(0.22)) : AnyShapeStyle(.background.secondary))
      }
      .overlay {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
          .strokeBorder(active ? tint : .clear, lineWidth: 2)
      }
      .contentShape(.rect(cornerRadius: 22))
    }
    .buttonStyle(.plain)
    .opacity(preset.requiresServer && !model.server.isPaired ? 0.5 : 1)
    .contextMenu {
      Button(active ? "Stop" : "Play", systemImage: active ? "pause.fill" : "play.fill") {
        if active { model.stop(preset) } else { model.activate(preset) }
      }
      Button("Edit", systemImage: "pencil", action: edit)
      Button("Delete", systemImage: "trash", role: .destructive) { model.store.delete(id: preset.id) }
    }
    .sensoryFeedback(.impact(weight: .medium), trigger: active)
  }

  private var roomSummary: String {
    let names = preset.zones.map { model.snapshot.zone($0.zoneId)?.name ?? $0.zoneName }
    var summary = names.prefix(2).joined(separator: ", ")
    if names.count > 2 { summary += " +\(names.count - 2)" }
    if preset.requiresServer { summary = "Server · " + summary }
    return summary
  }
}

extension AppModel {
  /// A sensible starting point: the selected group's rooms at their current volumes.
  func newPresetDraft() -> Preset {
    let zones: [PresetZone]
    if let group = selectedGroup {
      zones = self.zones(in: group).map {
        PresetZone(zoneId: $0.id, zoneName: $0.name, volume: $0.volume, isCoordinator: $0.id == group.coordinatorZoneID)
      }
    } else {
      zones = []
    }
    return Preset(name: "", zones: zones, position: store.presets.count)
  }
}
