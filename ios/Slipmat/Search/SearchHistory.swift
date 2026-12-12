import Foundation
import Observation

/// Recent searches and recently picked results, kept on this device for the empty Search screen.
@MainActor @Observable
final class SearchHistory {
  static let shared = SearchHistory(defaults: .standard)

  private(set) var searches: [String] = []
  private(set) var items: [CatalogItem] = []

  /// The term the results on screen came from, so picking one of them remembers the search too.
  var activeTerm: String?

  private let defaults: UserDefaults
  private static let searchesKey = "recentSearches"
  private static let itemsKey = "recentSearchItems"
  private static let maxSearches = 8
  private static let maxItems = 15

  init(defaults: UserDefaults) {
    self.defaults = defaults
    searches = defaults.stringArray(forKey: Self.searchesKey) ?? []
    if let data = defaults.data(forKey: Self.itemsKey) {
      items = (try? JSONDecoder().decode([CatalogItem].self, from: data)) ?? []
    }
  }

  /// A search worth keeping: submitted, or one the user picked something from.
  func remember(search term: String) {
    let term = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !term.isEmpty else { return }
    searches.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
    searches.insert(term, at: 0)
    searches = Array(searches.prefix(Self.maxSearches))
    defaults.set(searches, forKey: Self.searchesKey)
  }

  /// Something the user queued or opened from search results.
  func picked(_ item: CatalogItem) {
    if let activeTerm { remember(search: activeTerm) }
    items.removeAll { $0.id == item.id }
    items.insert(item, at: 0)
    items = Array(items.prefix(Self.maxItems))
    if let data = try? JSONEncoder().encode(items) { defaults.set(data, forKey: Self.itemsKey) }
  }

  func clearSearches() {
    searches = []
    defaults.removeObject(forKey: Self.searchesKey)
  }

  func clearItems() {
    items = []
    defaults.removeObject(forKey: Self.itemsKey)
  }
}
