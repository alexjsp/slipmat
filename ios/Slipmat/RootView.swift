import SlipmatCore
import SonosKit
import SwiftUI

struct RootView: View {
  @Environment(AppModel.self) private var model
  @State private var tab = RootTab.nowPlaying

  enum RootTab: Hashable { case nowPlaying, presets, settings, search }

  var body: some View {
    @Bindable var model = model
    TabView(selection: $tab) {
      Tab("Now Playing", systemImage: "play.circle.fill", value: .nowPlaying) {
        ZStack {
          if model.showsParty {
            PartyScreen().transition(.opacity)
              // A guest from a link is here for the party, and nothing else in the app is theirs.
              .toolbarVisibility(model.party.link != nil ? .hidden : .automatic, for: .tabBar)
          } else {
            NowPlayingView().transition(.opacity)
          }
        }
        .animation(.easeInOut(duration: 0.3), value: model.showsParty)
      }
      Tab("Presets", systemImage: "square.grid.2x2.fill", value: .presets) {
        PresetsView()
      }
      Tab("Settings", systemImage: "gearshape.fill", value: .settings) {
        SettingsView()
      }
      Tab(value: .search, role: .search) {
        SearchView()
      }
    }
    .modifier(MiniPlayerAccessory(enabled: tab != .nowPlaying && model.selectedGroup != nil) { tab = .nowPlaying })
    // Player sheets are dark like Now Playing, which they usually sit over.
    .sheet(isPresented: $model.showRoomPicker) { RoomsSheet().preferredColorScheme(.dark) }
    .overlay(alignment: .top) { ToastView().padding(.top, 56) }
    // Paired, the party comes from the paired server with host rights; unpaired, from whatever
    // server Bonjour finds.
    .onChange(of: model.server.pairedEndpoint) { model.party.restart() }
    .onOpenURL { url in
      tab = .nowPlaying
      model.openPartyLink(url)
    }
    .onChange(of: model.party.party?.id) { _, id in
      // A guest who just walked into a party goes straight to it, unless they're busy in
      // Settings (pairing, say).
      if id != nil, !model.server.isPaired, model.showsParty, tab != .settings { tab = .nowPlaying }
    }
  }
}

/// The mini player rides above the tab bar away from Now Playing. Hiding it needs iOS 26.1; on
/// 26.0 it simply stays.
private struct MiniPlayerAccessory: ViewModifier {
  var enabled: Bool
  var open: () -> Void

  func body(content: Content) -> some View {
    if #available(iOS 26.1, *) {
      content.tabViewBottomAccessory(isEnabled: enabled) { MiniPlayer(open: open) }
    } else {
      content.tabViewBottomAccessory { MiniPlayer(open: open) }
    }
  }
}

/// Compact transport for the tab bar accessory, shown away from Now Playing.
private struct MiniPlayer: View {
  @Environment(AppModel.self) private var model
  var open: () -> Void

  var body: some View {
    if let group = model.selectedGroup {
      HStack(spacing: 12) {
        ArtworkImage(url: group.currentTrack?.artURL, track: group.currentTrack, cornerRadius: 6)
          .frame(width: 32, height: 32)
        VStack(alignment: .leading, spacing: 0) {
          Text(group.currentTrack?.title ?? model.name(of: group)).font(.subheadline.weight(.semibold)).lineLimit(1)
          Text(model.name(of: group)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        Spacer()
        Button(action: model.togglePlayPause) {
          Image(systemName: group.transportState.isActive ? "pause.fill" : "play.fill")
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
        Button(action: model.next) {
          Image(systemName: "forward.fill").frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
        .disabled(group.playbackKind != .queue)
      }
      .padding(.horizontal, 14)
      .contentShape(.rect)
      .onTapGesture(perform: open)
    }
  }
}

private struct ToastView: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    ZStack {
      if let toast = model.toast {
        Label(toast.message, systemImage: toast.systemImage)
          .font(.subheadline.weight(.semibold))
          .lineLimit(2)
          .foregroundStyle(toast.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
          .padding(.horizontal, 18)
          .padding(.vertical, 12)
          .glassEffect(.regular, in: .capsule)
          .padding(.horizontal, 24)
          .transition(.move(edge: .top).combined(with: .opacity))
          .id(toast.id)
          .task {
            try? await Task.sleep(for: .seconds(toast.isError ? 4 : 2))
            withAnimation(.snappy) { if model.toast?.id == toast.id { model.toast = nil } }
          }
          .onTapGesture { withAnimation { model.toast = nil } }
      }
    }
    .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.toast)
  }
}
