import SlipmatCore
import SonosKit
import SwiftUI

/// Pick which group to control, and add or drop rooms from it.
struct RoomsSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      List {
        if let group = model.selectedGroup {
          Section {
            ForEach(model.snapshot.zones) { zone in
              MembershipRow(zone: zone, group: group)
            }
          } header: {
            Text("Playing in")
          } footer: {
            Text("Tap a room to add it to \(model.name(of: group)) or take it out.")
          }
        }
        Section("Switch to") {
          ForEach(model.snapshot.groups) { group in
            Button {
              model.select(group: group)
              dismiss()
            } label: {
              GroupRow(group: group, selected: group.id == model.selectedGroup?.id)
            }
            .buttonStyle(.plain)
          }
        }
        if model.snapshot.playingGroups.count > 0 {
          Section {
            Button(role: .destructive) {
              model.pauseAll()
            } label: {
              Label("Pause everything", systemImage: "pause.circle")
            }
          }
        }
      }
      .navigationTitle("Rooms")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done", systemImage: "checkmark") { dismiss() }
        }
      }
      .overlay {
        if model.snapshot.zones.isEmpty {
          ContentUnavailableView(
            "No speakers yet", systemImage: "hifispeaker.2",
            description: Text("Slipmat is looking for Sonos speakers on your network."))
        }
      }
    }
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
  }
}

private struct GroupRow: View {
  @Environment(AppModel.self) private var model
  var group: SonosKit.Group
  var selected: Bool

  var body: some View {
    HStack(spacing: 12) {
      ArtworkImage(url: group.currentTrack?.artURL, cornerRadius: 8, placeholderSymbol: symbol)
        .frame(width: 48, height: 48)
      VStack(alignment: .leading, spacing: 2) {
        Text(model.name(of: group)).font(.headline)
        Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
      }
      Spacer()
      if group.transportState.isActive {
        Image(systemName: "waveform")
          .symbolEffect(.variableColor.iterative, options: .repeating)
          .foregroundStyle(.tint)
      }
      if selected {
        Image(systemName: "checkmark").font(.headline).foregroundStyle(.tint)
      }
    }
    .contentShape(.rect)
  }

  private var symbol: String {
    group.playbackKind == .tv ? "tv" : "hifispeaker"
  }

  private var subtitle: String {
    switch group.playbackKind {
    case .tv: return "TV"
    case .lineIn: return "Line-In"
    case .idle: return "Idle"
    default:
      let track = group.currentTrack
      let text = [track?.title, track?.artist].compactMap { $0 }.joined(separator: " · ")
      let paused = group.transportState.isActive ? "" : "Paused · "
      return paused + (text.isEmpty ? "Unknown" : text)
    }
  }
}

private struct MembershipRow: View {
  @Environment(AppModel.self) private var model
  var zone: Zone
  var group: SonosKit.Group
  @State private var dragging: Double?

