import CryptoKit
import SonosKit
import SwiftUI
import UIKit

/// Loaded artwork plus the colours pulled out of it, cached by URL.
struct Artwork: Equatable {
  var image: UIImage
  /// Nine colours sampled on a 3×3 grid, row by row: the mesh gradient's control points.
  var palette: [Color]
  /// Light artwork wants dark text on top of it.
  var isLight: Bool

  static func == (a: Artwork, b: Artwork) -> Bool { a.image === b.image }
}

@MainActor
final class ArtworkCache {
  static let shared = ArtworkCache()
  private let cache = NSCache<NSURL, Box>()
  private var inFlight: [URL: Task<Artwork?, Never>] = [:]

  final class Box {
    let artwork: Artwork
    init(_ artwork: Artwork) { self.artwork = artwork }
  }

  func cached(_ url: URL) -> Artwork? { cache.object(forKey: url as NSURL)?.artwork }

  /// From memory or, failing that, from the copy kept on disk: decoded right here, so a launch can
  /// show the artwork from its first frame instead of waiting on the speaker.
  func cachedOrOnDisk(_ url: URL) -> Artwork? {
    if let hit = cached(url) { return hit }
    guard let data = try? Data(contentsOf: Self.diskURL(for: url)),
      let artwork = Self.decode(data, resize: false)
    else { return nil }
    cache.setObject(Box(artwork), forKey: url as NSURL)
    return artwork
  }

  /// Artwork for `url`, a speaker's artwork address. Given the track it belongs to, an Apple
  /// Music song's artwork is also asked of Apple directly, and whichever answers first is used
  /// (and kept under `url`).
  func load(_ url: URL, for track: SonosKit.Track? = nil) async -> Artwork? {
    if let hit = cached(url) { return hit }
    if let task = inFlight[url] { return await task.value }
    let task = Task<Artwork?, Never> {
      let file = Self.diskURL(for: url)
      if let data = try? Data(contentsOf: file),
        let artwork = await Task.detached(priority: .userInitiated, operation: { Self.decode(data, resize: false) }).value
      {
        return artwork
      }
      guard let data = await Self.fetch(url, orAppleMusicArtworkFor: track) else { return nil }
      return await Task.detached(priority: .userInitiated) {
        let artwork = Self.decode(data)
        if let artwork { Self.store(artwork, at: file) }
        return artwork
      }.value
    }
    inFlight[url] = task
    let artwork = await task.value
    inFlight[url] = nil
    if let artwork { cache.setObject(Box(artwork), forKey: url as NSURL) }
    return artwork
  }

  /// The first of the two downloads to come back with an image.
  private static func fetch(_ url: URL, orAppleMusicArtworkFor track: SonosKit.Track?) async -> Data? {
    func download(_ url: URL) async -> Data? {
      // Slipmat answers 503 while a slow speaker is still finding the art; it's kept for us.
      for attempt in 0..<4 {
        guard let (data, response) = try? await artworkSession.data(from: url) else { return nil }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if status == 503, attempt < 3 {
          try? await Task.sleep(for: .seconds(2 * (attempt + 1)))
          if Task.isCancelled { return nil }
          continue
        }
        guard status < 400, !data.isEmpty else { return nil }
        return data
      }
      return nil
    }
    return await withTaskGroup(of: Data?.self) { group in
      group.addTask { await download(url) }
      if let track {
        group.addTask {
          guard let apple = await AppleMusicArtwork.url(for: track) else { return nil }
          return await download(apple)
        }
      }
      for await data in group where data != nil {
        group.cancelAll()
        return data
      }
      return nil
    }
  }

  /// Artwork has its own connections, so a page of slow art can't hold up votes and updates
  /// waiting on the same server.
  nonisolated private static let artworkSession: URLSession = {
    let configuration = URLSessionConfiguration.default
    configuration.timeoutIntervalForRequest = 20
    configuration.httpMaximumConnectionsPerHost = 4
    return URLSession(configuration: configuration)
  }()

  // MARK: Disk

