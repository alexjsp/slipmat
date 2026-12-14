import SwiftUI

/// Keeps anything from sitting on the same pixels for long. Every 30 seconds the whole picture
/// drifts a few points, and every 3 minutes its two halves swap sides, slowly enough to read as
/// the screen rearranging itself rather than a jump.
struct BurnInGuard<Content: View>: View {
  @ViewBuilder var content: (_ swapped: Bool) -> Content

  static var driftEvery: Duration {
    #if DEBUG
      // `-fastBurnIn`: drift every 2 seconds and swap every 12, to see it working.
      if ProcessInfo.processInfo.arguments.contains("-fastBurnIn") { return .seconds(2) }
    #endif
    return .seconds(30)
  }
  /// Drifts per swap: 6 × 30 seconds.
  static var driftsPerSwap: Int { 6 }
  static var driftRange: ClosedRange<CGFloat> { -14...14 }

  @State private var swapped = false
  @State private var drift = CGSize.zero

  var body: some View {
    content(swapped)
      // Laid out once for the whole screen, then drawn shifted. `.offset` would move the view in
      // the window, which changes how much of the safe area it overlaps, and so reflows it: the
      // drift came out several times bigger and rewrapped text. `visualEffect` only moves pixels.
      .ignoresSafeArea()
      .visualEffect { [drift] view, _ in view.offset(drift) }
      .task {
        var drifts = 0
        while !Task.isCancelled {
          try? await Task.sleep(for: Self.driftEvery)
          drifts += 1
          withAnimation(.easeInOut(duration: 4)) {
            drift = CGSize(
              width: .random(in: Self.driftRange), height: .random(in: Self.driftRange))
          }
          if drifts.isMultiple(of: Self.driftsPerSwap) {
            withAnimation(.smooth(duration: 1.6)) { swapped.toggle() }
          }
        }
      }
  }
}

/// Two halves side by side, in either order. Swapping moves each half across rather than redrawing
/// it, so artwork and the QR code slide into place instead of reloading.
struct SwappableSplit<Leading: View, Trailing: View>: View {
  var swapped: Bool
  var leadingFraction: CGFloat
  @ViewBuilder var leading: Leading
  @ViewBuilder var trailing: Trailing

  var body: some View {
    GeometryReader { geo in
      let leadingWidth = geo.size.width * leadingFraction
      let trailingWidth = geo.size.width - leadingWidth
      ZStack(alignment: .topLeading) {
        leading
          .frame(width: leadingWidth, height: geo.size.height)
          .offset(x: swapped ? trailingWidth : 0)
        trailing
          .frame(width: trailingWidth, height: geo.size.height)
          .offset(x: swapped ? 0 : leadingWidth)
      }
    }
  }
}
