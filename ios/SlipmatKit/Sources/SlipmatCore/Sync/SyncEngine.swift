import Foundation

/// One round of two-way sync between a `PresetStore` and a server: pull what changed, then push
/// what was edited here. Newest edit wins, by `updatedAt`, on both sides (docs/IOS.md).
@MainActor
struct SyncEngine {
  var store: PresetStore
  var api: SlipmatAPI
  /// Keys the cursor, so pairing with a different server starts from a full sync.
  var serverKey: String

  struct Report: Equatable {
    /// Presets the server rejected outright (HTTP 400), left dirty here.
    var rejected: [String] = []
  }

  @discardableResult
  func run() async throws -> Report {
    try await pull()
    return try await push()
  }

  func pull() async throws {
    let response = try await api.sync(since: store.cursor(for: serverKey))
    for preset in response.presets { store.applyRemote(preset) }
    for tombstone in response.deletedPresetIds {
      store.applyRemoteDeletion(id: tombstone.id, deletedAt: tombstone.deletedAt)
    }
    if response.full { store.dropClean(notIn: Set(response.presets.map(\.id))) }
    if let blocklist = response.blocklist {
      store.applyRemoteBlocklist(rules: blocklist.rules, updatedAt: blocklist.updatedAt)
    }
    // Only a pull moves the cursor. A push response's cursor could be past a change another
    // device made in between, which would then never be pulled.
    store.setCursor(response.cursor, for: serverKey)
  }

  func push() async throws -> Report {
    var report = Report()
    for preset in store.dirtyPresets {
      do {
        let response = try await api.push(preset)
        if response.applied {
          store.markPushed(id: preset.id, updatedAt: preset.updatedAt)
        } else {
          store.adoptServerCopy(response.preset, id: preset.id, pushedAt: preset.updatedAt)
        }
      } catch SlipmatAPIError.http(status: 400, _) {
        report.rejected.append(preset.id)
      }
    }

    for tombstone in store.dirtyTombstones {
      _ = try await api.pushDeletion(id: tombstone.id, deletedAt: tombstone.deletedAt)
      // Not applied means the server has a newer edit; the next pull brings it back.
      store.clearTombstone(id: tombstone.id, deletedAt: tombstone.deletedAt)
    }

    if let blocklist = store.dirtyBlocklist {
      let response = try await api.pushBlocklist(
        rules: blocklist.rules, updatedAt: blocklist.updatedAt)
      if response.applied {
        store.markBlocklistPushed(updatedAt: blocklist.updatedAt)
      } else {
        store.adoptServerBlocklist(
          rules: response.blocklist.rules, updatedAt: response.blocklist.updatedAt,
          pushedAt: blocklist.updatedAt)
      }
    }
    return report
  }
}
