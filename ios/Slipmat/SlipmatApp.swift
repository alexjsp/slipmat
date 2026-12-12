import SlipmatCore
import SonosKit
import SwiftUI

@main
struct SlipmatApp: App {
  @State private var model = AppModel.live()
  @Environment(\.scenePhase) private var scenePhase

  var body: some Scene {
    WindowGroup {
      RootView()
        .environment(model)
        .onAppear {
          IntentRuntime.appHousehold = model.household
          IntentRuntime.appStore = model.store
          IntentRuntime.appServer = model.server
        }
    }
    .onChange(of: scenePhase) { _, phase in
      switch phase {
      case .active: model.becameActive()
      case .background: model.enteredBackground()
      default: break
      }
    }
  }
}
