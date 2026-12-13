import Foundation
import MusicKit
import OSLog
import SonosKit

/// A song's lyrics, line by line. Timed lyrics carry each line's start, for following along.
struct Lyrics: Equatable, Sendable {
  struct Line: Identifiable, Equatable, Sendable {
    var id: Int
    var start: TimeInterval?
    var text: String
  }

  enum Source: String, Sendable {
    case appleMusic = "Apple Music"
    case lrclib = "LRCLIB"
  }

  var lines: [Line]
  var source: Source
  var isTimed: Bool { lines.contains { $0.start != nil } }

  /// The line being sung at `time`: the last one that has started.
  func currentLineID(at time: TimeInterval) -> Int? {
    guard isTimed else { return nil }
    return lines.last { ($0.start ?? .infinity) <= time }?.id
  }
}

/// Finds lyrics for the playing track: Apple Music's own when the catalogue will hand them over
/// (timed, from the same source the Music app uses), otherwise LRCLIB, an open database of timed
/// lyrics looked up by title, artist, album and length.
@MainActor
final class LyricsProvider {
  static let shared = LyricsProvider()
  private var cache: [String: Lyrics?] = [:]
  private let log = Logger(subsystem: "com.homegrownsoftware.slipmat", category: "lyrics")

  /// Nil when neither source has lyrics for the track.
  func lyrics(for track: SonosKit.Track) async -> Lyrics? {
    if let hit = cache[track.uri] { return hit }
    var found: Lyrics?
    if let song = SonosURIs.appleMusicSong(in: track.uri), let id = await AppleMusicIDs.catalogID(for: song) {
      do { found = try await Self.appleMusic(songID: id) } catch {
        log.info("Apple Music lyrics unavailable for \(id): \(String(describing: error))")
      }
    }
    if found == nil {
      do { found = try await Self.lrclib(track) } catch {
        log.info("LRCLIB lookup failed: \(String(describing: error))")
      }
    }
    cache[track.uri] = found
    return found
  }

  // MARK: Apple Music

  /// The catalogue's lyrics endpoint, which returns TTML. Apple doesn't document it and may refuse
  /// it to third-party apps, in which case this throws and LRCLIB is used instead.
  private static func appleMusic(songID: String) async throws -> Lyrics? {
    guard MusicAuthorization.currentStatus == .authorized else { return nil }
    let storefront = try await MusicDataRequest.currentCountryCode
    let url = URL(string: "https://api.music.apple.com/v1/catalog/\(storefront)/songs/\(songID)/lyrics")!
    let response = try await MusicDataRequest(urlRequest: URLRequest(url: url)).response()
    struct Body: Decodable {
      struct Item: Decodable {
        struct Attributes: Decodable { var ttml: String? }
        var attributes: Attributes?
      }
      var data: [Item]
    }
    let body = try JSONDecoder().decode(Body.self, from: response.data)
    guard let ttml = body.data.first?.attributes?.ttml else { return nil }
    let lines = TTMLParser.lines(ttml)
    return lines.isEmpty ? nil : Lyrics(lines: lines, source: .appleMusic)
  }

  // MARK: LRCLIB

  private struct LRCLIBRecord: Decodable {
    var syncedLyrics: String?
    var plainLyrics: String?
    var instrumental: Bool?
  }

  private static func lrclib(_ track: SonosKit.Track) async throws -> Lyrics? {
    guard let title = track.title, let artist = track.artist else { return nil }
    // An exact match first (LRCLIB wants the length within a couple of seconds), then a search,
    // which copes with titles Sonos decorates, like "Song (Remastered 2011)".
    if let duration = track.duration, duration > 0 {
      var items = [
        URLQueryItem(name: "track_name", value: title),
        URLQueryItem(name: "artist_name", value: artist),
        URLQueryItem(name: "duration", value: String(Int(duration.rounded()))),
      ]
      if let album = track.album { items.append(URLQueryItem(name: "album_name", value: album)) }
      if let record: LRCLIBRecord = try await lrclibRequest("get", items), let lyrics = lyrics(from: record) {
        return lyrics
      }
    }
    let records: [LRCLIBRecord] =
      try await lrclibRequest(
        "search",
        [
          URLQueryItem(name: "track_name", value: cleanTitle(title)),
          URLQueryItem(name: "artist_name", value: artist),
        ]) ?? []
    let best = records.first { $0.syncedLyrics?.isEmpty == false } ?? records.first
    return best.flatMap(lyrics(from:))
  }

