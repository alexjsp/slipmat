import SonosKit
import SwiftUI

/// Turns what a group is playing from its queue into a party, through the paired server. The
/// music doesn't stop; the server just starts taking votes on what comes up.
struct StartPartySheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  var group: SonosKit.Group

  @State private var hideExplicit = false
  @State private var shuffle = false
  @State private var starting = false
  @State private var failure: String?

  var body: some View {
    NavigationStack {
      Form {
        Section {
          Text("Guests vote on what plays next and add songs. The music keeps playing.")
            .foregroundStyle(.secondary)
        }
        Section {
          Toggle("Hide explicit songs", systemImage: "e.square", isOn: $hideExplicit)
            .accessibilityIdentifier("startPartyHideExplicit")
          Toggle("Shuffle what's coming up", systemImage: "shuffle", isOn: $shuffle)
            .accessibilityIdentifier("startPartyShuffle")
        }
        if let failure {
          Section {
            Label(failure, systemImage: "exclamationmark.triangle.fill")
              .foregroundStyle(.red)
              .accessibilityIdentifier("startPartyError")
          }
        }
        Section {
          Button(action: start) {
            ZStack {
              if starting {
                ProgressView()
              } else {
                Label("Start", systemImage: "party.popper.fill")
                  // A Form tints the icon with the accent, which vanishes on the red button.
                  .foregroundStyle(.white)
              }
            }
            .font(.headline)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
          }
          .buttonStyle(.glassProminent)
          .controlSize(.large)
          .accessibilityIdentifier("startPartyConfirm")
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets())
      }
      .disabled(starting)
      .navigationTitle("Start a Party")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("Cancel", systemImage: "xmark") { dismiss() }
        }
      }
    }
    .presentationDetents([.medium])
  }

  private func start() {
    starting = true
    failure = nil
    Task {
      defer { starting = false }
      do {
        try await model.startParty(on: group, hideExplicit: hideExplicit, shuffle: shuffle)
        Haptics.success()
        dismiss()
      } catch {
        Haptics.error()
        failure = error.localizedDescription
      }
    }
  }
}
