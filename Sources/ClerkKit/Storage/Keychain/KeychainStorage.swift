import Foundation
import Security

/// Errors that can occur when interacting with the keychain.
enum KeychainError: Error, LocalizedError {
  case unexpectedStatus(OSStatus)
  case invalidStringEncoding

  var isMissingEntitlement: Bool {
    guard case .unexpectedStatus(errSecMissingEntitlement) = self else {
      return false
    }
    return true
  }

  var errorDescription: String? {
    switch self {
    case .unexpectedStatus(let status):
      if let message = SecCopyErrorMessageString(status, nil) as String? {
        "Keychain operation failed with OSStatus \(status): \(message)"
      } else {
        "Keychain operation failed with OSStatus \(status)."
      }
    case .invalidStringEncoding:
      "Keychain item data could not be decoded as a UTF-8 string."
    }
  }

  var failureReason: String? {
    switch self {
    case .unexpectedStatus(errSecMissingEntitlement):
      "The app is not signed with the configured Keychain access group. Enable Keychain Sharing and make sure Clerk.Options.keychainConfig.accessGroup matches a signed keychain-access-groups entitlement."
    case .unexpectedStatus:
      nil
    case .invalidStringEncoding:
      "The stored Keychain item is not valid UTF-8 data."
    }
  }
}

/// Lightweight interface describing the operations the Clerk SDK needs from a keychain.
protocol KeychainStorage: Sendable {
  var coordinatesLegacyIdentity: Bool { get }
  func withLegacyIdentityWrite<T>(_ body: () throws -> T) throws -> T
  func set(_ data: Data, forKey key: String) throws
  func data(forKey key: String) throws -> Data?
  func deleteItem(forKey key: String) throws
  func hasItem(forKey key: String) throws -> Bool
}

enum LegacyIdentityStorageError: LocalizedError {
  case writeInProgress
  case requestIdentityChanged
  case inaccessibleAppGroup

  var errorDescription: String? {
    switch self {
    case .writeInProgress: "Another process is still updating Clerk's saved identity."
    case .requestIdentityChanged: "The saved identity changed before this operation could complete."
    case .inaccessibleAppGroup: "Clerk cannot access the configured App Group."
    }
  }

  var failureReason: String? {
    guard case .inaccessibleAppGroup = self else { return nil }
    return "Enable App Groups for each participating target and match legacyIdentityAppGroup to a signed App Group entitlement."
  }
}

/// Wait only for contention. Each attempt must acquire the lock before mutating storage.
func withAvailableLegacyIdentity<T>(
  isolation _: isolated (any Actor)? = #isolation, _ operation: () throws -> T
) async throws -> T {
  let clock = ContinuousClock()
  let deadline = clock.now.advanced(by: .seconds(5))
  while true {
    try Task.checkCancellation()
    do { return try operation() } catch LegacyIdentityStorageError.writeInProgress {
      guard clock.now < deadline else { throw LegacyIdentityStorageError.writeInProgress }
      try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(25))))
    }
  }
}

private final class LocalLegacyWriters: @unchecked Sendable {
  static let shared = LocalLegacyWriters()
  let lock = NSLock()
  var active = Set<ObjectIdentifier>()
}

extension KeychainStorage {
  /// In-memory and injected stores are process-local. SystemKeychain defines the on-device contract.
  var coordinatesLegacyIdentity: Bool {
    true
  }

  func withLegacyIdentityWrite<T>(_ body: () throws -> T) throws -> T {
    let writers = LocalLegacyWriters.shared
    let scope = type(of: self) is AnyClass ? ObjectIdentifier(self as AnyObject) : ObjectIdentifier(Self.self)
    guard writers.lock.withLock({ writers.active.insert(scope).inserted }) else {
      throw LegacyIdentityStorageError.writeInProgress
    }
    defer { _ = writers.lock.withLock { writers.active.remove(scope) } }
    return try body()
  }

  func set(_ value: String, forKey key: String) throws {
    try set(Data(value.utf8), forKey: key)
  }

  func string(forKey key: String) throws -> String? {
    guard let data = try data(forKey: key) else { return nil }
    guard let string = String(data: data, encoding: .utf8) else {
      throw KeychainError.invalidStringEncoding
    }
    return string
  }
}
