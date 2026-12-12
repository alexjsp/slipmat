import AppIntents
import Foundation
import SlipmatCore
import SonosKit

/// Runs intent work against the app's own household when the app is alive, or a short-lived one
/// when an intent fires from Control Center or Shortcuts with the app suspended.
enum IntentRuntime {
  @MainActor static var appHousehold: (any SonosHousehold)?
  /// The app's store and server connection, so an intent run inside the app doesn't open a second
  /// copy of the store file and sync it behind the app's back.
  @MainActor static var appStore: PresetStore?
  @MainActor static var appServer: ServerConnection?

  /// Runs `body` against fresh household state. The app's household may be suspended with a
  /// snapshot from when it went to the background, so it's re-read first. Without the app, a
  /// one-shot household is started for the call and suspended afterwards.
  @MainActor static func withHousehold<T>(
    _ body: @MainActor (any SonosHousehold) async throws -> T
  ) async throws -> T {
    if let appHousehold {
      await appHousehold.refresh()
      return try await body(appHousehold)
    }
    let household = HouseholdFactory.make(subscribesToEvents: false)
    await household.start()
    do {
      // The cached speaker locations usually answer well inside this.
      for _ in 0..<40 where !household.currentSnapshot.ready {
        try await Task.sleep(for: .milliseconds(100))
      }
      guard household.currentSnapshot.ready else { throw IntentError.noSpeakers }
      HouseholdFactory.remember(household)
      let result = try await body(household)
      await household.suspend()
      return result
    } catch {
      await household.suspend()
      throw error
    }
  }

  /// The group a "play/pause" without a target means: the same choice the app makes on launch.
  @MainActor static func defaultGroup(in household: any SonosHousehold) throws -> SonosKit.Group {
    let snapshot = household.currentSnapshot
    let memory = LastGroupMemory(defaults: AppGroup.defaults)
    if let id = DefaultGroupPicker.pick(snapshot: snapshot, lastGroupZoneID: memory.zoneID),
      let group = snapshot.group(id) ?? snapshot.group(containing: id)
    {
      return group
    }
    if let zone = memory.zoneID, let group = snapshot.group(containing: zone) { return group }
    if let group = snapshot.playingGroups.first ?? snapshot.groups.first { return group }
    throw IntentError.noSpeakers
  }

  @MainActor static func presetStore() -> PresetStore {
    appStore ?? PresetStore(directory: AppGroup.containerURL)
  }

  @MainActor static func server(store: PresetStore) -> ServerConnection {
    appServer
      ?? ServerConnection(
        store: store, defaults: AppGroup.defaults, keychainService: AppGroup.keychainService,
        keychainAccessGroup: AppGroup.keychainAccessGroup, deviceName: "Slipmat")
  }
}

enum IntentError: Error, CustomLocalizedStringResourceConvertible {
  case noSpeakers, presetMissing, needsServer

  var localizedStringResource: LocalizedStringResource {
    switch self {
    case .noSpeakers: "Couldn't find your Sonos speakers. Are you on your home Wi-Fi?"
    case .presetMissing: "That preset no longer exists."
    case .needsServer: "This preset winds down, so it needs your paired Slipmat server."
    }
  }
}

// MARK: Presets

nonisolated struct PresetEntity: AppEntity, Identifiable {
  static let typeDisplayRepresentation: TypeDisplayRepresentation = "Preset"
  static let defaultQuery = PresetQuery()
  var id: String
  var name: String
  var symbol: String

  var displayRepresentation: DisplayRepresentation {
    DisplayRepresentation(title: "\(name)", image: .init(systemName: symbol))
  }

  init(_ preset: Preset) {
    id = preset.id
    name = preset.name
    symbol = PresetSymbol.symbol(for: preset.icon)
  }
}

struct PresetQuery: EntityQuery, EntityStringQuery {
  @MainActor func entities(for identifiers: [String]) async throws -> [PresetEntity] {
    IntentRuntime.presetStore().presets.filter { identifiers.contains($0.id) }.map(PresetEntity.init)
  }

  @MainActor func entities(matching string: String) async throws -> [PresetEntity] {
    IntentRuntime.presetStore().presets
      .filter { $0.name.localizedCaseInsensitiveContains(string) }.map(PresetEntity.init)
  }

  @MainActor func suggestedEntities() async throws -> [PresetEntity] {
    IntentRuntime.presetStore().presets.map(PresetEntity.init)
  }
}

/// SF Symbol for a preset icon; the app has a richer mapping, this one is enough for intents.
nonisolated enum PresetSymbol {
  static func symbol(for icon: String?) -> String {
    guard let icon, !icon.isEmpty, !icon.contains("-") || icon.contains(".") else { return "music.note" }
    return icon.contains(".") || ["sparkles", "leaf", "flame", "snowflake", "house", "sofa", "car", "heart", "book", "radio", "headphones", "pianokeys", "guitars"].contains(icon)
      ? icon : "music.note"
  }
}

