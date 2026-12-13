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
    NavigationStack {
      List {
        Section {
          room(nil, title: "Any room that's playing")
          ForEach(model.rooms) { zone in
            room(zone.id, title: zone.name)
          }
        } header: {
          Text("Room")
        } footer: {
          Text("Shows this room whenever it's playing, and any other room that is when it isn't. A party always takes over.")
        }

        Section {
          if let paired = model.server.pairedEndpoint {
            LabeledContent("Paired with", value: paired.name)
            Button("Unpair", role: .destructive) { model.unpair() }
          } else if model.server.discovered.isEmpty {
            Label("Looking for Slipmat…", systemImage: "magnifyingglass")
              .foregroundStyle(.secondary)
          } else {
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
                LabeledContent("Pair with \(endpoint.name)", value: endpoint.baseURL.host() ?? "")
              }
            }
          }
          if let failure {
            Text(failure).foregroundStyle(.red)
          }
        } header: {
          Text("Slipmat")
        } footer: {
          Text("Paired, this TV is the party's host. On the home network it shows the party either way.")
        }
      }
      .navigationTitle("Settings")
      .disabled(working)
    }
    // A full-screen cover is see-through on tvOS; the screen behind would read through the list.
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

  private func room(_ zoneID: String?, title: String) -> some View {
    Button {
      model.choose(zoneID)
      dismiss()
    } label: {
      HStack {
        Text(title)
        Spacer()
        if model.chosenZoneID == zoneID {
          Image(systemName: "checkmark")
        }
      }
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
