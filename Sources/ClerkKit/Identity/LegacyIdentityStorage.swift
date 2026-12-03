import CryptoKit
import Foundation

/// The three historical items remain readable and writable by older SDKs sharing this Keychain.
struct LegacyIdentityItems: Codable, Equatable {
  fileprivate enum Write: Codable {
    struct Fields: Codable, Equatable {
      let tokenDigest: Data?
      var client: Data?
      var serverDate: Data?

      init(_ items: LegacyIdentityItems) {
        tokenDigest = items.token.map { Data(SHA256.hash(data: $0)) }
        client = items.client
        serverDate = items.serverDate
      }
    }

    case finished(UUID)
    case pending(previous: Fields, intended: Fields)

    func identity(for items: LegacyIdentityItems) -> LegacyIdentityItems {
      guard case let .pending(previous, intended) = self,
            items.token != nil || items.client != nil || items.serverDate != nil
      else { return items }
      let current = Fields(items)
      guard current != previous, current != intended else { return items }
      var intermediate = previous
      intermediate.serverDate = intended.serverDate
      if current != intermediate {
        intermediate.client = intended.client
        guard current == intermediate else { return items }
      }
      return LegacyIdentityItems(token: items.token, client: previous.client, serverDate: previous.serverDate)
    }

    func save(in keychain: any KeychainStorage) throws {
      try keychain.set(JSONEncoder().encode(self), forKey: ClerkKeychainKey.legacyIdentity.rawValue)
    }

    static func decode(_ data: Data) throws -> Self? {
      do {
        return try JSONDecoder().decode(Self.self, from: data)
      } catch {
        // Discard the previous snapshot format at the next write. Its contents cannot authorize a session.
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard object?["identity"] is [String: Any] else { throw error }
        return nil
      }
    }
  }

  var token: Data?
  var client: Data?
  var serverDate: Data?

  fileprivate struct Read {
    let stored: LegacyIdentityItems
    let write: Write?
    let needsRecovery: Bool
    var unreadable = false

    var identity: LegacyIdentityItems {
      if unreadable { return LegacyIdentityItems(token: stored.token, client: nil, serverDate: nil) }
      let items = write?.identity(for: stored) ?? stored
      return items.withVerifiedClient()
    }
  }

  static func load(from keychain: any KeychainStorage) throws -> Self {
    try read(in: keychain).identity
  }

  fileprivate static func read(in keychain: any KeychainStorage) throws -> Read {
    guard keychain.coordinatesLegacyIdentity else {
      return try Read(stored: legacyItems(in: keychain), write: nil, needsRecovery: false)
    }
    let key = ClerkKeychainKey.legacyIdentity.rawValue
    var revision = try keychain.data(forKey: key)
    // Launch hydration can run on the main actor. Let its existing refresh handle a busy store.
    for _ in 0 ..< 2 {
      let stored = try legacyItems(in: keychain)
      let observed = try keychain.data(forKey: key)
      if revision == observed {
        guard let observed else { return Read(stored: stored, write: nil, needsRecovery: false) }
        let write: Write?
        do { write = try Write.decode(observed) }
        catch {
          // Keep the historical token authoritative. A partial Client must not be hydrated,
          // and a subsequent authoritative update or sign-out can replace the damaged record.
          return Read(stored: stored, write: nil, needsRecovery: true, unreadable: true)
        }
        if case .finished = write { return Read(stored: stored, write: nil, needsRecovery: false) }
        return Read(stored: stored, write: write, needsRecovery: true)
      }
      revision = observed
    }
    throw LegacyIdentityStorageError.writeInProgress
  }

  static func legacyItems(in keychain: any KeychainStorage) throws -> Self {
    try Self(token: keychain.data(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue),
             client: keychain.data(forKey: ClerkKeychainKey.cachedClient.rawValue),
             serverDate: keychain.data(forKey: ClerkKeychainKey.cachedClientServerDate.rawValue))
  }

