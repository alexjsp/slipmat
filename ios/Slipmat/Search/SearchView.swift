import SlipmatCore
import SonosKit
import SwiftUI

struct SearchView: View {
  @Environment(AppModel.self) private var model
  @State private var history = SearchHistory.shared
  @State private var query = ""
  @State private var results = SearchResults()
  /// The term `results` (or `failure`) belong to. Until it matches what's typed, a search is pending.
  @State private var answeredTerm = ""
  @State private var failure: String?
  /// Songs show the top few so albums and playlists are on screen straight away.
  @State private var showAllSongs = false
  private static let collapsedSongCount = 5
  private let catalog: any MusicCatalog = AppleMusicCatalog()

  var body: some View {
    NavigationStack {
      List {
        // A row rather than a pinned inset, so it scrolls with the list instead of sliding under
        // the search field when the list is pulled down.
        Section {
          TargetBanner()
            .frame(maxWidth: .infinity)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        }
        .listSectionSpacing(.compact)
        if term.isEmpty {
          recents
        }
        if !term.isEmpty, !results.songs.isEmpty {
          Section("Songs") {
            let songs = showAllSongs ? results.songs : Array(results.songs.prefix(Self.collapsedSongCount))
            ForEach(songs) { song in SongRow(song: song) }
            if !showAllSongs && results.songs.count > Self.collapsedSongCount {
              Button("Show More…") { withAnimation(.snappy) { showAllSongs = true } }
            }
          }
        }
        if !term.isEmpty, !results.albums.isEmpty {
          Section("Albums") {
            ContainerCarousel(items: results.albums, catalog: catalog)
              .listRowInsets(EdgeInsets())
              .listRowBackground(Color.clear)
          }
        }
        if !term.isEmpty, !results.playlists.isEmpty {
          Section("Playlists") {
            ContainerCarousel(items: results.playlists, catalog: catalog)
              .listRowInsets(EdgeInsets())
              .listRowBackground(Color.clear)
          }
        }
        if !term.isEmpty, !results.artists.isEmpty {
          Section("Artists") {
            ForEach(results.artists) { artist in
              NavigationLink(value: artist) {
                HStack(spacing: 12) {
                  ArtworkImage(url: artist.artworkURL, cornerRadius: 22, placeholderSymbol: "music.mic")
                    .frame(width: 44, height: 44)
                  Text(artist.title)
                }
              }
            }
          }
        }
      }
      .listStyle(.insetGrouped)
      .scrollDismissesKeyboard(.immediately)
      .navigationTitle("Search")
      .navigationDestination(for: CatalogItem.self) { item in
        Group {
          if item.kind == .artist {
            ArtistView(artist: item, catalog: catalog)
          } else {
            ContainerView(container: item, catalog: catalog)
          }
        }
        .onAppear { history.picked(item) }
      }
      .searchable(
        text: $query, placement: .navigationBarDrawer(displayMode: .always),
        prompt: "Songs, albums, artists")
      .onSubmit(of: .search) { history.remember(search: term) }
      .overlay {
        if term.isEmpty {
          if history.searches.isEmpty, history.items.isEmpty {
            ContentUnavailableView(
              "Search Apple Music", systemImage: "magnifyingglass",
              description: Text("Tap a song to play it next on \(groupName)."))
          }
        } else if answeredTerm != term {
          // Typing or waiting on the catalogue: keep showing the last results, or a spinner.
          if results.isEmpty && failure == nil { ProgressView() }
        } else if let failure {
          ContentUnavailableView("Search failed", systemImage: "wifi.exclamationmark", description: Text(failure))
        } else if results.isEmpty {
          ContentUnavailableView.search(text: term)
        }
      }
      .task(id: query) { await runSearch() }
    }
  }

  private var term: String { query.trimmingCharacters(in: .whitespaces) }

