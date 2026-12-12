import Foundation
import SlipmatCore
import SonosKit

/// Storage both the app and the Control Center extension can see.
enum AppGroup {
  static let id = "group.com.homegrownsoftware.slipmat"
  static let keychainService = "com.homegrownsoftware.slipmat"
  static let keychainAccessGroup = "2G974K78BH.com.homegrownsoftware.slipmat.shared"

  static var containerURL: URL {
    if let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id) {
      return url
    }
    // Unsigned builds (previews, some simulator runs) have no group container.
    let fallback = URL.applicationSupportDirectory.appending(path: "Slipmat", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
    return fallback
  }

  static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }

  /// `SLIPMAT_FAKE_SONOS=1` or the `-fake` launch argument runs against the in-memory household.
  static var usesFakeHousehold: Bool {
    let env = ProcessInfo.processInfo.environment
    return env["SLIPMAT_FAKE_SONOS"] == "1" || ProcessInfo.processInfo.arguments.contains("-fake")
      || env["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
  }
}
