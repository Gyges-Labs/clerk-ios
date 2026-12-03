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

enum LegacyIdentityStorageError: Error {
  case writeInProgress
  case requestIdentityChanged
  case inaccessibleAppGroup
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