  /// What the empty Search screen shows: searches to rerun and things picked before.
  @ViewBuilder private var recents: some View {
    if !history.searches.isEmpty {
      Section {
        ForEach(history.searches, id: \.self) { search in
          Button {
            query = search
          } label: {
            Label {
              Text(search).foregroundStyle(.primary)
            } icon: {
              Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
            }
          }
          .tint(.primary)
        }
      } header: {
        HStack {
          Text("Recent Searches")
          Spacer()
          Button("Clear") { withAnimation { history.clearSearches() } }
            .font(.subheadline)
            .textCase(nil)
        }
      }
    }
    if !history.items.isEmpty {
      Section {
        ForEach(history.items) { item in
          if item.kind == .song {
            SongRow(song: item)
          } else {
            NavigationLink(value: item) {
              HStack(spacing: 12) {
                ArtworkImage(
                  url: item.artworkURL, cornerRadius: item.kind == .artist ? 22 : 6,
                  placeholderSymbol: item.kind == .artist ? "music.mic" : "music.note.list")
                  .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                  Text(item.title).lineLimit(1)
                  Text(item.recentKindLabel).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
              }
            }
          }
        }
      } header: {
        HStack {
          Text("Recently Picked")
          Spacer()
          Button("Clear") { withAnimation { history.clearItems() } }
            .font(.subheadline)
            .textCase(nil)
        }
      }
    }
  }

  private var groupName: String {
    model.selectedGroup.map(model.name(of:)) ?? "your speakers"
  }

  private func runSearch() async {
    let term = term
    guard !term.isEmpty else {
      results = SearchResults()
      failure = nil
      answeredTerm = ""
      return
    }
    // Debounce typing; a newer keystroke cancels this task.
    try? await Task.sleep(for: .milliseconds(300))
    guard !Task.isCancelled else { return }
    do {
      let found = try await catalog.search(term)
      guard !Task.isCancelled else { return }
      withAnimation(.snappy) {
        results = found
        failure = nil
        answeredTerm = term
        showAllSongs = false
        history.activeTerm = term
      }
    } catch {
      if !Task.isCancelled {
        failure = error.localizedDescription
        answeredTerm = term
      }
    }
  }
}

/// Which room a tap will queue into, with a quick way to change it.
private struct TargetBanner: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    if let group = model.selectedGroup {
      Button {
        model.showRoomPicker = true
      } label: {
        HStack(spacing: 6) {
          Image(systemName: "hifispeaker.fill")
          Text("Playing next on **\(model.name(of: group))**")
          Image(systemName: "chevron.down").font(.caption2.weight(.bold))
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
      }
      .buttonStyle(.plain)
      .glassEffect(.regular.interactive(), in: .capsule)
      .padding(.vertical, 4)
    }
  }
}

/// Tap to play next; the context menu has the other options.
struct SongRow: View {
  @Environment(AppModel.self) private var model
  var song: CatalogItem
  var showArtwork = true
  @State private var tapped = 0