  nonisolated private static let directory: URL = {
    let dir = URL.cachesDirectory.appending(path: "Artwork", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }()
  nonisolated private static let maxFilesOnDisk = 60

  nonisolated private static func diskURL(for url: URL) -> URL {
    let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
    let name = digest.map { String(format: "%02x", $0) }.joined()
    return directory.appending(path: name + ".jpg")
  }

  /// Keeps the already-resized image, so reading it back is quick, and trims the oldest files.
  nonisolated private static func store(_ artwork: Artwork, at file: URL) {
    guard let data = artwork.image.jpegData(compressionQuality: 0.85) else { return }
    try? data.write(to: file, options: .atomic)
    let fm = FileManager.default
    guard
      let files = try? fm.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.contentModificationDateKey]),
      files.count > maxFilesOnDisk
    else { return }
    let byAge = files.sorted {
      let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
      return a < b
    }
    for old in byAge.prefix(files.count - maxFilesOnDisk) { try? fm.removeItem(at: old) }
  }

  nonisolated private static func decode(_ data: Data, resize: Bool = true) -> Artwork? {
    guard let source = UIImage(data: data) else { return nil }
    let image =
      resize ? (source.preparingThumbnail(of: CGSize(width: 900, height: 900)) ?? source)
      : (source.preparingForDisplay() ?? source)
    let (palette, luminance) = sample(image)
    return Artwork(image: image, palette: palette, isLight: luminance > 0.62)
  }

  /// Push colour up so the backdrop isn't muddy: muted tints get a floor, true greys stay grey.
  nonisolated static func boost(_ sat: CGFloat) -> CGFloat {
    guard sat > 0.04 else { return sat }
    return min(1, max(sat * 1.6, 0.38))
  }

  /// Downsample to 3×3 and read each pixel, slightly saturated so the gradient isn't muddy.
  nonisolated private static func sample(_ image: UIImage) -> ([Color], Double) {
    guard let cg = image.cgImage else { return (fallbackPalette, 0) }
    let size = 3
    var pixels = [UInt8](repeating: 0, count: size * size * 4)
    guard
      let context = CGContext(
        data: &pixels, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return (fallbackPalette, 0) }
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
      UIColor(red: r, green: g, blue: b, alpha: 1).getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)
      colors.append(Color(hue: hue, saturation: Self.boost(sat), brightness: bri))
    }
    return (colors, luminance / Double(size * size))
  }

  nonisolated static let fallbackPalette: [Color] = [
    Color(red: 0.16, green: 0.10, blue: 0.30), Color(red: 0.30, green: 0.12, blue: 0.36),
    Color(red: 0.10, green: 0.14, blue: 0.32), Color(red: 0.22, green: 0.10, blue: 0.40),
    Color(red: 0.42, green: 0.16, blue: 0.42), Color(red: 0.12, green: 0.20, blue: 0.40),
    Color(red: 0.08, green: 0.08, blue: 0.20), Color(red: 0.20, green: 0.10, blue: 0.28),
    Color(red: 0.06, green: 0.10, blue: 0.22),
  ]
}

/// Loads artwork for a URL and exposes it to a view.
struct ArtworkImage: View {
  var url: URL?
  /// The speaker's track the artwork belongs to, so an Apple Music song's can come from Apple.
  var track: SonosKit.Track?
  var cornerRadius: CGFloat = 8
  var placeholderSymbol = "music.note"

  @State private var artwork: Artwork?

  var body: some View {
    Rectangle().fill(.quaternary)
      .overlay {
        if let artwork {
          Image(uiImage: artwork.image).resizable().scaledToFill()
            .transition(.opacity)
        } else {
          Image(systemName: placeholderSymbol)
            .font(.system(size: 28, weight: .medium))
            .foregroundStyle(.secondary)
        }
      }
    .clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
    .task(id: url) {
      guard let url else {
        artwork = nil
        return
      }
      if let hit = ArtworkCache.shared.cached(url) {
        artwork = hit
        return
      }
      let loaded = await ArtworkCache.shared.load(url, for: track)
      withAnimation(.easeOut(duration: 0.25)) { artwork = loaded }
    }
  }
}

/// The living background behind Now Playing: a slowly drifting mesh gradient in the colours of
/// the current artwork, with the artwork itself blurred underneath for texture.
struct ArtworkBackdrop: View {
  var artwork: Artwork?
  var animate: Bool

  var body: some View {
    let palette = artwork?.palette ?? ArtworkCache.fallbackPalette
    TimelineView(.animation(minimumInterval: 1 / 30, paused: !animate)) { context in
      let t = context.date.timeIntervalSinceReferenceDate
      ZStack {
        MeshGradient(
          width: 3, height: 3, points: Self.points(t), colors: palette,
          smoothsColors: true
        )
        .opacity(0.95)
        .background {
          if let artwork {
            Image(uiImage: artwork.image).resizable().scaledToFill()
              .blur(radius: 60).saturation(1.4).scaleEffect(1.4).opacity(0.6)
          }
        }
        .clipped()
        // Light artwork washes out white text; pull it down further.
        LinearGradient(
          colors: [.black.opacity(artwork?.isLight == true ? 0.25 : 0.05), .black.opacity(artwork?.isLight == true ? 0.6 : 0.38)],
          startPoint: .top, endPoint: .bottom)
      }
    }
    .ignoresSafeArea()
    .animation(.easeInOut(duration: 1.2), value: artwork)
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
}
