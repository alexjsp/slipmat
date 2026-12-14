import SwiftUI
import UIKit

@main
struct SlipmatTVApp: App {
  @State private var model = TVModel.live()
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      TVRootView()
        .environment(model)
        .preferredColorScheme(.dark)
        .onChange(of: scenePhase, initial: true) { _, phase in
          switch phase {
          case .active: model.start()
          case .background: model.suspend()
          default: break
          }
        }
    }
  }
}

/// The party, or what a room is playing, all the time. With nothing to show, it gets out of the way
/// so the Apple TV's screensaver and sleep can take over.
struct TVRootView: View {
  @Environment(TVModel.self) private var model

  var body: some View {
    @Bindable var model = model
    BurnInGuard { swapped in
      ZStack {
        switch model.screen {
        case .party(let party):
          TVPartyView(party: party, swapped: swapped).transition(.opacity)
        case .room(let group):
          TVRoomView(group: group, swapped: swapped).transition(.opacity)
        case .idle:
          TVIdleView().transition(.opacity)
        }
      }
      .animation(.easeInOut(duration: 0.8), value: ScreenKind(model.screen))
    }
    // Edge to edge, so the QR code's panel reaches the screen's edge whichever side it's on. Each
    // screen pads its own content clear of the overscan margins.
    .ignoresSafeArea()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background {
      if model.artBackdrop {
        TVBackdrop(url: model.backdropArtURL)
      } else {
        Color.black.ignoresSafeArea()
      }
    }
    .foregroundStyle(.white)
    .focusable()
    .focusEffectDisabled()
    // Select is the only way in to settings; there's nothing else to press.
    .onTapGesture { model.showSettings = true }
    .fullScreenCover(isPresented: $model.showSettings) { TVSettingsView() }
    .onChange(of: model.keepsAwake, initial: true) { _, awake in
      UIApplication.shared.isIdleTimerDisabled = awake
    }
  }

  /// Which screen, without what's on it, so the crossfade only runs when the screen changes.
  private enum ScreenKind: Equatable {
    case party, room, idle
    init(_ screen: TVModel.Screen) {
      switch screen {
      case .party: self = .party
      case .room: self = .room
      case .idle: self = .idle
      }
    }
  }
}

/// Nothing playing and no party. The screen is left to sleep, so this is only seen briefly.
struct TVIdleView: View {
  var body: some View {
    VStack(spacing: 16) {
      Text("Nothing playing")
        .font(.system(size: 48, weight: .semibold))
      Text("Press Select for settings")
        .font(.system(size: 26))
        .foregroundStyle(.white.opacity(0.5))
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .opacity(0.6)
  }
}