  /// Nil for a 404, which is how LRCLIB says it has nothing.
  private static func lrclibRequest<T: Decodable>(_ endpoint: String, _ items: [URLQueryItem]) async throws -> T? {
    var components = URLComponents(string: "https://lrclib.net/api/\(endpoint)")!
    components.queryItems = items
    var request = URLRequest(url: components.url!)
    // LRCLIB asks clients to name themselves.
    request.setValue("Slipmat iOS", forHTTPHeaderField: "User-Agent")
    request.timeoutInterval = 10
    let (data, response) = try await URLSession.shared.data(for: request)
    if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
    return try JSONDecoder().decode(T.self, from: data)
  }

  private static func lyrics(from record: LRCLIBRecord) -> Lyrics? {
    if record.instrumental == true { return nil }
    if let synced = record.syncedLyrics, case let lines = LRCParser.lines(synced), !lines.isEmpty {
      return Lyrics(lines: lines, source: .lrclib)
    }
    guard let plain = record.plainLyrics, !plain.isEmpty else { return nil }
    let lines = plain.components(separatedBy: .newlines).enumerated().map {
      Lyrics.Line(id: $0.offset, start: nil, text: $0.element)
    }
    return Lyrics(lines: lines, source: .lrclib)
  }

  /// "Song (Remastered 2011)" and "Song - 2011 Remaster" → "Song".
  static func cleanTitle(_ title: String) -> String {
    var t = title
    if let range = t.range(of: #"\s*[\(\[][^\)\]]*(remaster|version|edit|mix|live|mono|stereo|feat)[^\)\]]*[\)\]]"#, options: [.regularExpression, .caseInsensitive]) {
      t.removeSubrange(range)
    }
    if let range = t.range(of: #"\s+-\s+.*(remaster|version|edit|mix|live|mono|stereo).*$"#, options: [.regularExpression, .caseInsensitive]) {
      t.removeSubrange(range)
    }
    return t.trimmingCharacters(in: .whitespaces)
  }
}

/// `[mm:ss.xx] words` lines; a line may carry several timestamps, and tags like `[ar:…]` are skipped.
enum LRCParser {
  static func lines(_ lrc: String) -> [Lyrics.Line] {
    var timed: [(TimeInterval, String)] = []
    let stamp = /\[(\d+):(\d+(?:\.\d+)?)\]/
    for raw in lrc.components(separatedBy: .newlines) {
      var rest = Substring(raw)
      var starts: [TimeInterval] = []
      while let match = rest.prefixMatch(of: stamp) {
        if let minutes = Double(match.1), let seconds = Double(match.2) { starts.append(minutes * 60 + seconds) }
        rest = rest[match.range.upperBound...]
      }
      let text = rest.trimmingCharacters(in: .whitespaces)
      for start in starts { timed.append((start, text)) }
    }
    return timed.sorted { $0.0 < $1.0 }.enumerated().map {
      Lyrics.Line(id: $0.offset, start: $0.element.0, text: $0.element.1)
    }
  }
}

/// Apple's TTML: one `<p begin="…">` per line, its words possibly split into timed `<span>`s.
final class TTMLParser: NSObject, XMLParserDelegate {
  private var lines: [Lyrics.Line] = []
  private var current: (start: TimeInterval?, text: String)?
  private var depthInBackground = 0

  static func lines(_ ttml: String) -> [Lyrics.Line] {
    let delegate = TTMLParser()
    let parser = XMLParser(data: Data(ttml.utf8))
    parser.delegate = delegate
    parser.parse()
    return delegate.lines
  }

  func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
    if name == "p" {
      current = (attributes["begin"].flatMap(Self.time), "")
    } else if name == "span", attributes["ttm:role"] == "x-bg" || depthInBackground > 0 {
      // Backing vocals: leave them out rather than run them into the main line.
      depthInBackground += 1
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    guard depthInBackground == 0 else { return }
    current?.text += string
  }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
    if name == "span", depthInBackground > 0 {
      depthInBackground -= 1
    } else if name == "p", let line = current {
      let text = line.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      lines.append(Lyrics.Line(id: lines.count, start: line.start, text: text))
      current = nil
    }
  }

  /// "12.345", "12.345s", "1:02.345" or "00:01:02.345".
  static func time(_ value: String) -> TimeInterval? {
    let trimmed = value.hasSuffix("s") ? String(value.dropLast()) : value
    var total: TimeInterval = 0
    for part in trimmed.split(separator: ":") {
      guard let n = Double(part) else { return nil }
      total = total * 60 + n
    }
    return total
  }
}
