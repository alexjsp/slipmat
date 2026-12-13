import Foundation
import Synchronization

/// Holds the latest snapshot and fans it out to any number of `AsyncStream` consumers.
///
/// Each stream yields the current snapshot as soon as it is created, then every published
/// change. Slow consumers only ever see the newest value (`bufferingNewest(1)`): a snapshot is a
/// whole picture of the house, so skipping intermediate ones loses nothing.
final class SnapshotBroadcaster: Sendable {
  private struct State {
    var snapshot: HouseholdSnapshot
    var continuations: [UUID: AsyncStream<HouseholdSnapshot>.Continuation] = [:]
  }

  private let state: Mutex<State>

  init(_ initial: HouseholdSnapshot = .empty) {
    state = Mutex(State(snapshot: initial))
  }

  var current: HouseholdSnapshot { state.withLock { $0.snapshot } }

  func stream() -> AsyncStream<HouseholdSnapshot> {
    let (stream, continuation) = AsyncStream<HouseholdSnapshot>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    let id = UUID()
    let snapshot = state.withLock { state in
      state.continuations[id] = continuation
      return state.snapshot
    }
    continuation.yield(snapshot)
    continuation.onTermination = { [weak self] _ in
      _ = self?.state.withLock { $0.continuations.removeValue(forKey: id) }
    }
    return stream
  }

  /// Replaces the snapshot, bumping `revision`, and yields it to every consumer.
  /// No-op when nothing but the revision would change.
  func publish(_ update: (inout HouseholdSnapshot) -> Void) {
    let (snapshot, continuations) = state.withLock {
      state -> (HouseholdSnapshot?, [AsyncStream<HouseholdSnapshot>.Continuation]) in
      var next = state.snapshot
      update(&next)
      next.revision = state.snapshot.revision
      guard next != state.snapshot else { return (nil, []) }
      next.revision += 1
      state.snapshot = next
      return (next, Array(state.continuations.values))
    }
    guard let snapshot else { return }
    for continuation in continuations { continuation.yield(snapshot) }
  }
}
