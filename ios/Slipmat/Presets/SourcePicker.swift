import SlipmatCore
import SonosKit
import SwiftUI

/// Pick music for a preset: Sonos favourites, playlists and library, an Apple Music album or
/// playlist, or a pasted Spotify / Apple Music link.
struct SourcePicker: View {
  @Environment(\.dismiss) private var dismiss
  var onPick: (PresetSource) -> Void
  @State private var tab = Tab.sonos

  enum Tab: String, CaseIterable { case sonos = "Sonos", appleMusic = "Apple Music", link = "Link" }

  var body: some View {
    NavigationStack {
      Group {
        switch tab {
        case .sonos: SonosBrowser(objectID: nil, title: "Sonos", onPick: pick)
        case .appleMusic: AppleMusicSourceSearch(onPick: pick)
        case .link: LinkEntry(onPick: pick)
        }
      }
      .safeAreaInset(edge: .top) {
        Picker("Source", selection: $tab) {
          ForEach(Tab.allCases, id: \.self) { Text($0.rawValue) }
        }
        .pickerStyle(.segmented)
        .padding(.horizontal)
        .padding(.bottom, 6)
      }
      .navigationTitle("Add Music")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", systemImage: "xmark") { dismiss() }
        }
      }
    }
  }

  private func pick(_ source: PresetSource) {
    Haptics.success()
    onPick(source)
    dismiss()
  }
}

private struct SonosBrowser: View {
  @Environment(AppModel.self) private var model
  var objectID: String?
  var title: String
  var onPick: (PresetSource) -> Void
  @State private var items: [BrowseItem] = []
  @State private var loading = true
  @State private var failure: String?

  private static let roots: [(id: String, title: String, symbol: String)] = [
    ("FV:2", "Favourites", "star"),
    ("SQ:", "Sonos Playlists", "music.note.list"),
    ("A:ALBUMARTIST", "Artists", "music.mic"),
    ("A:ALBUM", "Albums", "square.stack"),
    ("A:GENRE", "Genres", "guitars"),
  ]

  var body: some View {
    List {
      if objectID == nil {
        ForEach(Self.roots, id: \.id) { root in
          NavigationLink {
            SonosBrowser(objectID: root.id, title: root.title, onPick: onPick)
          } label: {
            Label(root.title, systemImage: root.symbol)
          }
        }
      } else {
        ForEach(items) { item in
          row(item)
        }
      }
    }
    .overlay {
      if objectID != nil && loading { ProgressView() }
      if let failure { ContentUnavailableView("Couldn't browse", systemImage: "exclamationmark.triangle", description: Text(failure)) }
      if objectID != nil && !loading && failure == nil && items.isEmpty {
        ContentUnavailableView("Nothing here", systemImage: "tray")
      }
    }
    .navigationTitle(title)
    .task {
      guard let objectID else { return }
      do { items = try await model.household.browseAll(objectID, limit: 2000) } catch {
        failure = error.localizedDescription
      }
      loading = false
    }
  }

  @ViewBuilder private func row(_ item: BrowseItem) -> some View {
    let kind = Self.kind(for: item)
    let label = HStack(spacing: 12) {
      ArtworkImage(url: item.artURL, cornerRadius: 6, placeholderSymbol: item.isContainer ? "square.stack" : "music.note")
        .frame(width: 40, height: 40)
      VStack(alignment: .leading, spacing: 2) {
        Text(item.title).lineLimit(1)
        if let subtitle = item.subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
      }
    }
    // Favourites and playlists are picked whole; library containers can be picked or opened.
    if item.id.hasPrefix("FV:") || item.id.hasPrefix("SQ:") || !item.isContainer {
      Button {
        onPick(PresetSource(kind: kind, ref: item.id, label: item.title))
      } label: {
        HStack { label; Spacer(); Image(systemName: "plus.circle").foregroundStyle(.tint) }.contentShape(.rect)
      }
      .buttonStyle(.plain)
    } else {
      NavigationLink {
        SonosBrowser(objectID: item.id, title: item.title, onPick: onPick)
      } label: {
        label
      }
      .swipeActions {
        Button("Add", systemImage: "plus") { onPick(PresetSource(kind: kind, ref: item.id, label: item.title)) }
          .tint(.accentColor)
      }
      .contextMenu {
        Button("Add \(item.title)", systemImage: "plus") {
          onPick(PresetSource(kind: kind, ref: item.id, label: item.title))
        }
      }
    }
  }

  static func kind(for item: BrowseItem) -> SourceKind {
    if item.id.hasPrefix("FV:") { return .sonosFavorite }
    if item.id.hasPrefix("SQ:") { return .sonosPlaylist }
    return .libraryContainer
  }
}

private struct AppleMusicSourceSearch: View {
  var onPick: (PresetSource) -> Void
  @State private var query = ""
  @State private var results = SearchResults()
  private let catalog = AppleMusicCatalog()

  var body: some View {
    List {
      ForEach(results.albums + results.playlists) { item in
        Button {
          onPick(PresetSource(kind: .serviceURL, ref: item.appleMusicURL, label: item.title))
        } label: {
          HStack(spacing: 12) {
            ArtworkImage(url: item.artworkURL, cornerRadius: 6, placeholderSymbol: "square.stack")
              .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
              Text(item.title).lineLimit(1)
              Text([item.kind == .album ? "Album" : "Playlist", item.subtitle].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Image(systemName: "plus.circle").foregroundStyle(.tint)
          }
          .contentShape(.rect)
        }
        .buttonStyle(.plain)
      }
    }
    .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Albums and playlists")
    .overlay {
      if query.isEmpty {
        ContentUnavailableView("Search Apple Music", systemImage: "music.note", description: Text("Add an album or playlist to this preset."))
      }
    }
    .task(id: query) {
      try? await Task.sleep(for: .milliseconds(300))
      guard !Task.isCancelled, !query.isEmpty else { return }
      if let found = try? await catalog.search(query), !Task.isCancelled { results = found }
    }
  }
}

private struct LinkEntry: View {
  var onPick: (PresetSource) -> Void
  @State private var link = ""
  @State private var label = ""

  var body: some View {
    Form {
      Section {
        TextField("https://open.spotify.com/… or music.apple.com/…", text: $link, axis: .vertical)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .keyboardType(.URL)
        TextField("Name", text: $label)
      } footer: {
        if !link.isEmpty && ServiceURLParser.parse(link) == nil {
          Text("That doesn't look like a Spotify or Apple Music link to a playlist, album, artist or track.")
            .foregroundStyle(.orange)
        } else {
          Text("Paste a share link to a playlist, album, artist or track.")
        }
      }
      Section {
        Button("Add Link") {
          let trimmed = link.trimmingCharacters(in: .whitespacesAndNewlines)
          onPick(PresetSource(kind: .serviceURL, ref: trimmed, label: label.isEmpty ? trimmed : label))
        }
        .disabled(ServiceURLParser.parse(link) == nil)
      }
    }
    .onAppear {
      if let pasted = UIPasteboard.general.string, ServiceURLParser.parse(pasted) != nil { link = pasted }
    }
  }
}

extension CatalogItem {
  /// The share URL a preset stores, which the server's resolver also understands.
  var appleMusicURL: String {
    let storefront = Locale.current.region?.identifier.lowercased() ?? "us"
    let slug = title.lowercased()
      .components(separatedBy: CharacterSet.alphanumerics.inverted)
      .filter { !$0.isEmpty }.joined(separator: "-")
    return "https://music.apple.com/\(storefront)/\(kind.rawValue)/\(slug.isEmpty ? "music" : slug)/\(catalogID)"
  }
}
