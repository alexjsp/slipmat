import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// A QR code for the server's party page, and the link to send to a group chat. Guests need no
/// app: the page works in any browser on the same network.
struct PartyInviteSheet: View {
  @Environment(\.dismiss) private var dismiss
  var url: URL
  var partyName: String

  var body: some View {
    NavigationStack {
      ScrollView {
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
          Text("Anyone on this Wi-Fi network can open the link to vote and add songs.")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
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
