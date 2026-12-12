import Foundation

/// A minimal DIDL-Lite reader, a port of the server's `didl.ts`.
///
/// It scans the raw text rather than using an XML parser because two details matter and an XML
/// parser loses both:
///
/// - `<res>` is percent-encoded (`…libraryplaylist%3ap.ODDB4sx0v5W`). It is entity-decoded once
///   (`&amp;` → `&`) and never percent-decoded; Sonos rejects the decoded form.
/// - `<r:resMD>` carries the container's own metadata, including the
///   `<desc id="cdudn">SA_RINCON…-Token</desc>` service token. It is kept exactly as sent, still
///   XML-encoded. Enqueue a container without it and Sonos answers UPnP 800.
public struct DIDLEntry: Sendable, Hashable {
  public var id: String
  public var parentID: String?
  public var title: String
  /// Entity-decoded but never percent-decoded.
  public var res: String?
  public var protocolInfo: String?
  public var duration: TimeInterval?
  public var upnpClass: String?
  public var albumArtURI: String?
  public var creator: String?
  public var album: String?
  /// `r:streamContent`: what a radio station says is on now.
  public var streamContent: String?
  /// The entry's own `<item>`/`<container>` element, verbatim (unescaped XML).
  public var raw: String
  /// The `r:resMD` block, still XML-encoded.
  public var resMD: String?

  public var isContainer: Bool { upnpClass?.hasPrefix("object.container") ?? false }
}

public enum DIDL {
  public static let documentOpen =
    #"<DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/""#
    + #" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/""#
    + #" xmlns:r="urn:schemas-rinconnetworks-com:metadata-1-0/""#
    + #" xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/">"#

  /// Parses a DIDL-Lite document. Accepts it either as XML or still entity-encoded once
  /// (as it sits inside a SOAP body).
  public static func parse(_ input: String) -> [DIDLEntry] {
    let trimmed = input.drop { $0.isWhitespace }
    let xml = trimmed.hasPrefix("&lt;") ? XMLEntities.decode(input) : input
    var entries: [DIDLEntry] = []
    var searchFrom = xml.startIndex
    while let open = nextElementStart(in: xml, from: searchFrom) {
      let (tag, tagStart, start) = open
      guard let attrsEnd = xml[start...].firstIndex(of: ">") else { break }
      let close = "</\(tag)>"
      let selfClosing = xml[xml.index(before: attrsEnd)] == "/"
      let elementEnd: String.Index
      let body: Substring
      if selfClosing {
        elementEnd = xml.index(after: attrsEnd)
        body = ""
      } else {
        guard let closeRange = xml.range(of: close, range: xml.index(after: attrsEnd)..<xml.endIndex)
        else { break }
        elementEnd = closeRange.upperBound
        body = xml[xml.index(after: attrsEnd)..<closeRange.lowerBound]
      }
      let attrs = xml[start..<attrsEnd]
      let resElement = element(body, "res")
      entries.append(
        DIDLEntry(
          id: attribute(attrs, "id").map(XMLEntities.decode) ?? "",
          parentID: attribute(attrs, "parentID").map(XMLEntities.decode),
          title: XMLEntities.decode(tagContent(body, "dc:title") ?? ""),
          res: resElement.map { XMLEntities.decode(String($0.content)) }.flatMap { $0.isEmpty ? nil : $0 },
          protocolInfo: resElement.flatMap { attribute($0.attributes, "protocolInfo") },
          duration: resElement.flatMap { SonosTime.parse(attribute($0.attributes, "duration")) },
          upnpClass: tagContent(body, "upnp:class").map(XMLEntities.decode),
          albumArtURI: tagContent(body, "upnp:albumArtURI").map(XMLEntities.decode),
          creator: tagContent(body, "dc:creator").map(XMLEntities.decode),
          album: tagContent(body, "upnp:album").map(XMLEntities.decode),
          streamContent: tagContent(body, "r:streamContent").map(XMLEntities.decode)
            .flatMap { $0.isEmpty ? nil : $0 },
          raw: String(xml[tagStart..<elementEnd]),
          resMD: tagContent(body, "r:resMD")
        ))
      searchFrom = elementEnd
    }
    return entries
  }

  /// Wraps one raw `<item>`/`<container>` element as a standalone, unescaped DIDL-Lite document.
  public static func document(wrapping rawElement: String) -> String {
    "\(documentOpen)\(rawElement)</DIDL-Lite>"
  }

