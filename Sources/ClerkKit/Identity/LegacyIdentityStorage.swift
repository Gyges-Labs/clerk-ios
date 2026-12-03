import Foundation

actor LegacyIdentityStorage {
  func tokenData(in keychain: any KeychainStorage) throws -> Data? {
    try keychain.data(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue)
  }

  func token(in keychain: any KeychainStorage) throws -> String? {
    try keychain.string(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue)
  }

  func persist(_ identity: ClerkIdentitySnapshot, updateClient: Bool, in keychain: any KeychainStorage) throws -> Bool {
    let token = identity.deviceToken
    let key = ClerkKeychainKey.clerkDeviceToken.rawValue
    let data = token.map { Data($0.utf8) }
    let previous = try tokenData(in: keychain)
    let previousToken = previous.flatMap { String(data: $0, encoding: .utf8) }
    let identityChanged = previousToken.nilIfEmpty != token.nilIfEmpty
    if identityChanged {
      // A process that restarts after the token write must not hydrate the previous client.
      for key in [ClerkKeychainKey.cachedClient, .cachedClientServerDate] {
        if try keychain.hasItem(forKey: key.rawValue) {
          try keychain.deleteItem(forKey: key.rawValue)
        }
      }
    } else if updateClient {
      // With an unchanged token, replacing the cached client commits an account switch or sign-out.
      try keychain.persistCachedClient(identity.client)
    }
    if previous != data {
      if let data {
        try keychain.set(data, forKey: key)
      } else {
        try keychain.deleteItem(forKey: key)
      }
    }
    return identityChanged
  }
}

extension KeychainStorage {
  func persistCachedClient(_ client: Client?) throws {
    let key = ClerkKeychainKey.cachedClient.rawValue
    guard let client else {
      if try hasItem(forKey: key) { try deleteItem(forKey: key) }
      return
    }
    let data = try JSONEncoder.sortedClerkEncoder.encode(client)
    if let previous = try self.data(forKey: key) {
      if previous == data { return }
      // Older caches used unordered keys. Compare the serialized values without round-tripping through Client.
      if let stored = try? sortedJSONData(previous), try stored == sortedJSONData(data) { return }
    }
    try set(data, forKey: key)
  }

  private func sortedJSONData(_ data: Data) throws -> Data {
    try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: [.sortedKeys])
  }
}
