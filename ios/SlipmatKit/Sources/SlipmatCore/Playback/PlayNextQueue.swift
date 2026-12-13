import Foundation
import SonosKit

/// "Play next" that stacks: tapping three songs puts them after the current track in the order
/// tapped, not in reverse. Keeps, per group, how many tracks this session has already put after
/// the current one, and starts again from zero when the current track changes.
@MainActor
public final class PlayNextQueue {
  private struct Stack {
    var currentTrackNumber: Int
    var stacked: Int
  }

  private var stacks: [String: Stack] = [:]

  public init() {}

  /// Where the next "play next" goes: straight after the current track, after any already stacked.
  /// Both positions are 1-based, as Sonos addresses its queue.
  public nonisolated static func insertPosition(currentTrackNumber: Int, alreadyStacked: Int)
    -> Int
  {
    currentTrackNumber + 1 + alreadyStacked
  }

  /// How many this session has stacked after `group`'s current track, given where it is now.
  public func alreadyStacked(in group: Group) -> Int {
    guard let number = group.queueTrackNumber, let stack = stacks[group.id],
      stack.currentTrackNumber == number
    else { return 0 }
    return stack.stacked
  }

  /// Queue `item` to play after the current track (and after earlier "play next"s). A group
  /// that isn't on its queue (radio, TV, idle) gets the item appended, is switched to its queue
  /// and starts playing it.
  ///
  /// - Returns: the 1-based queue position the item went in at.
  @discardableResult
  public func playNext(_ item: PlayableItem, group: Group, household: any SonosHousehold)
    async throws -> Int
  {
    guard group.playbackKind == .queue, let current = group.queueTrackNumber else {
      let position = try await household.addToQueue(
        group: group.id, item, position: 0, asNext: false)
      try await household.playFromQueue(group: group.id, trackNumber: position)
      stacks[group.id] = Stack(currentTrackNumber: position, stacked: 0)
      return position
    }

    let stacked = alreadyStacked(in: group)
    let position = Self.insertPosition(currentTrackNumber: current, alreadyStacked: stacked)
    // Claimed before the await, so a second tap landing while this one is in flight stacks
    // behind it rather than racing it for the same slot.
    stacks[group.id] = Stack(currentTrackNumber: current, stacked: stacked + 1)
    do {
      try await household.addToQueue(group: group.id, item, position: position, asNext: true)
    } catch {
      if let stack = stacks[group.id], stack.currentTrackNumber == current {
        stacks[group.id]?.stacked = max(0, stack.stacked - 1)
      }
      throw error
    }
    return position
  }

  /// Forget everything stacked, e.g. after the queue is cleared or replaced.
  public func reset(group groupID: String? = nil) {
    if let groupID { stacks[groupID] = nil } else { stacks.removeAll() }
  }
}