  /// The `SA_RINCON…-Token` from a container's metadata (encoded or not).
  public static func cdudn(in metadata: String?) -> String? {
    guard let metadata else { return nil }
    let xml = metadata.contains("&lt;") ? XMLEntities.decode(metadata) : metadata
    guard let desc = xml.range(of: #"<desc id="cdudn""#),
      let gt = xml[desc.upperBound...].firstIndex(of: ">"),
      let end = xml[gt...].range(of: "</desc>")
    else { return nil }
    return String(xml[xml.index(after: gt)..<end.lowerBound])
  }

  // MARK: Scanning

  /// The next `<item ` or `<container ` at or after `from`. Returns the tag and the index just
  /// after the tag name (where attributes begin).
  private static func nextElementStart(in xml: String, from: String.Index)
    -> (tag: String, tagStart: String.Index, start: String.Index)?
  {
    var best: (String, Range<String.Index>)?
    for tag in ["item", "container"] {
      var cursor = from
      while let range = xml.range(of: "<\(tag)", range: cursor..<xml.endIndex) {
        let next = range.upperBound
        if next < xml.endIndex, xml[next] == " " || xml[next] == ">" || xml[next] == "\n" {
          if best == nil || range.lowerBound < best!.1.lowerBound { best = (tag, range) }
          break
        }
        cursor = next
      }
    }
    guard let best else { return nil }
    return (best.0, best.1.lowerBound, best.1.upperBound)
  }

  private static func element(_ source: Substring, _ tag: String)
    -> (attributes: Substring, content: Substring)?
  {
    var cursor = source.startIndex
    while let open = source.range(of: "<\(tag)", range: cursor..<source.endIndex) {
      let next = open.upperBound
      guard next < source.endIndex else { return nil }
      if source[next] == ">" || source[next] == " " {
        guard let gt = source[next...].firstIndex(of: ">") else { return nil }
        if source[source.index(before: gt)] == "/" { return (source[next..<gt], "") }
        guard
          let close = source.range(of: "</\(tag)>", range: source.index(after: gt)..<source.endIndex)
        else { return nil }
        return (source[next..<gt], source[source.index(after: gt)..<close.lowerBound])
      }
      cursor = next
    }
    return nil
  }

  private static func tagContent(_ source: Substring, _ tag: String) -> String? {
    element(source, tag).map { String($0.content) }
  }

  private static func attribute(_ source: Substring, _ name: String) -> String? {
    var cursor = source.startIndex
    while let range = source.range(of: "\(name)=\"", range: cursor..<source.endIndex) {
      // Make sure this is the whole attribute name, not the tail of another (`parentID` vs `id`).
      if range.lowerBound == source.startIndex || source[source.index(before: range.lowerBound)].isWhitespace {
        guard let end = source[range.upperBound...].firstIndex(of: "\"") else { return nil }
        return String(source[range.upperBound..<end])
      }
      cursor = range.upperBound
    }
    return nil
  }
}

extension BrowseItem {
  /// Builds a browse row from a DIDL entry, resolving relative art against the speaker.
  init(entry: DIDLEntry, baseURL: URL?) {
    self.init(
      id: entry.id,
      parentID: entry.parentID,
      title: entry.title.isEmpty ? "Unknown" : entry.title,
      subtitle: entry.creator ?? entry.album,
      artURL: SonosURL.art(entry.albumArtURI, baseURL: baseURL),
      uri: entry.res,
      resMD: entry.resMD,
      upnpClass: entry.upnpClass ?? "object.item",
      isContainer: entry.isContainer,
      metadata: entry.resMD.map(XMLEntities.decode) ?? DIDL.document(wrapping: entry.raw)
    )
  }
}

extension Track {
  init?(entry: DIDLEntry?, uri: String?, baseURL: URL?, duration: TimeInterval? = nil) {
    guard let uri = uri ?? entry?.res, !uri.isEmpty || entry != nil else { return nil }
    if let entry, let streamContent = entry.streamContent {
      // Radio: the item title is the station; streamContent is what is on now.
      let parts = streamContent.components(separatedBy: " - ")
      self.init(
        uri: uri,
        title: parts.count >= 2 ? parts.dropFirst().joined(separator: " - ") : streamContent,
        artist: parts.count >= 2 ? parts[0] : entry.creator,
        album: entry.title.isEmpty ? entry.album : entry.title,
        artURL: SonosURL.art(entry.albumArtURI, baseURL: baseURL),
        duration: duration ?? entry.duration)
      return
    }
    self.init(
      uri: uri,
      title: entry.flatMap { $0.title.isEmpty ? nil : $0.title },
      artist: entry?.creator,
      album: entry?.album,
      artURL: SonosURL.art(entry?.albumArtURI, baseURL: baseURL),
      duration: duration ?? entry?.duration)
  }
}

enum SonosURL {
  /// Absolute art URL. Relative paths (`/getaa?…`) resolve against the speaker.
  static func art(_ value: String?, baseURL: URL?) -> URL? {
    guard let value, !value.isEmpty else { return nil }
    if let absolute = URL(string: value), absolute.scheme != nil { return absolute }
    guard let baseURL else { return nil }
    return URL(string: value, relativeTo: baseURL)?.absoluteURL
  }

  /// `http://10.0.0.5:1400/xml/device_description.xml` → `http://10.0.0.5:1400`.
  static func base(fromLocation location: String) -> URL? {
    guard let url = URL(string: location), let host = url.host else { return nil }
    return URL(string: "http://\(host):\(url.port ?? 1400)")
  }
}
