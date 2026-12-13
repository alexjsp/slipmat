import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// Album art, kept once loaded: the same few images come round again and again on a party screen,
/// and a speaker can take many seconds to hand one over.
@MainActor
final class TVArtworkCache {
  static let shared = TVArtworkCache()
  private var images: [URL: UIImage] = [:]
  private var order: [URL] = []
  private let limit = 120

  func cached(_ url: URL) -> UIImage? { images[url] }

  func load(_ url: URL) async -> UIImage? {
    if let hit = images[url] { return hit }
    // The speaker answers 503 while it's still fetching art Slipmat hasn't kept yet.
    for attempt in 0..<4 {
      if let (data, response) = try? await URLSession.shared.data(from: url),
        let status = (response as? HTTPURLResponse)?.statusCode
      {
        if status == 200, let image = UIImage(data: data) {
          store(image, for: url)
          return image
        }
        if status != 503 { return nil }
      }
      try? await Task.sleep(for: .seconds(3 * (attempt + 1)))
    }
    return nil
  }

  private func store(_ image: UIImage, for url: URL) {
    images[url] = image
    order.append(url)
    if order.count > limit { images[order.removeFirst()] = nil }
  }
}

struct TVArtwork: View {
  var url: URL?
  var cornerRadius: CGFloat

  @State private var image: UIImage?

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        .fill(.white.opacity(0.08))
        .overlay {
          Image(systemName: "music.note")
            .font(.system(size: 48, weight: .medium))
            .foregroundStyle(.white.opacity(0.3))
        }
      if let image {
        Image(uiImage: image)
          .resizable()
          .aspectRatio(contentMode: .fill)
          .transition(.opacity)
      }
    }
    .aspectRatio(1, contentMode: .fit)
    .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
    .task(id: url) {
      guard let url else {
        image = nil
        return
      }
      if let hit = TVArtworkCache.shared.cached(url) {
        image = hit
        return
      }
      image = nil
      let loaded = await TVArtworkCache.shared.load(url)
      withAnimation(.easeInOut(duration: 0.4)) { image = loaded }
    }
  }
}

enum TVQRCode {
  /// One pixel a module; scale it up with `.interpolation(.none)` so the modules stay crisp.
  static func image(for text: String) -> UIImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage,
      let cgImage = CIContext().createCGImage(output, from: output.extent)
    else { return nil }
    return UIImage(cgImage: cgImage)
  }
}
