import Foundation

/// XML entity encoding and decoding, done by hand so that exactly one level is applied.
public enum XMLEntities {
  /// Encodes `& < > " '`. Applied once, by the SOAP layer, to every argument.
  public static func encode(_ value: String) -> String {
    guard value.contains(where: { "&<>\"'".contains($0) }) else { return value }
    var out = ""
    out.reserveCapacity(value.utf8.count + 16)
    for character in value {
      switch character {
      case "&": out += "&amp;"
      case "<": out += "&lt;"
      case ">": out += "&gt;"
      case "\"": out += "&quot;"
      case "'": out += "&apos;"
      default: out.append(character)
      }
    }
    return out
  }

  /// Decodes one level of entities (named and numeric). `&amp;lt;` becomes `&lt;`, not `<`.
  public static func decode(_ value: String) -> String {
    guard value.contains("&") else { return value }
    var out = ""
    out.reserveCapacity(value.utf8.count)
    var index = value.startIndex
    while index < value.endIndex {
      let character = value[index]
      guard character == "&", let semicolon = value[index...].prefix(12).firstIndex(of: ";")
      else {
        out.append(character)
        index = value.index(after: index)
        continue
      }
      let name = value[value.index(after: index)..<semicolon]
      var replacement: String?
      switch name {
      case "amp": replacement = "&"
      case "lt": replacement = "<"
      case "gt": replacement = ">"
      case "quot": replacement = "\""
      case "apos": replacement = "'"
      default:
        if name.hasPrefix("#x") || name.hasPrefix("#X"), let code = UInt32(name.dropFirst(2), radix: 16),
          let scalar = Unicode.Scalar(code)
        {
          replacement = String(Character(scalar))
        } else if name.hasPrefix("#"), let code = UInt32(name.dropFirst()),
          let scalar = Unicode.Scalar(code)
        {
          replacement = String(Character(scalar))
        }
      }
      if let replacement {
        out += replacement
        index = value.index(after: semicolon)
      } else {
        out.append(character)
        index = value.index(after: index)
      }
    }
    return out
  }
}

/// A parsed XML element. Names are local (namespace prefixes stripped); text is entity-decoded.
struct XMLTree: Sendable {
  var name: String
  var attributes: [String: String]
  var children: [XMLTree]
  var text: String

  func child(_ name: String) -> XMLTree? { children.first { $0.name == name } }
  func children(_ name: String) -> [XMLTree] { children.filter { $0.name == name } }

  /// Depth-first search for the first element with this local name, including self.
  func first(_ name: String) -> XMLTree? {
    if self.name == name { return self }
    for child in children {
      if let found = child.first(name) { return found }
    }
    return nil
  }

  func all(_ name: String) -> [XMLTree] {
    var found: [XMLTree] = self.name == name ? [self] : []
    for child in children { found += child.all(name) }
    return found
  }

  static func parse(_ string: String) -> XMLTree? { parse(Data(string.utf8)) }

  static func parse(_ data: Data) -> XMLTree? {
    let builder = Builder()
    let parser = XMLParser(data: data)
    parser.delegate = builder
    parser.shouldProcessNamespaces = false
    guard parser.parse() else { return nil }
    return builder.root
  }

  static func localName(_ qualified: String) -> String {
    guard let colon = qualified.lastIndex(of: ":") else { return qualified }
    return String(qualified[qualified.index(after: colon)...])
  }

  private final class Builder: NSObject, XMLParserDelegate {
    var stack: [XMLTree] = []
    var root: XMLTree?

    func parser(
      _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
      qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
    ) {
      var attributes: [String: String] = [:]
      for (key, value) in attributeDict { attributes[XMLTree.localName(key)] = value }
      stack.append(
        XMLTree(name: XMLTree.localName(elementName), attributes: attributes, children: [], text: ""))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
      guard !stack.isEmpty else { return }
      stack[stack.count - 1].text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
      guard !stack.isEmpty, let string = String(data: CDATABlock, encoding: .utf8) else { return }
      stack[stack.count - 1].text += string
    }

    func parser(
      _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
      qualifiedName qName: String?
    ) {
      guard let element = stack.popLast() else { return }
      if stack.isEmpty {
        root = element
      } else {
        stack[stack.count - 1].children.append(element)
      }
    }
  }
}

/// `H:MM:SS` ⇄ seconds, as AVTransport speaks it.
enum SonosTime {
  static func parse(_ value: String?) -> TimeInterval? {
    guard let value, !value.isEmpty, value != "NOT_IMPLEMENTED" else { return nil }
    let parts = value.split(separator: ":")
    guard !parts.isEmpty, parts.count <= 3 else { return nil }
    var total: Double = 0
    for part in parts {
      guard let number = Double(part) else { return nil }
      total = total * 60 + number
    }
    return total
  }

  static func format(_ seconds: TimeInterval) -> String {
    let whole = max(0, Int(seconds.rounded(.down)))
    return String(format: "%d:%02d:%02d", whole / 3600, (whole / 60) % 60, whole % 60)
  }
}
