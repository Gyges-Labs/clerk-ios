import Foundation

/// The raw values are also mirrored under the historical keys for clients that read those keys directly.
struct LegacyIdentityItems: Codable, Equatable {
  private struct Record: Codable {
    let identity: LegacyIdentityItems
  }

  var token: Data?
  var client: Data?
  var serverDate: Data?

  static func committed(in keychain: any KeychainStorage) throws -> Self? {
    try keychain.data(forKey: ClerkKeychainKey.legacyIdentity.rawValue).map {
      try JSONDecoder().decode(Record.self, from: $0).identity
    }
  }

  static func load(from keychain: any KeychainStorage) throws -> Self {
    if let items = try committed(in: keychain) { return items }
    let initial = try legacyItems(in: keychain)
    return try committed(in: keychain) ?? initial
  }

  static func legacyItems(in keychain: any KeychainStorage) throws -> Self {
    try Self(token: keychain.data(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue),
             client: keychain.data(forKey: ClerkKeychainKey.cachedClient.rawValue),
             serverDate: keychain.data(forKey: ClerkKeychainKey.cachedClientServerDate.rawValue))
  }

  static func tokenData(in keychain: any KeychainStorage) throws -> Data? {
    if let items = try committed(in: keychain) { return items.token }
    let initial = try keychain.data(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue)
    if let items = try committed(in: keychain) { return items.token }
    return initial
  }

  static func token(in keychain: any KeychainStorage) throws -> String? {
    guard let data = try tokenData(in: keychain) else { return nil }
    guard let value = String(data: data, encoding: .utf8) else { throw KeychainError.invalidStringEncoding }
    return value
  }

  var decodedClient: Client? {
    get throws { try client.map { try JSONDecoder.clerkDecoder.decode(Client.self, from: $0) } }
  }

  var decodedDate: Date? {
    serverDate.flatMap { String(data: $0, encoding: .utf8) }.flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
  }

  mutating func setClient(_ value: Client?) throws {
    let data = try value.map { try JSONEncoder.sortedClerkEncoder.encode($0) }
    if !Self.sameClient(client, data) { client = data }
  }

  mutating func setDate(_ value: Date?) {
    if let value, decodedDate == value { return }
    serverDate = value.map { Data(String($0.timeIntervalSince1970).utf8) }
  }

  private static func sameClient(_ lhs: Data?, _ rhs: Data?) -> Bool {
    if lhs == rhs { return true }
    guard let lhs, let rhs, let left = try? sortedJSONData(lhs), let right = try? sortedJSONData(rhs) else { return false }
    return left == right
  }

  private static func sortedJSONData(_ data: Data) throws -> Data {
    try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: [.sortedKeys])
  }

  func commit(in keychain: any KeychainStorage) throws {
    try keychain.set(JSONEncoder().encode(Record(identity: self)), forKey: ClerkKeychainKey.legacyIdentity.rawValue)
  }

  func writeLegacyItems(in keychain: any KeychainStorage, replacing previous: Self) throws {
    try write(token, replacing: previous.token, key: .clerkDeviceToken, in: keychain)
    try write(serverDate, replacing: previous.serverDate, key: .cachedClientServerDate, in: keychain)
    if !Self.sameClient(client, previous.client) {
      try write(client, replacing: previous.client, key: .cachedClient, in: keychain)
    }
  }

  private func write(_ data: Data?, replacing previous: Data?, key: ClerkKeychainKey, in keychain: any KeychainStorage) throws {
    guard data != previous else { return }
    if let data { try keychain.set(data, forKey: key.rawValue) }
    else { try keychain.deleteItem(forKey: key.rawValue) }
  }
}

actor LegacyIdentityStorage {
  static let shared = LegacyIdentityStorage()

  func tokenData(in keychain: any KeychainStorage) throws -> Data? {
    try LegacyIdentityItems.tokenData(in: keychain)
  }

  func token(in keychain: any KeychainStorage) throws -> String? {
    try LegacyIdentityItems.token(in: keychain)
  }

  func persist(_ identity: ClerkIdentitySnapshot, updateClient: Bool, in keychain: any KeychainStorage) throws -> Bool {
    try update(in: keychain) { items in
      let previous = items.token.flatMap { String(data: $0, encoding: .utf8) }.nilIfEmpty
      let changed = previous != identity.deviceToken.nilIfEmpty
      items.token = identity.deviceToken.map { Data($0.utf8) }
      if changed || updateClient {
        try items.setClient(identity.client)
        if identity.serverDate != nil || identity.state == .cleared || changed { items.setDate(identity.serverDate) }
      }
      return changed
    }
  }

  func cacheClient(_ client: Client?, serverDate: Date?, in keychain: any KeychainStorage) throws {
    try update(in: keychain) { items in
      try items.setClient(client)
      items.setDate(serverDate)
    }
  }

  func cacheDate(_ date: Date, in keychain: any KeychainStorage) throws {
    try update(in: keychain) { $0.setDate(date) }
  }

  private func update<T>(in keychain: any KeychainStorage, _ change: (inout LegacyIdentityItems) throws -> T) throws -> T {
    let committed = try LegacyIdentityItems.committed(in: keychain)
    let mirrors = try LegacyIdentityItems.legacyItems(in: keychain)
    let previous = committed ?? mirrors
    var next = previous
    let result = try change(&next)
    guard next != previous else {
      if committed != nil, mirrors != previous { try previous.writeLegacyItems(in: keychain, replacing: mirrors) }
      return result
    }
    // Preserve an existing pre-snapshot installation before the first individual key changes.
    if committed == nil { try previous.commit(in: keychain) }
    do {
      try next.writeLegacyItems(in: keychain, replacing: mirrors)
      try next.commit(in: keychain)
    } catch {
      // The committed record remains authoritative even if the Keychain also rejects restoration of a mirror.
      do { try previous.writeLegacyItems(in: keychain, replacing: LegacyIdentityItems.legacyItems(in: keychain)) }
      catch { ClerkLogger.logError(error, message: "Failed to restore the legacy identity Keychain mirrors") }
      throw error
    }
    return result
  }
}
