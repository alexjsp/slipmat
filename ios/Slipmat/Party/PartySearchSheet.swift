import SlipmatCore
import SwiftUI

/// Find a song and add it to the party. Searches through the server rather than MusicKit, as a
/// guest may not have Apple Music, and the server checks the blocklist and the explicit filter.
struct PartySearchSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  @State private var query = ""
  @State private var results: [PartySearchResult] = []
  @State private var searching = false
  /// What `results` are for, so "No Results" waits until a search has actually come back.
  @State private var searched = ""
  @FocusState private var searchFocused: Bool
  @State private var failure: String?
  @State private var adding: Set<String> = []
  /// Added from this sheet, so their rows say so even though the results are from before.
  @State private var added: Set<String> = []

  var body: some View {
    NavigationStack {
      List {
        if let failure {
          Label(failure, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline)
            .foregroundStyle(.orange)
        }
        ForEach(results) { result in
          ResultRow(
            result: result, artURL: model.party.artURL(result), state: state(of: result)
          ) { add(result) }
        }
      }
      .listStyle(.plain)
      .overlay {
        if searching && results.isEmpty {
          ProgressView()
        } else if trimmed.isEmpty {
          ContentUnavailableView(
            "Add a Song", systemImage: "music.note",
            description: Text(
              model.party.party?.hideExplicit == true
                ? "Search Apple Music for a song everyone can vote on. Explicit songs are hidden."
                : "Search Apple Music for a song everyone can vote on."))
        } else if searched == trimmed && results.isEmpty && failure == nil {
          ContentUnavailableView.search(text: trimmed)
        }
      }
      .searchable(
        text: $query, placement: .navigationBarDrawer(displayMode: .always),
        prompt: "Songs or artists")
      .searchFocused($searchFocused)
      .onAppear { searchFocused = true }
      .task(id: trimmed) { await search(trimmed) }
      .navigationTitle("Add a Song")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done", systemImage: "checkmark") { dismiss() }
        }
      }
    }
  }

  private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

  /// Waits for typing to pause: the server allows each guest only a few searches a minute.
  private func search(_ text: String) async {
    guard !text.isEmpty else {
      results = []
      searched = ""
      failure = nil
      searching = false
      return
    }
    try? await Task.sleep(for: .milliseconds(500))
    guard !Task.isCancelled else { return }
    searching = true
    defer { if !Task.isCancelled { searching = false } }
    do {
      let found = try await model.party.search(text)
      guard !Task.isCancelled else { return }
      results = found
      searched = text
      failure = nil
    } catch {
      guard !Task.isCancelled else { return }
      failure = error.localizedDescription
    }
  }

  fileprivate enum RowState {
    case addable, adding, added, voted, queued, blocked
  }

  private func state(of result: PartySearchResult) -> RowState {
    if result.blocked { return .blocked }
    if adding.contains(result.id) { return .adding }
    if let queued = result.queuedTrackId {
      let voted = model.party.party?.upcoming.first { $0.id == queued }?.votedByMe ?? false
      return voted ? .voted : .queued
    }
    return added.contains(result.id) ? .added : .addable
  }

  private func add(_ result: PartySearchResult) {
    adding.insert(result.id)
    Haptics.tap()
    Task {
      defer { adding.remove(result.id) }
      do {
        try await model.party.add(result)
        added.insert(result.id)
        Haptics.success()
      } catch {
        Haptics.error()
        failure = error.localizedDescription
      }
    }
  }
}

private struct ResultRow: View {
  var result: PartySearchResult
  var artURL: URL?
  var state: PartySearchSheet.RowState
  var add: () -> Void

  var body: some View {
    Button(action: add) {
      HStack(spacing: 12) {
        ArtworkImage(url: artURL, cornerRadius: 6).frame(width: 48, height: 48)
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 4) {
            Text(result.title).lineLimit(1)
            if result.explicit {
              Image(systemName: "e.square.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Explicit")
            }
          }
          Text([result.artist, result.album].compactMap(\.self).joined(separator: " · "))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        Spacer(minLength: 8)
        trailing
      }
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .allowsHitTesting(tappable)
    .opacity(state == .blocked ? 0.4 : 1)
  }

  private var tappable: Bool { state == .addable || state == .queued }

  @ViewBuilder private var trailing: some View {
    switch state {
    case .addable:
      Image(systemName: "plus.circle.fill").font(.title2).foregroundStyle(.tint)
        .accessibilityLabel("Add")
    case .adding:
      ProgressView()
    case .added:
      Image(systemName: "checkmark.circle.fill").font(.title2).foregroundStyle(.green)
        .accessibilityLabel("Added")
    case .queued:
      Label("Vote", systemImage: "heart")
        .font(.caption.weight(.semibold))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel("Already queued. Vote for it")
    case .voted:
      Label("Voted", systemImage: "heart.fill")
        .font(.caption.weight(.semibold))
        .foregroundStyle(.pink)
        .accessibilityLabel("Already queued, and you voted for it")
    case .blocked:
      Text("Not allowed").font(.caption).foregroundStyle(.secondary)
    }
  }
}
