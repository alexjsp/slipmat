import SwiftUI
import UIKit

enum Haptics {
  static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
  static func success() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
  static func error() { UINotificationFeedbackGenerator().notificationOccurred(.error) }
}

enum DeviceName {
  static var current: String { UIDevice.current.name }
}

extension Color {
  /// `#rrggbb`, or one of the web app's named preset colours.
  init?(slipmat value: String?) {
    guard let value else { return nil }
    let named: [String: Color] = [
      "red": .red, "orange": .orange, "amber": .orange, "yellow": .yellow, "lime": .green,
      "green": .green, "emerald": .mint, "teal": .teal, "cyan": .cyan, "sky": .cyan, "blue": .blue,
      "indigo": .indigo, "violet": .purple, "purple": .purple, "fuchsia": .pink, "pink": .pink,
      "rose": .pink, "slate": .gray, "gray": .gray, "stone": .brown,
    ]
    if let color = named[value.lowercased()] {
      self = color
      return
    }
    var hex = value.trimmingCharacters(in: .whitespaces)
    if hex.hasPrefix("#") { hex.removeFirst() }
    guard hex.count == 6, let int = UInt32(hex, radix: 16) else { return nil }
    self = Color(
      red: Double((int >> 16) & 0xFF) / 255, green: Double((int >> 8) & 0xFF) / 255,
      blue: Double(int & 0xFF) / 255)
  }

  var hexString: String {
    let ui = UIColor(self)
    var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    ui.getRed(&r, green: &g, blue: &b, alpha: &a)
    return String(format: "#%02x%02x%02x", Int(r * 255), Int(g * 255), Int(b * 255))
  }
}

/// The web app uses Lucide icon names; show the nearest SF Symbol.
enum PresetIcon {
  static let choices: [String] = [
    "music.note", "sun.max", "moon.stars", "cup.and.saucer", "fork.knife", "figure.run", "book",
    "bed.double", "party.popper", "sparkles", "headphones", "radio", "music.mic", "guitars",
    "pianokeys", "leaf", "flame", "snowflake", "house", "sofa", "shower", "car", "gamecontroller",
    "heart",
  ]

  static func symbol(for icon: String?) -> String {
    guard let icon, !icon.isEmpty else { return "music.note" }
    if UIImage(systemName: icon) != nil { return icon }
    let lucide: [String: String] = [
      "sun": "sun.max", "sunrise": "sunrise", "sunset": "sunset", "moon": "moon.stars",
      "coffee": "cup.and.saucer", "utensils": "fork.knife", "dumbbell": "figure.run",
      "book": "book", "bed": "bed.double", "party-popper": "party.popper", "sparkles": "sparkles",
      "headphones": "headphones", "radio": "radio", "mic": "music.mic", "guitar": "guitars",
      "piano": "pianokeys", "leaf": "leaf", "flame": "flame", "snowflake": "snowflake",
      "house": "house", "home": "house", "sofa": "sofa", "bath": "shower", "car": "car",
      "gamepad-2": "gamecontroller", "heart": "heart", "music": "music.note",
      "music-2": "music.note", "disc": "opticaldisc", "baby": "figure.and.child.holdinghands",
      "tv": "tv", "cloud-rain": "cloud.rain", "trees": "tree", "star": "star",
    ]
    return lucide[icon] ?? "music.note"
  }
}