  var body: some View {
    let member = group.memberZoneIDs.contains(zone.id)
    VStack(alignment: .leading, spacing: 8) {
      Button {
        model.toggleMembership(zone)
      } label: {
        HStack {
          Image(systemName: member ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(member ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
            .contentTransition(.symbolEffect(.replace))
          Text(zone.name)
          if zone.unreachable {
            Text("Offline").font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
        }
        .contentShape(.rect)
      }
      .buttonStyle(.plain)
      .disabled(zone.unreachable)
      if member {
        HStack(spacing: 10) {
          Button {
            model.toggleMute(zone)
          } label: {
            Image(systemName: zone.muted ? "speaker.slash.fill" : "speaker.wave.1.fill")
              .frame(width: 22)
          }
          .buttonStyle(.plain)
          .foregroundStyle(.secondary)
          Slider(
            value: Binding(
              get: { dragging ?? Double(zone.volume) },
              set: { new in
                dragging = new
                model.setZoneVolume(zone, Int(new))
              }),
            in: 0...100,
            onEditingChanged: { editing in
              if !editing {
                Task {
                  try? await Task.sleep(for: .milliseconds(800))
                  dragging = nil
                }
              }
            }
          )
          Text("\(Int(dragging ?? Double(zone.volume)))")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(width: 26, alignment: .trailing)
        }
        .padding(.leading, 34)
      }
    }
    .animation(.snappy, value: member)
  }
}

/// The group's queue: tap to jump, drag to reorder, swipe to remove.
struct QueueSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  var groupID: String
  @State private var items: [QueueItem]
  @State private var loading: Bool
  @State private var editMode: EditMode = .inactive

  /// Opens with the queue Now Playing has been keeping fresh, so there's usually nothing to wait for.
  init(groupID: String, cached: [QueueItem]?) {
    self.groupID = groupID
    _items = State(initialValue: cached ?? [])
    _loading = State(initialValue: cached == nil)
  }

  var body: some View {
    let current = model.snapshot.group(groupID)?.queueTrackNumber
    NavigationStack {
      ScrollViewReader { proxy in
      List {
        ForEach(items) { item in
          Button {
            jump(to: item)
          } label: {
            HStack(spacing: 12) {
              ArtworkImage(url: item.track.artURL, cornerRadius: 6)
                .frame(width: 44, height: 44)
              VStack(alignment: .leading, spacing: 2) {
                Text(item.track.title ?? "Unknown")
                  .font(.body.weight(item.position == current ? .semibold : .regular))
                  .lineLimit(1)
                Text(item.track.artist ?? "")
                  .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
              }
              Spacer()
              if item.position == current {
                Image(systemName: "speaker.wave.2.fill").foregroundStyle(.tint)
              }
            }
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
          .listRowBackground(item.position == current ? Color.accentColor.opacity(0.12) : nil)
        }
        .onDelete(perform: remove)
        .onMove(perform: move)
      }
      .listStyle(.plain)
      .environment(\.editMode, $editMode)
      .onChange(of: items.isEmpty) {
        // Open with the playing track near the top rather than at track 1.
        if let current { proxy.scrollTo(current, anchor: .top) }
      }
      .onAppear {
        if let current, !items.isEmpty { proxy.scrollTo(current, anchor: .top) }
      }
      }
      .overlay {
        if loading && items.isEmpty {
          ProgressView()
        } else if items.isEmpty {
          ContentUnavailableView(
            "Queue is empty", systemImage: "list.bullet",
            description: Text("Search for music and tap a song to play it next."))
        }
      }
      .navigationTitle("Up Next")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        // One button at a time: close and Edit normally, a single Done while editing.
        if editMode.isEditing {
          ToolbarItem(placement: .confirmationAction) {
            Button("Done", systemImage: "checkmark") { withAnimation { editMode = .inactive } }
          }
        } else {
          ToolbarItem(placement: .cancellationAction) {
            Button(role: .close) { dismiss() }
          }
          ToolbarItem(placement: .primaryAction) {
            Button("Edit") { withAnimation { editMode = .active } }
              .disabled(items.isEmpty)
          }
        }
      }
      .task(id: model.snapshot.group(groupID)?.currentTrack?.uri) { await reload() }
      .refreshable { await reload() }
    }
    .presentationDetents([.large])
    .presentationDragIndicator(.visible)
  }

  @State private var edits: Task<Void, Never>?
  /// Edits shown on screen but not yet sent to Sonos.
  @State private var pendingEdits = 0

  private func reload() async {
    do {
      let fresh = try await model.household.queue(group: groupID)
      // Don't let a read finished mid-edit undo the edit on screen; the edit's own reload follows.
      guard pendingEdits == 0 else { return }
      if fresh != items { withAnimation { items = fresh } }
      model.storeQueue(fresh, for: groupID)
    } catch {
      model.show(error)
    }
    loading = false
  }

  private func jump(to item: QueueItem) {
    Haptics.tap()
    Task {
      do { try await model.household.playFromQueue(group: groupID, trackNumber: item.position) } catch {
        model.show(error)
      }
    }
  }

  // Positions come from the rows' places in `items`, which is updated straight away, rather than
  // from `QueueItem.position`, which is stale until the reload after each edit. The edits run one
  // after another so a quick second edit sees the queue the first one left.

  private func remove(_ offsets: IndexSet) {
    // Back to front so earlier removals don't shift later positions.
    let positions = offsets.map { $0 + 1 }.sorted(by: >)
    items.remove(atOffsets: offsets)
    enqueueEdit { household, group in
      for position in positions {
        try await household.removeFromQueue(group: group, trackNumber: position)
      }
    }
  }

  private func move(_ offsets: IndexSet, _ destination: Int) {
    guard let from = offsets.first else { return }
    // Sonos inserts before a 1-based position; past the end means "append".
    let start = from + 1
    let insertBefore = min(destination, items.count) + 1
    items.move(fromOffsets: offsets, toOffset: destination)
    enqueueEdit { household, group in
      try await household.reorderQueue(group: group, start: start, count: 1, insertBefore: insertBefore)
    }
  }

  private func enqueueEdit(
    _ edit: @escaping @MainActor (any SonosHousehold, String) async throws -> Void
  ) {
    let previous = edits
    pendingEdits += 1
    edits = Task {
      await previous?.value
      do { try await edit(model.household, groupID) } catch { model.show(error) }
      pendingEdits -= 1
      await reload()
    }
  }
}
