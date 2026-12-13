import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// A QR code for the party's invite page, and the link to send to a group chat. Guests need no
/// app: the page works in any browser, on the same network or, when the server has a public
/// address, from anywhere. The host can swap the link for a new one.
struct PartyInviteSheet: View {
  @Environment(AppModel.self) private var model
  @Environment(\.dismiss) private var dismiss
  var partyName: String

  @State private var confirmNewLink = false
  @State private var resetting = false

  var body: some View {
    NavigationStack {
      ScrollView {
        // Nothing while the sheet goes away after the party ends.
        if model.party.party != nil, let url = model.party.inviteURL {
          content(url)
        }
      }
      .navigationTitle("Invite Guests")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done", systemImage: "checkmark") { dismiss() }
        }
      }
    }
    .presentationDetents([.large])
  }

  private func content(_ url: URL) -> some View {
    VStack(spacing: 22) {
      Text("Scan to vote on what plays next")
        .font(.headline)
        .multilineTextAlignment(.center)
      if let code = QRCode.image(for: url.absoluteString) {
        Image(uiImage: code)
          .interpolation(.none)
          .resizable()
          .scaledToFit()
          .frame(maxWidth: 240)
          .padding(20)
          .background(.white, in: .rect(cornerRadius: 28, style: .continuous))
          .accessibilityLabel("QR code for \(url.absoluteString)")
      }
      Text(url.absoluteString)
        .font(.callout.monospaced())
        .foregroundStyle(.secondary)
        .textSelection(.enabled)
      ShareLink(
        item: url, subject: Text(partyName),
        message: Text("Join the party and vote on what plays next")
      ) {
        Label("Share Link", systemImage: "square.and.arrow.up")
          .font(.headline)
          .padding(.horizontal, 8)
      }
      .buttonStyle(.glassProminent)
      .controlSize(.large)
      .accessibilityIdentifier("partyShareLink")
      Text(
        model.party.state?.publicUrl == nil
          ? "Anyone on this Wi-Fi network can open the link to vote and add songs."
          : "Anyone with the link can vote and add songs, wherever they are."
      )
      .font(.footnote)
      .foregroundStyle(.secondary)
      .multilineTextAlignment(.center)
      if model.party.party?.inviteToken != nil {
        VStack(spacing: 8) {
          Button {
            confirmNewLink = true
          } label: {
            if resetting {
              ProgressView()
            } else {
              Label("New Link", systemImage: "arrow.triangle.2.circlepath")
            }
          }
          .buttonStyle(.glass)
          .disabled(resetting)
          .accessibilityIdentifier("partyNewLink")
          .confirmationDialog(
            "Make a new link?", isPresented: $confirmNewLink, titleVisibility: .visible
          ) {
            Button("New Link", action: newLink)
          } message: {
            Text("The old link and QR code stop working. People already in stay in.")
          }
          Text("Old links stop working; people already in stay in.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(.top, 8)
      }
    }
    .padding(24)
    .frame(maxWidth: .infinity)
  }

  private func newLink() {
    resetting = true
    Task {
      defer { resetting = false }
      do {
        try await model.party.resetInvite()
        Haptics.success()
      } catch {
        model.show(error)
      }
    }
  }
}

enum QRCode {
  /// Drawn at its natural size, one pixel a module; scale it up with `.interpolation(.none)` so the
  /// modules stay crisp.
  static func image(for text: String) -> UIImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage,
      let cgImage = CIContext().createCGImage(output, from: output.extent)
    else { return nil }
    return UIImage(cgImage: cgImage)
  }
}