struct ActivatePresetIntent: AppIntent, AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Start Preset"
  static let description = IntentDescription("Groups the preset's rooms, sets their volumes and starts its music.")

  @Parameter(title: "Preset") var preset: PresetEntity

  init() {}
  init(preset: PresetEntity) { self.preset = preset }

  static var parameterSummary: some ParameterSummary { Summary("Start \(\.$preset)") }

  @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
    let store = IntentRuntime.presetStore()
    guard let preset = store.preset(id: self.preset.id) else { throw IntentError.presetMissing }
    if preset.requiresServer {
      let server = IntentRuntime.server(store: store)
      guard server.isPaired else { throw IntentError.needsServer }
      try await server.activateOnServer(preset.id)
    } else {
      _ = try await IntentRuntime.withHousehold { household in
        try await PresetActivator(household: household).activate(preset, blocklist: store.blocklist)
      }
    }
    if let zone = preset.coordinatorZone?.zoneId { LastGroupMemory(defaults: AppGroup.defaults).remember(zone) }
    return .result(dialog: "Started \(preset.name).")
  }
}

// MARK: Transport

struct PlayPauseIntent: AppIntent, AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Play or Pause"
  static let description = IntentDescription("Plays or pauses the room Slipmat is controlling.")

  @MainActor func perform() async throws -> some IntentResult {
    try await IntentRuntime.withHousehold { household in
      let group = try IntentRuntime.defaultGroup(in: household)
      if group.transportState.isActive {
        try await household.pause(group: group.id)
      } else {
        try await household.play(group: group.id)
      }
    }
    return .result()
  }
}

/// Explicit play/pause for Control Center's toggle, which says which state it wants.
struct SetPlayingIntent: SetValueIntent, AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Set Playing"
  @Parameter(title: "Playing") var value: Bool

  @MainActor func perform() async throws -> some IntentResult {
    try await IntentRuntime.withHousehold { household in
      let group = try IntentRuntime.defaultGroup(in: household)
      if value { try await household.play(group: group.id) } else { try await household.pause(group: group.id) }
    }
    return .result()
  }
}

struct NextTrackIntent: AppIntent, AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Next Track"

  @MainActor func perform() async throws -> some IntentResult {
    try await IntentRuntime.withHousehold { household in
      try await household.next(group: IntentRuntime.defaultGroup(in: household).id)
    }
    return .result()
  }
}

struct ChangeVolumeIntent: AppIntent, AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Change Volume"
  static let description = IntentDescription("Turns the room Slipmat is controlling up or down.")

  @Parameter(title: "Change", default: 5, inclusiveRange: (-50, 50)) var change: Int

  init() {}
  init(change: Int) { self.change = change }

  static var parameterSummary: some ParameterSummary { Summary("Change volume by \(\.$change)") }

  @MainActor func perform() async throws -> some IntentResult {
    try await IntentRuntime.withHousehold { household in
      let group = try IntentRuntime.defaultGroup(in: household)
      try await household.setGroupVolume(group: group.id, max(0, min(100, group.volume + change)))
    }
    return .result()
  }
}

struct PauseAllIntent: AppIntent, AudioPlaybackIntent {
  static let title: LocalizedStringResource = "Pause Everything"
  static let description = IntentDescription("Pauses every room playing music. TV audio is left alone.")

  @MainActor func perform() async throws -> some IntentResult & ProvidesDialog {
    let paused = try await IntentRuntime.withHousehold { household in
      let groups = household.currentSnapshot.playingGroups.filter { $0.playbackKind != .tv && $0.playbackKind != .lineIn }
      for group in groups { try await household.pause(group: group.id) }
      return groups.count
    }
    return .result(dialog: paused == 0 ? "Nothing was playing." : "Paused.")
  }
}

struct SlipmatShortcuts: AppShortcutsProvider {
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: ActivatePresetIntent(), phrases: ["Start \(\.$preset) in \(.applicationName)", "Play \(\.$preset) with \(.applicationName)"],
      shortTitle: "Start Preset", systemImageName: "play.circle")
    AppShortcut(
      intent: PlayPauseIntent(), phrases: ["Play or pause \(.applicationName)", "Toggle \(.applicationName)"],
      shortTitle: "Play/Pause", systemImageName: "playpause")
    AppShortcut(
      intent: PauseAllIntent(), phrases: ["Pause everything with \(.applicationName)", "Pause all \(.applicationName)"],
      shortTitle: "Pause Everything", systemImageName: "pause.circle")
    AppShortcut(
      intent: ChangeVolumeIntent(change: 5), phrases: ["Turn up \(.applicationName)"],
      shortTitle: "Volume Up", systemImageName: "speaker.wave.3")
    AppShortcut(
      intent: ChangeVolumeIntent(change: -5), phrases: ["Turn down \(.applicationName)"],
      shortTitle: "Volume Down", systemImageName: "speaker.wave.1")
  }
}
