import Foundation
import Security

/// Where the server's bearer token lives. Keychain in the app; in memory in tests.
protocol TokenStore: Sendable {
  func read() -> String?
  func write(_ token: String) throws
  func delete()
}

public enum TokenStoreError: Error, Sendable, Equatable, LocalizedError {
  /// The Keychain refused the token (`OSStatus`).
  case keychain(OSStatus)

  public var errorDescription: String? {
    switch self {
    case .keychain(let status):
      "Couldn't save the server's token in the Keychain (error \(status))."
    }
  }
}

/// A generic-password Keychain item, optionally in a shared access group so the app's extensions
/// (intents, controls) can use the same token.
///
/// A build without the access-group entitlement (the Keychain answers `errSecMissingEntitlement`)
/// uses the app's own Keychain instead, for reads and writes alike, so a token that was written
/// can always be read back.
struct KeychainTokenStore: TokenStore {
  var service: String
  var accessGroup: String?
  var account = "server-token"

  /// The shared group first (when configured), then the app's own Keychain.
  private var queries: [[String: Any]] {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    guard let accessGroup else { return [base] }
    var shared = base
    shared[kSecAttrAccessGroup as String] = accessGroup
    return [shared, base]
  }

  func read() -> String? {
    for query in queries {
      var query = query
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      var result: AnyObject?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecMissingEntitlement { continue }
      guard status == errSecSuccess, let data = result as? Data else { return nil }
      return String(data: data, encoding: .utf8)
    }
    return nil
  }

  func write(_ token: String) throws {
    let data = Data(token.utf8)
    var status = errSecMissingEntitlement
    for query in queries {
      status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
      if status == errSecItemNotFound {
        var add = query
        add[kSecValueData as String] = data
        // Readable by intents and controls while the phone is locked after first unlock.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        status = SecItemAdd(add as CFDictionary, nil)
      }
      if status == errSecMissingEntitlement { continue }
      break
    }
    guard status == errSecSuccess else { throw TokenStoreError.keychain(status) }
  }

  func delete() {
    for query in queries { SecItemDelete(query as CFDictionary) }
  }
}

final class InMemoryTokenStore: TokenStore, @unchecked Sendable {
  private let lock = NSLock()
  private var token: String?
  /// Makes the next `write` throw, as a full or locked Keychain would.
  var failNextWrite: TokenStoreError?

  init(_ token: String? = nil) { self.token = token }

  func read() -> String? { lock.withLock { token } }
  func write(_ token: String) throws {
    try lock.withLock {
      if let failure = failNextWrite {
        failNextWrite = nil
        throw failure
      }
      self.token = token
    }
  }
  func delete() { lock.withLock { token = nil } }
}