  static func tokenData(in keychain: any KeychainStorage) throws -> Data? {
    try keychain.data(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue)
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

  /// Older clients decode the historical Client object and ignore this extra JSON field.
  private static let cacheTokenKey = "_clerk_cache_token_sha256"

  private var tokenDigest: String {
    token.map { Data(SHA256.hash(data: $0)).base64EncodedString() } ?? ""
  }

  private func withVerifiedClient() -> Self {
    guard let client, let json = try? JSONSerialization.jsonObject(with: client) as? [String: Any],
          let expected = json[Self.cacheTokenKey] else { return self }
    guard expected as? String == tokenDigest else {
      return Self(token: token, client: nil, serverDate: nil)
    }
    return self
  }

  mutating func bindClientToToken() throws {
    guard let client else { return }
    guard var object = try JSONSerialization.jsonObject(with: client) as? [String: Any] else {
      throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Expected a cached Client object."))
    }
    object[Self.cacheTokenKey] = tokenDigest
    self.client = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  }

  private static func sameClient(_ lhs: Data?, _ rhs: Data?) -> Bool {
    if lhs == rhs { return true }
    guard let lhs, let rhs, let left = try? sortedJSONData(lhs), let right = try? sortedJSONData(rhs) else { return false }
    return left == right
  }

  private static func sortedJSONData(_ data: Data) throws -> Data {
    guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
    object.removeValue(forKey: cacheTokenKey)
    return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
  }

  func changesMultipleItems(from previous: Self) -> Bool {
    if token != previous.token { return client != previous.client || serverDate != previous.serverDate }
    return client != previous.client && serverDate != previous.serverDate
  }

  func writeLegacyItems(in keychain: any KeychainStorage, replacing previous: Self) throws {
    try write(serverDate, replacing: previous.serverDate, key: .cachedClientServerDate, in: keychain)
    try write(client, replacing: previous.client, key: .cachedClient, in: keychain)
    // The token is the commit point for rotations and clears. Never publish it ahead of the client.
    try write(token, replacing: previous.token, key: .clerkDeviceToken, in: keychain)
  }

  func restoreInterruptedWrite(in keychain: any KeychainStorage, replacing stored: Self) throws {
    // A failed write has not changed the token. Undo the earlier steps in reverse order.
    try write(client, replacing: stored.client, key: .cachedClient, in: keychain)
    try write(serverDate, replacing: stored.serverDate, key: .cachedClientServerDate, in: keychain)
  }

  private func write(_ data: Data?, replacing previous: Data?, key: ClerkKeychainKey, in keychain: any KeychainStorage) throws {
    guard data != previous else { return }
    if let data {
      try keychain.set(data, forKey: key.rawValue)
    } else {
      try keychain.deleteItem(forKey: key.rawValue)
    }
  }
}

actor LegacyIdentityStorage {
  static let shared = LegacyIdentityStorage()

  enum TokenRequirement {
    case any
    case matching(String?)
  }

  func tokenData(in keychain: any KeychainStorage) throws -> Data? {
    try LegacyIdentityItems.tokenData(in: keychain)
  }

  func token(in keychain: any KeychainStorage) throws -> String? {
    try LegacyIdentityItems.token(in: keychain)
  }

  func persist(
    _ identity: ClerkIdentitySnapshot, updateClient: Bool, in keychain: any KeychainStorage,
    tokenRequirement: TokenRequirement = .any
  ) async throws -> Bool {
    try await update(in: keychain) { items in
      let previous = items.token.flatMap { String(data: $0, encoding: .utf8) }.nilIfEmpty
      if case .matching(let expected) = tokenRequirement, previous != expected.nilIfEmpty {
        throw LegacyIdentityStorageError.requestIdentityChanged
      }
      let changed = previous != identity.deviceToken.nilIfEmpty
      items.token = identity.deviceToken.map { Data($0.utf8) }
      if changed || updateClient {
        try items.setClient(identity.client)
        items.setDate(identity.serverDate)
      }
      return changed
    }
  }

  func cacheClient(_ client: Client?, serverDate: Date?, in keychain: any KeychainStorage) async throws {
    try await update(in: keychain) { items in
      try items.setClient(client)
      items.setDate(serverDate)
    }
  }

  private func update<T>(in keychain: any KeychainStorage, _ change: (inout LegacyIdentityItems) throws -> T) async throws -> T {
    let observed = try await withAvailableLegacyIdentity { try LegacyIdentityItems.read(in: keychain) }
    let previous = observed.identity
    var proposed = previous
    let result = try change(&proposed)
    let unchanged = proposed == previous
    let requiresRepair = observed.unreadable || (observed.needsRecovery && observed.stored != previous)
    if unchanged, !requiresRepair { return result }
    guard keychain.coordinatesLegacyIdentity else {
      // Keychain Sharing alone provides no common file to lock. Bind each newly written Client
      // to its intended token so readers can omit a partial cache and refresh it normally.
      if proposed.token != previous.token || proposed.client != previous.client {
        try proposed.bindClientToToken()
      }
      try proposed.writeLegacyItems(in: keychain, replacing: observed.stored)
      return result
    }
    return try await withAvailableLegacyIdentity {
      do {
        return try keychain.withLegacyIdentityWrite {
          try updateExclusively(in: keychain, expectedToken: previous.token, change)
        }
      } catch LegacyIdentityStorageError.writeInProgress where unchanged {
        // The other writer is responsible for completing this unchanged transition.
        return result
      }
    }
  }

  private func updateExclusively<T>(
    in keychain: any KeychainStorage, expectedToken: Data?, _ change: (inout LegacyIdentityItems) throws -> T
  ) throws -> T {
    let read = try LegacyIdentityItems.read(in: keychain)
    let previous = read.identity
    guard previous.token == expectedToken else { throw LegacyIdentityStorageError.requestIdentityChanged }
    if previous != read.stored { try previous.restoreInterruptedWrite(in: keychain, replacing: read.stored) }
    if read.needsRecovery {
      try LegacyIdentityItems.Write.finished(UUID()).save(in: keychain)
    }
    var next = previous
    let result = try change(&next)
    guard next != previous else { return result }
    if next.token != previous.token, next.client != nil {
      try next.bindClientToToken()
    }
    let pending: LegacyIdentityItems.Write? = next.changesMultipleItems(from: previous)
      ? .pending(previous: .init(previous), intended: .init(next)) : nil
    try pending?.save(in: keychain)
    do {
      try next.writeLegacyItems(in: keychain, replacing: previous)
    } catch {
      guard let pending else { throw error }
      do {
        let stored = try LegacyIdentityItems.legacyItems(in: keychain)
        if stored != previous, pending.identity(for: stored) == previous {
          try previous.restoreInterruptedWrite(in: keychain, replacing: stored)
        }
        try LegacyIdentityItems.Write.finished(UUID()).save(in: keychain)
      } catch { ClerkLogger.logError(error, message: "Failed to finish recovery of a legacy identity write") }
      throw error
    }
    // The historical items already contain the complete change. Only discard recovery data here.
    do {
      try LegacyIdentityItems.Write.finished(UUID()).save(in: keychain)
    } catch {
      ClerkLogger.logError(error, message: "Failed to discard completed legacy identity recovery data")
    }
    return result
  }
}
