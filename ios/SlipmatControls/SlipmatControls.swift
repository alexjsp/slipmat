import AppIntents
import SlipmatCore
import SonosKit
import SwiftUI
import WidgetKit

@main
struct SlipmatControlsBundle: WidgetBundle {
  var body: some Widget {
    PlayPauseControl()
    PresetControl()
    PauseAllControl()
  }
}

/// Play/pause for whichever room Slipmat would open on.
struct PlayPauseControl: ControlWidget {
  static let kind = "com.homegrownsoftware.slipmat.playpause"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind, provider: PlayingProvider()) { playing in
      ControlWidgetToggle("Sonos", isOn: playing, action: SetPlayingIntent()) { isOn in
        Label(isOn ? "Playing" : "Paused", systemImage: isOn ? "pause.fill" : "play.fill")
      }
    }
    .displayName("Play / Pause")
    .description("Play or pause the room Slipmat is controlling.")
  }
}

struct PlayingProvider: ControlValueProvider {
  var previewValue: Bool { false }

  @MainActor func currentValue() async throws -> Bool {
    try await IntentRuntime.withHousehold { household in
      try IntentRuntime.defaultGroup(in: household).transportState.isActive
    }
  }
}

/// One tap to start a chosen preset.
struct PresetControl: ControlWidget {
  static let kind = "com.homegrownsoftware.slipmat.preset"

  var body: some ControlWidgetConfiguration {
    AppIntentControlConfiguration(kind: Self.kind, intent: ConfigurePresetControlIntent.self) { config in
      ControlWidgetButton(action: ActivatePresetIntent(preset: config.preset ?? PresetEntity.placeholder)) {
        Label(config.preset?.name ?? "Choose Preset", systemImage: config.preset?.symbol ?? "square.grid.2x2")
      }
    }
    .displayName("Start Preset")
    .description("Start one of your Slipmat presets.")
    .promptsForUserConfiguration()
  }
}

struct ConfigurePresetControlIntent: ControlConfigurationIntent {
  static let title: LocalizedStringResource = "Choose Preset"
  @Parameter(title: "Preset") var preset: PresetEntity?
}

struct PauseAllControl: ControlWidget {
  static let kind = "com.homegrownsoftware.slipmat.pauseall"

  var body: some ControlWidgetConfiguration {
    StaticControlConfiguration(kind: Self.kind) {
      ControlWidgetButton(action: PauseAllIntent()) {
        Label("Pause Everything", systemImage: "pause.circle.fill")
      }
    }
    .displayName("Pause Everything")
    .description("Pause every room playing music.")
  }
}

extension PresetEntity {
  static var placeholder: PresetEntity {
    PresetEntity(Preset(id: "none", name: "Preset", zones: []))
  }
}
