import SlipmatCore
import SonosKit
import SwiftUI

struct SettingsView: View {
  @Environment(AppModel.self) private var model

  var body: some View {
    NavigationStack {
      Form {
        ServerSection()
        Section {
          NavigationLink {
            BlocklistEditor()
          } label: {
            LabeledContent("Blocked tracks", value: "\(model.store.blocklist.filter(\.enabled).count)")
          }
        } footer: {
          Text("Tracks matching these rules are taken out of the queue when a preset starts.")
        }
        SpeakersSection()
        Section {
          LabeledContent("Version", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
        }
      }
      .scrollDismissesKeyboard(.immediately)
      .navigationTitle("Settings")
    }
  }
}

private struct ServerSection: View {
  @Environment(AppModel.self) private var model
  @State private var pairing: ServerEndpoint?
  @State private var manualAddress = ""
  @State private var checking = false
  @State private var failure: String?

  var body: some View {
    let server = model.server
    Section {
      if let endpoint = server.pairedEndpoint {
        HStack {
          Image(systemName: "server.rack")
          VStack(alignment: .leading, spacing: 2) {
            Text(endpoint.name)
            Text(endpoint.baseURL.host() ?? endpoint.baseURL.absoluteString)
              .font(.caption).foregroundStyle(.secondary)
          }
          Spacer()
          StatusBadge(status: server.status)
        }
        Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
          Task { await server.syncNow() }
        }
        if server.status == .unauthorized {
          Button("Pair Again", systemImage: "key") { pairing = endpoint }
        }
        Button("Unpair", systemImage: "link.badge.minus", role: .destructive) { server.unpair() }
      } else {
        ForEach(server.discovered) { endpoint in
          Button {
            pairing = endpoint
          } label: {
            HStack {
              Image(systemName: "server.rack")
              VStack(alignment: .leading) {
                Text(endpoint.name)
                Text(endpoint.baseURL.host() ?? "").font(.caption).foregroundStyle(.secondary)
              }
              Spacer()
              Text("Pair").foregroundStyle(.tint)
            }
            .contentShape(.rect)
          }
          .buttonStyle(.plain)
        }
        if server.discovered.isEmpty {
          HStack(spacing: 10) {
            ProgressView()
            Text("Looking for a Slipmat server…").foregroundStyle(.secondary)
          }
        }
        HStack {
          TextField("Address, e.g. 192.168.1.10:5544", text: $manualAddress)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
          if checking {
            ProgressView()
          } else {
            Button("Connect") { connectManually() }.disabled(manualAddress.isEmpty)
          }
        }
        if let failure { Text(failure).font(.footnote).foregroundStyle(.red) }
      }
    } header: {
      Text("Slipmat Server")
    } footer: {
      Text(server.isPaired
        ? "Presets and the blocklist stay in sync with your server. Presets that wind down run on the server."
        : "Slipmat works on its own. Pair with a Slipmat server to sync presets and use wind-down.")
    }
    .onAppear { server.startDiscovery() }
    .onDisappear { server.stopDiscovery() }
    .sheet(item: $pairing) { endpoint in PairSheet(endpoint: endpoint) }
  }

  private func connectManually() {
    checking = true
    failure = nil
    Task {
      defer { checking = false }
      do { pairing = try await model.server.endpoint(forManualAddress: manualAddress) } catch {
        failure = error.localizedDescription
      }
    }
  }
}

private struct StatusBadge: View {
  var status: ServerConnection.Status

  var body: some View {
    switch status {
    case .connected(let lastSync):
      Label(lastSync.map { "Synced \($0.formatted(.relative(presentation: .named)))" } ?? "Connected", systemImage: "checkmark.circle.fill")
        .foregroundStyle(.green).font(.caption)
    case .connecting: ProgressView()
    case .offline(let reason): Label(reason, systemImage: "wifi.slash").foregroundStyle(.orange).font(.caption)
    case .unauthorized: Label("Unpaired by server", systemImage: "key.slash").foregroundStyle(.red).font(.caption)
    case .unpaired: EmptyView()
    }
  }
}

