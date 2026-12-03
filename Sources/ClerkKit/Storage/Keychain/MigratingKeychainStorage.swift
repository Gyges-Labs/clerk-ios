import Foundation

struct MigratingKeychainStorage: KeychainStorage {
  private let primary: any KeychainStorage
  private let fallback: any KeychainStorage

  init(
    primary: any KeychainStorage,
    fallback: any KeychainStorage
  ) {
    self.primary = primary
    self.fallback = fallback
  }

  func set(_ data: Data, forKey key: String) throws {
    try primary.set(data, forKey: key)
  }

  var coordinatesLegacyIdentity: Bool {
    primary.coordinatesLegacyIdentity
  }

  func withLegacyIdentityWrite<T>(_ body: () throws -> T) throws -> T {
    try primary.withLegacyIdentityWrite(body)
  }

  func data(forKey key: String) throws -> Data? {
    if let data = try primary.data(forKey: key) {
      return data
    }

    if let item = ClerkKeychainKey(rawValue: key), ClerkKeychainKey.legacyIdentityItems.contains(item) {
      // Copying a credential into the primary store is a write, including during a read.
      guard let existing = try fallback.data(forKey: key) else { return nil }
      guard coordinatesLegacyIdentity else { return existing }
      do {
        return try withLegacyIdentityWrite {
          if let current = try primary.data(forKey: key) { return current }
          return try copyFallbackItem(forKey: key)
        }
      } catch LegacyIdentityStorageError.writeInProgress {
        return try primary.data(forKey: key) ?? fallback.data(forKey: key)
      }
    }
    return try copyFallbackItem(forKey: key)
  }

  private func copyFallbackItem(forKey key: String) throws -> Data? {
    guard let data = try fallback.data(forKey: key) else { return nil }
    try? primary.set(data, forKey: key)
    return data
  }

  func deleteItem(forKey key: String) throws {
    var deletionError: Error?

    do {
      try primary.deleteItem(forKey: key)
    } catch {
      deletionError = error
    }

    do {
      try fallback.deleteItem(forKey: key)
    } catch {
      deletionError = deletionError ?? error
    }

    if let deletionError {
      throw deletionError
    }
  }

  func hasItem(forKey key: String) throws -> Bool {
    if try primary.hasItem(forKey: key) {
      return true
    }

    return try fallback.hasItem(forKey: key)
  }
}
