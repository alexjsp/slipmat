import SwiftUI
import UIKit

/// Behind the screen, when chosen in settings: like Now Playing on the phone, a slowly drifting
/// mesh gradient in the artwork's colours, with the artwork itself blurred underneath. It never
/// stops moving, which suits a screen that's on all evening.
struct TVBackdrop: View {
  var url: URL?

  @State private var art: Art?

  var body: some View {
    let palette = art?.palette ?? Self.fallbackPalette
    TimelineView(.animation(minimumInterval: 1 / 30)) { context in
      let t = context.date.timeIntervalSinceReferenceDate
      ZStack {
        Color.black
        if let art {
          Image(uiImage: art.image).resizable().scaledToFill()
            .blur(radius: 80).saturation(1.4).scaleEffect(1.4).opacity(0.6)
        }
        MeshGradient(width: 3, height: 3, points: Self.points(t), colors: palette, smoothsColors: true)
          .opacity(0.85)
        // Darker than the phone's: the text is read from across the room, over any artwork.
        LinearGradient(
          colors: [.black.opacity(art?.isLight == true ? 0.45 : 0.3), .black.opacity(art?.isLight == true ? 0.7 : 0.55)],
          startPoint: .top, endPoint: .bottom)
      }
      .clipped()
    }
    .ignoresSafeArea()
    .animation(.easeInOut(duration: 1.5), value: art)
    .task(id: url) {
      guard let url, let image = await TVArtworkCache.shared.load(url) else { return }
      art = Art(image: image)
    }
  }

  struct Art: Equatable {
    var image: UIImage
    var palette: [Color]
    var isLight: Bool

    init(image: UIImage) {
      self.image = image
      (palette, isLight) = TVBackdrop.sample(image)
    }

    static func == (a: Art, b: Art) -> Bool { a.image === b.image }
  }

  /// The four corners stay put; the edges and centre wander on slow, out-of-phase orbits.
  static func points(_ t: TimeInterval) -> [SIMD2<Float>] {
    func wobble(_ speed: Double, _ phase: Double, _ amount: Float) -> Float {
      Float(sin(t * speed + phase)) * amount
    }
    return [
      [0, 0], [0.5 + wobble(0.21, 0, 0.12), 0], [1, 0],
      [0, 0.5 + wobble(0.17, 1, 0.12)],
      [0.5 + wobble(0.23, 2, 0.16), 0.5 + wobble(0.19, 3, 0.16)],
      [1, 0.5 + wobble(0.15, 4, 0.12)],
      [0, 1], [0.5 + wobble(0.2, 5, 0.12), 1], [1, 1],
    ]
  }

  /// The artwork shrunk to 3×3, a colour for each point of the mesh, nudged up in saturation so
  /// the gradient isn't muddy; and whether it's light overall.
  static func sample(_ image: UIImage) -> ([Color], Bool) {
    guard let cg = image.cgImage else { return (fallbackPalette, false) }
    let size = 3
    var pixels = [UInt8](repeating: 0, count: size * size * 4)
    guard
      let context = CGContext(
        data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return (fallbackPalette, false) }
    context.interpolationQuality = .medium
    context.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
    var colors: [Color] = []
    var luminance = 0.0
    for i in 0..<(size * size) {
      let r = Double(pixels[i * 4]) / 255
      let g = Double(pixels[i * 4 + 1]) / 255
      let b = Double(pixels[i * 4 + 2]) / 255
      luminance += 0.2126 * r + 0.7152 * g + 0.0722 * b
      var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, alpha: CGFloat = 0
      UIColor(red: r, green: g, blue: b, alpha: 1)
        .getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)
      // Muted tints get a floor; true greys stay grey.
      let boosted = sat > 0.04 ? min(1, max(sat * 1.6, 0.38)) : sat
      colors.append(Color(hue: hue, saturation: boosted, brightness: bri))
    }
    return (colors, luminance / Double(size * size) > 0.62)
  }

  static let fallbackPalette: [Color] = [
    Color(red: 0.16, green: 0.10, blue: 0.30), Color(red: 0.30, green: 0.12, blue: 0.36),
    Color(red: 0.10, green: 0.14, blue: 0.32), Color(red: 0.22, green: 0.10, blue: 0.40),
    Color(red: 0.42, green: 0.16, blue: 0.42), Color(red: 0.12, green: 0.20, blue: 0.40),
    Color(red: 0.08, green: 0.08, blue: 0.20), Color(red: 0.20, green: 0.10, blue: 0.28),
    Color(red: 0.06, green: 0.10, blue: 0.22),
  ]
}