  var body: some View {
    Button {
      tapped += 1
      queue(.next)
    } label: {
      HStack(spacing: 12) {
        if showArtwork {
          ArtworkImage(url: song.artworkURL, cornerRadius: 6).frame(width: 44, height: 44)
        }
        VStack(alignment: .leading, spacing: 2) {
          Text(song.title).lineLimit(1)
          Text(song.subtitle ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer()
        Image(systemName: "text.line.first.and.arrowtriangle.forward")
          .foregroundStyle(Color.accentColor)
          .symbolEffect(.bounce, value: tapped)
      }
      .contentShape(.rect)
    }
    // The list's own button style, for the grey highlight while the row is held, but not its
    // accent-coloured text.
    .tint(.primary)
    .contextMenu {
      Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { queue(.next) }
      Button("Add to End of Queue", systemImage: "text.line.last.and.arrowtriangle.forward") { queue(.end) }
      Button("Play Now", systemImage: "play.fill") { queue(.now) }
    }
    .swipeActions(edge: .trailing) {
      Button("Add to End", systemImage: "text.line.last.and.arrowtriangle.forward") { queue(.end) }
        .tint(.indigo)
    }
    .swipeActions(edge: .leading) {
      Button("Play Now", systemImage: "play.fill") { queue(.now) }.tint(.green)
    }
  }

  enum Placement { case next, end, now }

  private func queue(_ placement: Placement) {
    SearchHistory.shared.picked(song)
    Task {
      let serial = await model.household.appleMusicAccountSerial()
      let item = song.playable(serial: serial)
      switch placement {
      case .next: model.playNext(item, title: song.title)
      case .end: model.addToEnd(item, title: song.title)
      case .now: model.playNow(item, title: song.title)
      }
    }
  }
}

private struct ContainerCarousel: View {
  var items: [CatalogItem]
  var catalog: any MusicCatalog

  var body: some View {
    ScrollView(.horizontal) {
      LazyHStack(alignment: .top, spacing: 14) {
        ForEach(items) { item in
          NavigationLink(value: item) {
            VStack(alignment: .leading, spacing: 6) {
              ArtworkImage(url: item.artworkURL, cornerRadius: 10, placeholderSymbol: "square.stack")
                .frame(width: 150, height: 150)
              Text(item.title).font(.subheadline.weight(.medium)).lineLimit(1)
              Text(item.subtitle ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(width: 150)
          }
          .buttonStyle(.plain)
        }
      }
      .padding(.horizontal, 20)
      .padding(.vertical, 8)
    }
    .scrollIndicators(.hidden)
  }
}

/// An album or playlist: tap a track to play it next, or queue the lot.
struct ContainerView: View {
  @Environment(AppModel.self) private var model
  var container: CatalogItem
  var catalog: any MusicCatalog
  @State private var tracks: [CatalogItem] = []
  @State private var loading = true

  var body: some View {
    List {
      Section {
        VStack(spacing: 14) {
          ArtworkImage(url: container.artworkURL, cornerRadius: 16, placeholderSymbol: "square.stack")
            .frame(width: 220, height: 220)
            .shadow(color: .black.opacity(0.25), radius: 16, y: 8)
          VStack(spacing: 4) {
            Text(container.title).font(.title3.bold()).multilineTextAlignment(.center)
            if let subtitle = container.subtitle {
              Text(subtitle).foregroundStyle(.secondary)
            }
          }
          HStack(spacing: 12) {
            Button {
              queueAll(next: true)
            } label: {
              Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward")
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            Button {
              queueAll(next: false)
            } label: {
              Label("Add All", systemImage: "text.badge.plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
          }
          .controlSize(.large)
        }
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
      }
      Section {
        ForEach(tracks) { track in
          SongRow(song: track, showArtwork: container.kind == .playlist)
        }
      }
    }
    .overlay { if loading && tracks.isEmpty { ProgressView() } }
    .navigationBarTitleDisplayMode(.inline)
    .task {
      tracks = (try? await catalog.tracks(of: container)) ?? []
      loading = false
    }
  }

  /// Albums and playlists go in as one container, which Sonos expands itself.
  private func queueAll(next: Bool) {
    Task {
      let serial = await model.household.appleMusicAccountSerial()
      let item = container.playable(serial: serial)
      if next { model.playNext(item, title: container.title) } else { model.addToEnd(item, title: container.title) }
    }
  }
}

struct ArtistView: View {
  var artist: CatalogItem
  var catalog: any MusicCatalog
  @State private var songs: [CatalogItem] = []
  @State private var albums: [CatalogItem] = []
  @State private var loading = true

  var body: some View {
    List {
      if !songs.isEmpty {
        Section("Top Songs") {
          ForEach(songs) { SongRow(song: $0) }
        }
      }
      if !albums.isEmpty {
        Section("Albums") {
          ContainerCarousel(items: albums, catalog: catalog)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
      }
    }
    .overlay { if loading { ProgressView() } }
    .navigationTitle(artist.title)
    .task {
      if let result = try? await catalog.artist(artist) {
        songs = result.songs
        albums = result.albums
      }
      loading = false
    }
  }
}

extension CatalogItem {
  /// "Album · Artist", "Playlist", "Artist" for the recents list.
  var recentKindLabel: String {
    switch kind {
    case .song: subtitle ?? "Song"
    case .album: ["Album", subtitle].compactMap { $0 }.joined(separator: " · ")
    case .playlist: ["Playlist", subtitle].compactMap { $0 }.joined(separator: " · ")
    case .artist: "Artist"
    }
  }
}
