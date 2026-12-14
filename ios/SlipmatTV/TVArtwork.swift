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

  /// The artwork drawn down to `side` pixels square, kept too. Drawn straight from a 1,000-pixel
  /// original, a 64-point thumbnail skips most of the pixels and comes out jagged.
  func load(_ url: URL, side: Int) async -> UIImage? {
    let key = Self.key(url, side: side)
    if let hit = images[key] { return hit }
    guard let full = await load(url) else { return nil }
    let longest = max(full.size.width * full.scale, full.size.height * full.scale)
    guard CGFloat(side) < longest else { return full }
    let factor = CGFloat(side) / longest
    let size = CGSize(width: full.size.width * full.scale * factor, height: full.size.height * full.scale * factor)
    let thumbnail = await full.byPreparingThumbnail(ofSize: size) ?? full
    store(thumbnail, for: key)
    return thumbnail
  }

  func cached(_ url: URL, side: Int) -> UIImage? { images[Self.key(url, side: side)] }

  private static func key(_ url: URL, side: Int) -> URL {
    url.appending(queryItems: [URLQueryItem(name: "slipmat-side", value: String(side))])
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
  /// How many pixels across it's drawn, to load it at that size.
  @State private var side = 0
  @Environment(\.displayScale) private var displayScale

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
    .onGeometryChange(for: Int.self) { Int(($0.size.width * displayScale).rounded(.up)) } action: {
      side = $0
    }
    .task(id: Request(url: url, side: side)) {
      guard let url, side > 0 else {
        if url == nil { image = nil }
        return
      }
      if let hit = TVArtworkCache.shared.cached(url, side: side) {
        image = hit
        return
      }
      let loaded = await TVArtworkCache.shared.load(url, side: side)
      withAnimation(.easeInOut(duration: 0.4)) { image = loaded }
    }
  }
}

private struct Request: Equatable {
  var url: URL?
  var side: Int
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