private struct PairSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  var endpoint: ServerEndpoint
  @State private var password = ""
  @State private var working = false
  @State private var failure: String?

  var body: some View {
    NavigationStack {
      Form {
        Section {
          LabeledContent("Server", value: endpoint.name)
          LabeledContent("Address", value: endpoint.baseURL.host() ?? endpoint.baseURL.absoluteString)
        }
        if endpoint.authRequired != false {
          Section {
            SecureField("Password", text: $password)
              .textContentType(.password)
              .submitLabel(.go)
              .onSubmit(pair)
          } footer: {
            Text("Used once to pair this device. You can unpair it from the server's Settings page.")
          }
        }
        if let failure { Section { Text(failure).foregroundStyle(.red) } }
      }
      .navigationTitle("Pair")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) {
          if working {
            ProgressView()
          } else {
            Button("Pair", systemImage: "checkmark") { pair() }
          }
        }
      }
    }
    .presentationDetents([.medium])
  }

  private func pair() {
    working = true
    failure = nil
    Task {
      defer { working = false }
      do {
        try await model.server.pair(with: endpoint, password: password.isEmpty ? nil : password)
        Haptics.success()
        dismiss()
      } catch {
        Haptics.error()
        failure = error.localizedDescription
      }
    }
  }
}

private struct SpeakersSection: View {
  @Environment(AppModel.self) private var model
  @State private var manualHost = HouseholdFactory.manualHost ?? ""

  var body: some View {
    Section {
      LabeledContent("Rooms", value: "\(model.snapshot.zones.count)")
      TextField("Speaker IP (optional)", text: $manualHost)
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .keyboardType(.numbersAndPunctuation)
        .submitLabel(.done)
        .onSubmit { HouseholdFactory.manualHost = manualHost }
      Button("Refresh Speakers", systemImage: "arrow.clockwise") {
        Task { await model.household.refresh() }
      }
    } header: {
      Text("Speakers")
    } footer: {
      Text("Speakers are found automatically. If yours aren't, enter any one speaker's IP address and relaunch.")
    }
  }
}

struct BlocklistEditor: View {
  @Environment(AppModel.self) private var model
  @State private var rules: [BlockRule] = []
  @State private var loaded = false

  var body: some View {
    List {
      ForEach($rules) { $rule in
        VStack(alignment: .leading, spacing: 8) {
          HStack {
            TextField("Pattern", text: $rule.pattern)
            Toggle("", isOn: $rule.enabled).labelsHidden()
          }
          HStack {
            Picker("Field", selection: $rule.field) {
              ForEach(BlockField.allCases, id: \.self) { Text($0.rawValue.capitalized) }
            }
            Picker("Match", selection: $rule.match) {
              ForEach(BlockMatch.allCases, id: \.self) { Text($0.rawValue) }
            }
          }
          .pickerStyle(.menu)
          .labelsHidden()
          .font(.caption)
        }
      }
      .onDelete { rules.remove(atOffsets: $0) }
      Button("Add Rule", systemImage: "plus") {
        rules.append(BlockRule(pattern: ""))
      }
    }
    .navigationTitle("Blocklist")
    .overlay {
      if rules.isEmpty {
        ContentUnavailableView("Nothing blocked", systemImage: "hand.raised", description: Text("Block an artist, title or album you never want a preset to play."))
      }
    }
    .onAppear {
      if !loaded {
        rules = model.store.blocklist
        loaded = true
      }
    }
    .onDisappear {
      let cleaned = rules.filter { !$0.pattern.trimmingCharacters(in: .whitespaces).isEmpty }
      if cleaned != model.store.blocklist { model.store.setBlocklist(cleaned) }
    }
  }
}
