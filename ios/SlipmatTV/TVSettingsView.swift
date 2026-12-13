import SlipmatCore
import SonosKit
import SwiftUI

/// Opened with Select on the remote: which room to show, and pairing with Slipmat, which makes
/// the TV the party's host. On the home network it shows a party without pairing too.
struct TVSettingsView: View {
  @Environment(TVModel.self) private var model
  @Environment(\.dismiss) private var dismiss

  @State private var pairing: ServerEndpoint?
  @State private var password = ""
  @State private var working = false
  @State private var failure: String?

  var body: some View {
    HStack(alignment: .center, spacing: 80) {
      identity
        .frame(width: 620)
      rooms
    }
    .padding(.vertical, 60)
    .padding(.horizontal, 90)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    // A full-screen cover is see-through on tvOS; the screen behind would read through it.
    .background(Color.black.ignoresSafeArea())
    .onAppear { model.server.startDiscovery() }
    .onDisappear { model.server.stopDiscovery() }
    .alert(
      "Slipmat password",
      isPresented: Binding(get: { pairing != nil }, set: { if !$0 { pairing = nil } }),
      presenting: pairing
    ) { endpoint in
      SecureField("Password", text: $password)
      Button("Pair") { pair(endpoint, password: password) }
      Button("Cancel", role: .cancel) {}
    } message: { endpoint in
      Text("The password for \(endpoint.name).")
    }
  }

  /// The logo, whether this TV is paired, and the one button that changes that.
  private var identity: some View {
    VStack(spacing: 0) {
      Image("Logo")
        .resizable()
        .scaledToFit()
        .frame(width: 280, height: 280)
        .padding(.bottom, 40)
      Text("Slipmat")
        .font(.system(size: 64, weight: .bold))
      Label(pairedStatus, systemImage: model.server.pairedEndpoint == nil ? "circle.dashed" : "checkmark.circle.fill")
        .font(.system(size: 28, weight: .medium))
        .foregroundStyle(model.server.pairedEndpoint == nil ? .white.opacity(0.5) : .green)
        .padding(.top, 8)

      pairButtons
        .padding(.top, 44)

      if let failure {
        Text(failure)
          .font(.system(size: 24))
          .foregroundStyle(.red)
          .multilineTextAlignment(.center)
          .padding(.top, 16)
      }

      Text(
        model.server.pairedEndpoint == nil
          ? "On the home network this TV shows the party without pairing. Pair it to make it the party's host."
          : "This TV is the party's host."
      )
      .font(.system(size: 22))
      .foregroundStyle(.white.opacity(0.4))
      .multilineTextAlignment(.center)
      .padding(.top, 24)
    }
    .disabled(working)
  }

  @ViewBuilder private var pairButtons: some View {
    if model.server.pairedEndpoint != nil {
      Button("Unpair", role: .destructive) { model.unpair() }
    } else if model.server.discovered.isEmpty {
      HStack(spacing: 14) {
        ProgressView()
        Text("Looking for Slipmat…")
      }
      .font(.system(size: 26))
      .foregroundStyle(.white.opacity(0.5))
    } else {
      VStack(spacing: 20) {
        ForEach(model.server.discovered) { endpoint in
          Button {
            if endpoint.authRequired == true {
              password = ""
              failure = nil
              pairing = endpoint
            } else {
              pair(endpoint, password: nil)
            }
          } label: {
            Label(
              model.server.discovered.count > 1 ? "Pair with \(endpoint.name)" : "Pair",
              systemImage: "link")
          }
        }
      }
    }
  }

  private var pairedStatus: String {
    if let paired = model.server.pairedEndpoint { return "Paired with \(paired.name)" }
    return "Not paired"
  }

  /// Which room to show when there's no party.
  private var rooms: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text("Show")
        .font(.system(size: 40, weight: .bold))
      Text("Pick speakers to show whenever they're playing. When they aren't, whatever else is playing shows instead, and a party always takes over.")
        .font(.system(size: 22))
        .foregroundStyle(.white.opacity(0.45))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 8)
        .padding(.bottom, 20)
      ScrollView {
        VStack(spacing: 12) {
          option(
            title: "Whatever's playing", detail: nil, icon: "dot.radiowaves.left.and.right",
            playing: false, chosen: model.chosenZoneID == nil
          ) { model.choose(nil) }
          ForEach(model.groups) { group in
            let members = model.memberNames(of: group)
            option(
              title: model.name(of: group),
              detail: members.count > 1
                ? "With \(members.dropFirst().formatted(.list(type: .and)))" : nil,
              icon: members.count > 1 ? "hifispeaker.2.fill" : "hifispeaker.fill",
              playing: group.transportState.isActive && group.currentTrack != nil,
              chosen: model.chosenZoneID.map(group.memberZoneIDs.contains) ?? false
            ) { model.choose(group.coordinatorZoneID) }
          }

          Text("Background")
            .font(.system(size: 40, weight: .bold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 40)
            .padding(.leading, -24)
          option(
            title: "Black", detail: nil, icon: "rectangle.fill", playing: false,
            chosen: !model.artBackdrop
          ) { model.setArtBackdrop(false) }
          option(
            title: "Album art", detail: "The playing song's colours, slowly moving",
            icon: "photo.fill", playing: false, chosen: model.artBackdrop
          ) { model.setArtBackdrop(true) }
        }
        .padding(.vertical, 20)
        .padding(.horizontal, 24)
      }
      .scrollClipDisabled()
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func option(
    title: String, detail: String?, icon: String, playing: Bool, chosen: Bool,
    choose: @escaping () -> Void
  ) -> some View {
    Button {
      choose()
      dismiss()
    } label: {
      HStack(spacing: 20) {
        Image(systemName: icon)
          .frame(width: 40)
        VStack(alignment: .leading, spacing: 4) {
          Text(title)
          if let detail {
            Text(detail)
              .font(.system(size: 20))
              .opacity(0.6)
              .lineLimit(1)
          }
        }
        Spacer()
        if playing {
          Text("Playing")
            .font(.system(size: 20, weight: .semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(.green.opacity(0.25), in: Capsule())
            .foregroundStyle(.green)
        }
        if chosen {
          Image(systemName: "checkmark")
            .fontWeight(.bold)
        }
      }
      .font(.system(size: 30, weight: .medium))
      .padding(.vertical, 6)
      .frame(maxWidth: .infinity)
    }
  }

  private func pair(_ endpoint: ServerEndpoint, password: String?) {
    working = true
    failure = nil
    Task {
      defer { working = false }
      do {
        try await model.pair(with: endpoint, password: password)
      } catch {
        failure = error.localizedDescription
      }
    }
  }
}
