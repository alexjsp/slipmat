import SonosKit
import SwiftUI

/// The playing song's lyrics over its artwork colours. Timed lyrics follow the speaker's position,
/// keep the line being sung centred, and seek when a line is tapped.
struct LyricsSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  var artwork: Artwork?

  @State private var lyrics: Lyrics?
  @State private var loading = true
  /// While the user scrolls, stop pulling the list back to the current line for a moment.
  @State private var userScrolledAt: Date?

  var body: some View {
    let group = model.selectedGroup
    NavigationStack {
      content(group)
        .background {
          // Darker than Now Playing: dim lines need to stay readable on pale artwork.
          ArtworkBackdrop(artwork: artwork, animate: false)
            .overlay(Color.black.opacity(0.35))
            .ignoresSafeArea()
        }
        .toolbar {
          ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
              Text(group?.currentTrack?.title ?? "").font(.headline).lineLimit(1)
              Text(group?.currentTrack?.artist ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
          }
          ToolbarItem(placement: .cancellationAction) {
            Button(role: .close) { dismiss() }
          }
        }
        .navigationBarTitleDisplayMode(.inline)
    }
    .task(id: group?.currentTrack?.uri) {
      guard let track = group?.currentTrack else { return }
      loading = true
      lyrics = nil
      lyrics = await LyricsProvider.shared.lyrics(for: track)
      loading = false
    }
  }

  @ViewBuilder private func content(_ group: SonosKit.Group?) -> some View {
    if loading {
      ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
    } else if let lyrics, let group {
      if lyrics.isTimed {
        TimelineView(.periodic(from: .now, by: 0.25)) { context in
          let time = group.position(at: context.date) ?? 0
          lines(lyrics, current: lyrics.currentLineID(at: time + 0.2))
        }
      } else {
        lines(lyrics, current: nil)
      }
    } else {
      ContentUnavailableView(
        "No Lyrics", systemImage: "quote.bubble",
        description: Text("Couldn't find lyrics for this song."))
    }
  }

  private func lines(_ lyrics: Lyrics, current: Int?) -> some View {
    ScrollViewReader { proxy in
      ScrollView {
        VStack(alignment: .leading, spacing: 22) {
          ForEach(lyrics.lines) { line in
            Text(line.text.isEmpty ? "♪" : line.text)
              .font(.title2.weight(.bold))
              .foregroundStyle(.white.opacity(opacity(line, current: current, timed: lyrics.isTimed)))
              .frame(maxWidth: .infinity, alignment: .leading)
              .contentShape(.rect)
              .onTapGesture {
                guard let start = line.start else { return }
                model.seek(to: start)
              }
              .id(line.id)
          }
          Text("Lyrics from \(lyrics.source.rawValue)")
            .font(.footnote).foregroundStyle(.white.opacity(0.5))
            .padding(.top, 12)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 40)
        .animation(.easeInOut(duration: 0.3), value: current)
      }
      .scrollIndicators(.hidden)
      .onScrollPhaseChange { _, phase in
        if phase == .interacting { userScrolledAt = .now }
      }
      .onAppear {
        if let current { proxy.scrollTo(current, anchor: .center) }
      }
      .onChange(of: current) { _, current in
        guard let current else { return }
        if let userScrolledAt, Date.now.timeIntervalSince(userScrolledAt) < 4 { return }
        withAnimation(.smooth(duration: 0.5)) { proxy.scrollTo(current, anchor: .center) }
      }
    }
  }

  private func opacity(_ line: Lyrics.Line, current: Int?, timed: Bool) -> Double {
    guard timed else { return 0.9 }
    return line.id == current ? 1 : 0.4
  }
}
