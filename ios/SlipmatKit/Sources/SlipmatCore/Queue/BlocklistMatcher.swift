import Foundation
import SonosKit

/// Music never to play. A port of `packages/server/src/presets/blocklist.ts`.
public enum BlocklistMatcher {
  /// True when any enabled rule matches, i.e. this track should not play.
  public static func blocks(_ track: Track, rules: [BlockRule]) -> Bool {
    CompiledBlocklist(rules).blocks(track)
  }
}

/// Rules compiled once, ready to run against a whole queue. A `matches` rule whose regular
/// expression won't compile is dropped and the rest still apply.
public struct CompiledBlocklist: Sendable {
  private enum Test: @unchecked Sendable {
    case equals(String)
    case begins(String)
    case ends(String)
    case contains(String)
    case regex(NSRegularExpression)

    func callAsFunction(_ value: String) -> Bool {
      switch self {
      case .equals(let needle): return normalised(value) == needle
      case .begins(let needle): return normalised(value).hasPrefix(needle)
      case .ends(let needle): return normalised(value).hasSuffix(needle)
      case .contains(let needle): return needle.isEmpty || value.lowercased().contains(needle)
      case .regex(let expression):
        return expression.firstMatch(
          in: value, range: NSRange(value.startIndex..., in: value)) != nil
      }
    }

    private func normalised(_ value: String) -> String {
      value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
  }

  private let rules: [(field: BlockField, test: Test)]

  public init(_ rules: [BlockRule]) {
    self.rules = rules.compactMap { rule in
      guard rule.enabled else { return nil }
      let trimmed = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      let test: Test
      switch rule.match {
      case .is: test = .equals(trimmed)
      case .begins: test = .begins(trimmed)
      case .ends: test = .ends(trimmed)
      case .contains: test = .contains(rule.pattern.lowercased())
      case .matches:
        guard
          let expression = try? NSRegularExpression(
            pattern: rule.pattern, options: [.caseInsensitive])
        else { return nil }
        test = .regex(expression)
      }
      return (rule.field, test)
    }
  }

  public var isEmpty: Bool { rules.isEmpty }

  public func blocks(_ track: Track) -> Bool {
    blocks(title: track.title, artist: track.artist, album: track.album)
  }

  public func blocks(title: String?, artist: String?, album: String?) -> Bool {
    guard !rules.isEmpty else { return false }
    let title = title ?? "", artist = artist ?? "", album = album ?? ""
    return rules.contains { rule in
      switch rule.field {
      case .any: return rule.test(title) || rule.test(artist) || rule.test(album)
      // An empty field can't match: a rule looking for "" in an unknown artist would block the
      // whole queue.
      case .title: return !title.isEmpty && rule.test(title)
      case .artist: return !artist.isEmpty && rule.test(artist)
      case .album: return !album.isEmpty && rule.test(album)
      }
    }
  }
}
