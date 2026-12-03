//
//  ClerkIdentityControllerTests.swift
//  Clerk
//

@testable import ClerkKit
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct ClerkIdentityControllerTests {
  private enum StageFailure: Error {
    case expected
  }

  @Test
  func externalTransitionUsesAtomicPersistenceBeforeApplyingMemory() async throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    let store = SharedSessionLocalIdentityStore(keychain: keychain)
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain,
      atomicIdentityStore: store
    )
    let identity = ClerkIdentitySnapshot(
      state: .present,
      deviceToken: "atomic-token",
      client: .mock,
      serverDate: Date(timeIntervalSince1970: 100)
    )
    var persistedIdentityObservedAfterApply: ClerkIdentitySnapshot?

    let task = try #require(try clerk.identityController.submitExternalTransition {
      ClerkIdentityController.ExternalTransition(
        identity: identity,
        didApply: {
          persistedIdentityObservedAfterApply = try? store.load()
        }
      )
    })
    try await task.value

    let persistedIdentity = try #require(try store.load())
    #expect(persistedIdentityObservedAfterApply == persistedIdentity)
    #expect(persistedIdentity.deviceToken == identity.deviceToken)
    #expect(persistedIdentity.client?.id == identity.client?.id)
    #expect(persistedIdentity.serverDate == identity.serverDate)
    #expect(clerk.identityController.currentDeviceToken == identity.deviceToken)
    #expect(clerk.client == identity.client)
    #expect(clerk.lastClientServerFetchDate == identity.serverDate)
  }

  @Test
  func externalTransitionUsesLegacyPersistenceThroughSameBoundary() async throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain
    )
    let identity = ClerkIdentitySnapshot(
      state: .present,
      deviceToken: "legacy-token",
      client: .mock,
      serverDate: Date(timeIntervalSince1970: 200)
    )
    var didApply = false

    let task = try clerk.identityController.submitExternalTransition {
      ClerkIdentityController.ExternalTransition(
        identity: identity,
        didApply: { didApply = true }
      )
    }

    try await #require(task).value
    #expect(didApply)
    #expect(try keychain.string(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue) == "legacy-token")
    #expect(clerk.client == identity.client)
    #expect(clerk.lastClientServerFetchDate == identity.serverDate)
  }

  @Test
  func failedExternalTransitionStageCannotExposeIdentity() async throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    let store = SharedSessionLocalIdentityStore(keychain: keychain)
    let previous = ClerkIdentitySnapshot(
      state: .cleared,
      deviceToken: "previous-token",
      client: nil,
      serverDate: nil
    )
    try store.save(previous)
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain,
      atomicIdentityStore: store
    )
    clerk.hydrateIdentityIfNeeded(previous)
    let replacement = ClerkIdentitySnapshot(
      state: .present,
      deviceToken: "replacement-token",
      client: .mock,
      serverDate: Date(timeIntervalSince1970: 300)
    )

    let task = try #require(try clerk.identityController.submitExternalTransition {
      ClerkIdentityController.ExternalTransition(
        identity: replacement,
        stage: { throw StageFailure.expected }
      )
    })

    await #expect(throws: StageFailure.expected) {
      try await task.value
    }
    #expect(try store.load() == previous)
    #expect(clerk.identityController.currentDeviceToken == previous.deviceToken)
    #expect(clerk.client == nil)
  }

  @Test
  func rejectedAtomicExternalTransitionRollsBackStagedState() async throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    let store = SharedSessionLocalIdentityStore(keychain: keychain)
    try store.invalidateOperations(through: UInt64.max)
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain,
      atomicIdentityStore: store
    )
    let identity = ClerkIdentitySnapshot(
      state: .present,
      deviceToken: "rejected-token",
      client: .mock,
      serverDate: Date(timeIntervalSince1970: 350)
    )
    var didStage = false
    var didApply = false
    var didNotApply = false

    let task = try #require(try clerk.identityController.submitExternalTransition {
      ClerkIdentityController.ExternalTransition(
        identity: identity,
        stage: { didStage = true },
        didApply: { didApply = true },
        didNotApply: { didNotApply = true }
      )
    })
    try await task.value

    #expect(didStage)
    #expect(!didApply)
    #expect(didNotApply)
    #expect(try store.load() == nil)
    #expect(clerk.identityController.currentDeviceToken == nil)
    #expect(clerk.client == nil)
  }

  @Test
  func legacyMemoryResponsePathCannotBypassAtomicPersistence() throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    let store = SharedSessionLocalIdentityStore(keychain: keychain)
    let accepted = ClerkIdentitySnapshot(
      state: .present,
      deviceToken: "accepted-token",
      client: .mock,
      serverDate: Date(timeIntervalSince1970: 400)
    )
    try store.save(accepted)
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain,
      atomicIdentityStore: store
    )
    clerk.hydrateIdentityIfNeeded(accepted)
    var replacement = Client.mock
    replacement.id = "replacement-client"

    clerk.identityController.applyLegacyResponseClient(
      replacement,
      responseSequence: 1,
      serverDate: Date(timeIntervalSince1970: 500)
    )

    #expect(clerk.client?.id == accepted.client?.id)
    #expect(clerk.lastClientServerFetchDate == accepted.serverDate)
    #expect(try store.load()?.client?.id == accepted.client?.id)
  }

  @Test
  func atomicResponseRetainsOwnedCompletionAcrossOrdinaryRefreshUntilActivation() async throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    let store = SharedSessionLocalIdentityStore(keychain: keychain)
    var sessionA = try #require(Client.mock.currentSession)
    sessionA.id = "session-a"
    var sessionB = sessionA
    sessionB.id = "session-b"
    var initialClient = Client.mock
    initialClient.sessions = [sessionB]
    initialClient.lastActiveSessionId = sessionB.id
    let initialIdentity = ClerkIdentitySnapshot(
      state: .present,
      deviceToken: "token",
      client: initialClient,
      serverDate: Date(timeIntervalSince1970: 50)
    )
    try store.save(initialIdentity)
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain,
      atomicIdentityStore: store
    )
    clerk.hydrateIdentityIfNeeded(initialIdentity)
    let registration = try #require(clerk.registerAuthFlow(role: .dismissible))

    var client = Client.mock
    client.sessions = [sessionB, sessionA]
    client.lastActiveSessionId = sessionB.id
    var signIn = SignIn.mock
    signIn.status = .complete
    signIn.createdSessionId = sessionA.id

    try await clerk.identityController.applyNetworkResponse(
      ClientSyncResponseContext(
        update: .client(client),
        deviceTokenUpdate: .absent,
        requestDeviceToken: "token",
        baseGeneration: nil,
        serverDate: Date(timeIntervalSince1970: 100),
        isCanonicalClientRequest: false,
        clientResponseGeneration: clerk.clientResponseGeneration,
        responseSequence: 1,
        completedAuthFlow: .signIn(signIn),
        authFlowRegistrationId: registration.id
      )
    )

    let initialSnapshot = try #require(clerk.authFlowSnapshot(for: registration))
    guard case .awaiting(
      let work,
      let completion
    ) = initialSnapshot.phase else {
      Issue.record("Expected the accepted atomic response to create awaiting work.")
      return
    }
    #expect(work.sessionId == sessionA.id)
    #expect(completion?.flowId == signIn.id)

    try await clerk.identityController.applyNetworkResponse(
      ClientSyncResponseContext(
        update: .client(client),
        deviceTokenUpdate: .absent,
        requestDeviceToken: "token",
        baseGeneration: nil,
        serverDate: Date(timeIntervalSince1970: 200),
        isCanonicalClientRequest: false,
        clientResponseGeneration: clerk.clientResponseGeneration,
        responseSequence: 2
      )
    )

    #expect(clerk.session?.id == sessionB.id)
    let refreshedSnapshot = try #require(clerk.authFlowSnapshot(for: registration))
    guard case .awaiting(
      let refreshedWork,
      let refreshedCompletion
    ) = refreshedSnapshot.phase else {
      Issue.record("Expected an ordinary refresh to retain awaiting work.")
      return
    }
    #expect(refreshedWork == work)
    #expect(refreshedWork.sessionId == sessionA.id)
    #expect(refreshedCompletion?.flowId == signIn.id)
    #expect(clerk.isAuthFlowComplete)

    var activatedClient = client
    activatedClient.lastActiveSessionId = sessionA.id
    try await clerk.identityController.applyNetworkResponse(
      ClientSyncResponseContext(
        update: .client(activatedClient),
        deviceTokenUpdate: .absent,
        requestDeviceToken: "token",
        baseGeneration: nil,
        serverDate: Date(timeIntervalSince1970: 300),
        isCanonicalClientRequest: false,
        clientResponseGeneration: clerk.clientResponseGeneration,
        responseSequence: 3
      )
    )

    #expect(clerk.session?.id == sessionA.id)
    let activatedSnapshot = try #require(clerk.authFlowSnapshot(for: registration))
    guard case .awaiting(
      let activatedWork,
      let activatedCompletion
    ) = activatedSnapshot.phase else {
      Issue.record("Expected activation to preserve the owned work.")
      return
    }
    #expect(activatedWork == work)
    #expect(activatedWork.sessionId == sessionA.id)
    #expect(activatedCompletion?.flowId == signIn.id)
    #expect(clerk.isAuthFlowComplete)
    withExtendedLifetime(registration) {}
  }

  @Test
  func atomicTokenOnlyResponseResolvesIdentityWhenItsSerializedTurnBegins() async throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    let store = SharedSessionLocalIdentityStore(keychain: keychain)
    var initialClient = Client.mock
    initialClient.id = "initial"
    let initialIdentity = ClerkIdentitySnapshot(
      state: .present,
      deviceToken: "token",
      client: initialClient,
      serverDate: Date(timeIntervalSince1970: 50)
    )
    try store.save(initialIdentity)
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain,
      atomicIdentityStore: store
    )
    let localIdentityIO = try #require(clerk.dependencies.atomicIdentityIO)
    clerk.hydrateIdentityIfNeeded(initialIdentity)
    var newClient = Client.mock
    newClient.id = "new-client"
    let gate = LocalIdentityOperationGate()

    let clientPersistence = clerk.identityController.enqueueLocalOperation { operationRevision in
      await gate.suspend()
      return try await clerk.identityController.persistAndApplyAtomicIdentity(
        ClerkIdentitySnapshot(
          state: .present,
          deviceToken: "token",
          client: newClient,
          serverDate: Date(timeIntervalSince1970: 100)
        ),
        through: localIdentityIO,
        operationRevision: operationRevision,
        fenceAllClientResponses: false
      )
    }
    try await waitUntil { gate.isSuspended }

    let expectedQueuedRevision = clerk.identityController.localOperationRevision + 1
    let tokenOnlyResponse = Task { @MainActor in
      try await clerk.identityController.applyNetworkResponse(
        ClientSyncResponseContext(
          update: .absent,
          deviceTokenUpdate: .set("rotated-token"),
          requestDeviceToken: "token",
          baseGeneration: 0,
          serverDate: Date(timeIntervalSince1970: 200),
          isCanonicalClientRequest: false,
          clientResponseGeneration: clerk.clientResponseGeneration,
          responseSequence: 2
        )
      )
    }
    try await waitUntil {
      clerk.identityController.localOperationRevision >= expectedQueuedRevision
    }

    gate.resume()
    _ = try await clientPersistence.value
    try await tokenOnlyResponse.value

    let persisted = try #require(try store.load())
    #expect(persisted.deviceToken == "rotated-token")
    #expect(persisted.client?.id == "new-client")
    #expect(try store.loadRecord()?.requiresSharedSessionPublication == false)
    #expect(clerk.client?.id == "new-client")
  }

  @Test
  func atomicResponseRetryAfterPersistenceFailureKeepsResponseSequenceUsable() async throws {
    let clerk = Clerk()
    var oldClient = Client.mock
    oldClient.id = "old-client"
    let previous = ClerkIdentitySnapshot(
      state: .present,
      deviceToken: "token",
      client: oldClient,
      serverDate: Date(timeIntervalSince1970: 50)
    )
    let store = ControllerFailingOnceIdentityStore(identity: previous)
    let keychain = InMemoryKeychain()
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain,
      atomicIdentityStore: store
    )
    clerk.hydrateIdentityIfNeeded(previous)
    store.failNextSave()
    let context = ClientSyncResponseContext(
      update: .client(makeClient(id: "new-client")),
      deviceTokenUpdate: .set("token"),
      requestDeviceToken: "token",
      baseGeneration: 0,
      serverDate: Date(timeIntervalSince1970: 100),
      isCanonicalClientRequest: true,
      clientResponseGeneration: clerk.clientResponseGeneration,
      responseSequence: 1
    )

    await #expect(throws: ControllerFailingOnceIdentityStore.Failure.self) {
      try await clerk.identityController.applyNetworkResponse(context)
    }
    #expect(clerk.client?.id == "old-client")

    try await clerk.identityController.applyNetworkResponse(context)

    #expect(clerk.client?.id == "new-client")
    #expect(try store.load()?.client?.id == "new-client")
  }

  @Test
  func canonicalLegacyClientWithoutAClerkTokenIsRejected() async throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain
    )

    await #expect(throws: ClientSyncResponseError.missingDeviceTokenForCanonicalClient) {
      try await clerk.identityController.applyNetworkResponse(
        ClientSyncResponseContext(
          update: .client(.mock),
          deviceTokenUpdate: .absent,
          requestDeviceToken: nil,
          baseGeneration: 0,
          serverDate: nil,
          isCanonicalClientRequest: true,
          clientResponseGeneration: clerk.clientResponseGeneration,
          responseSequence: 1
        )
      )
    }

    #expect(clerk.client == nil)
    #expect(try keychain.string(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue) == nil)
  }

  @Test
  func identicalLegacyResponsesDoNotWriteKeychainAgain() async throws {
    let keychain = ObservedLegacyKeychain()
    let clerk = makeLegacyClerk(keychain: keychain)
    clerk.internalStateChanges.addObserver(WatchConnectivityCoordinator(sync: RecordingWatchTransport()))
    let date = Date(timeIntervalSince1970: 100)
    let client = makeClient(id: "same-client")

    try await applyLegacyResponse(.client(client), token: .set("token"), to: clerk, date: date, sequence: 1)
    let initialWrites = keychain.mutations
    #expect(!initialWrites.isEmpty)

    try await applyLegacyResponse(.client(client), token: .set("token"), to: clerk, date: date, sequence: 2)

    #expect(keychain.mutations == initialWrites)
  }

  @Test
  func existingUnorderedClientCacheIsPreservedOnAnIdenticalResponse() async throws {
    let keychain = ObservedLegacyKeychain()
    let clerk = makeLegacyClerk(keychain: keychain)
    let client = makeClient(id: "same-client")
    let date = Date(timeIntervalSince1970: 100)
    try await applyLegacyResponse(.client(client), token: .set("token"), to: clerk, date: date, sequence: 1)
    let oldFormat = try JSONSerialization.jsonObject(with: JSONEncoder.clerkEncoder.encode(client))
    let bytes = try JSONSerialization.data(withJSONObject: oldFormat, options: [.prettyPrinted])
    try keychain.set(bytes, forKey: ClerkKeychainKey.cachedClient.rawValue)
    let initialWrites = keychain.mutations

    try await applyLegacyResponse(.client(client), token: .set("token"), to: clerk, date: date, sequence: 2)

    #expect(keychain.mutations == initialWrites)
    #expect(try keychain.data(forKey: ClerkKeychainKey.cachedClient.rawValue) == bytes)
  }

  @Test
  func slowLegacyWriteDoesNotBlockMainActorAndLaterIdentityWins() async throws {
    let keychain = ObservedLegacyKeychain(delayFirstTokenWrite: true)
    let clerk = makeLegacyClerk(keychain: keychain)
    clerk.internalStateChanges.addObserver(WatchConnectivityCoordinator(sync: RecordingWatchTransport()))
    let date = Date(timeIntervalSince1970: 100)

    async let initial: Void = applyLegacyResponse(
      .client(makeClient(id: "original")), token: .set("first"), to: clerk, date: date, sequence: 1
    )
    for await _ in keychain.firstDelayedWrite {
      break
    }
    #expect(!keychain.didFinishDelayedWrite)

    try await applyLegacyResponse(
      .client(makeClient(id: "replacement")), token: .set("second"), to: clerk, date: date, sequence: 2
    )
    try await initial
    #expect(clerk.client?.id == "replacement")
    let storedClient: Client? = try keychain.data(forKey: ClerkKeychainKey.cachedClient.rawValue).map {
      try JSONDecoder.clerkDecoder.decode(Client.self, from: $0)
    }
    #expect(storedClient?.id == "replacement")

    try await applyLegacyResponse(.explicitClear, token: .clear, to: clerk, date: date, sequence: 3)
    #expect(clerk.client == nil)
    #expect(try keychain.data(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue) == nil)
    #expect(try keychain.data(forKey: ClerkKeychainKey.cachedClient.rawValue) == nil)
    #expect(keychain.mutations.allSatisfy { !$0.onMainThread })
  }

  @Test
  func outgoingLegacyRequestWaitsForTheCompleteIdentityTransition() async throws {
    let keychain = ObservedLegacyKeychain(delayFirstTokenWrite: true)
    let clerk = makeLegacyClerk(keychain: keychain)
    async let pending: Void = applyLegacyResponse(
      .client(makeClient(id: "new-client")), token: .set("new-token"), to: clerk,
      date: Date(timeIntervalSince1970: 100), sequence: 1
    )
    for await _ in keychain.firstDelayedWrite {
      break
    }
    let request = try await clerk.identityController.captureRequestIdentity()
    #expect(request.deviceToken == "new-token")
    #expect(request.clientID == "new-client")
    try await pending
  }

  @Test
  func clearingLegacyStorageDuringWriteCannotRestoreCredentialsOnRelaunch() async throws {
    let keychain = ObservedLegacyKeychain(delayFirstTokenWrite: true)
    let clerk = makeLegacyClerk(keychain: keychain)
    async let pending: Void = applyLegacyResponse(
      .client(makeClient(id: "previous")), token: .set("old-token"), to: clerk,
      date: Date(timeIntervalSince1970: 100), sequence: 1
    )
    for await _ in keychain.firstDelayedWrite {
      break
    }
    #expect(!keychain.didFinishDelayedWrite)
    try await clerk.clearAllKeychainItemsAndWait()
    try await pending
    let relaunched = makeLegacyClerk(keychain: keychain)
    relaunched.cacheManager?.loadCachedIdentity()
    #expect(relaunched.identityController.currentDeviceToken == nil)
    #expect(relaunched.client == nil)
  }

  @Test
  func foregroundWatchSyncAndRelaunchCannotPairANewTokenWithThePreviousClient() async throws {
    let storage = ObservedLegacyKeychain(pauseAfterStoringToken: "second")
    let clerk = makeLegacyClerk(keychain: storage)
    let date = Date(timeIntervalSince1970: 100)
    try await applyLegacyResponse(.client(makeClient(id: "first-client")), token: .set("first"), to: clerk, date: date, sequence: 1)
    let transport = RecordingWatchTransport()
    let coordinator = WatchConnectivityCoordinator(sync: transport)
    async let rotation: Void = applyLegacyResponse(
      .client(makeClient(id: "second-client")), token: .set("second"), to: clerk, date: date, sequence: 2
    )
    for await _ in storage.firstDelayedWrite {
      break
    }
    defer { storage.resumeWrite() }
    try coordinator.handle(.applicationDidEnterForeground, from: clerk)
    let relaunched = makeLegacyClerk(keychain: storage)
    relaunched.cacheManager?.loadCachedIdentity()
    let restoredToken = relaunched.identityController.currentDeviceToken
    #expect((restoredToken == "first" && relaunched.client?.id == "first-client") ||
      (restoredToken == "second" && relaunched.client?.id == "second-client"))
    storage.resumeWrite()
    try await rotation
    await clerk.identityController.waitForPendingLocalOperations()
    #expect(!transport.payloads.isEmpty)
    #expect(transport.payloads.allSatisfy { payload in
      (payload.deviceToken == "first" && payload.client?.id == "first-client")
        || (payload.deviceToken == "second" && payload.client?.id == "second-client")
    })
  }

  @Test
  func interruptedLegacyRotationPreservesTheCompletePreviousIdentityOnRelaunch() async throws {
    for failingKey in [ClerkKeychainKey.clerkDeviceToken, .cachedClientServerDate, .cachedClient, .legacyIdentity] {
      let storage = ObservedLegacyKeychain()
      let clerk = makeLegacyClerk(keychain: storage)
      let originalDate = Date(timeIntervalSince1970: 100)
      try await applyLegacyResponse(.client(makeClient(id: "first-client")), token: .set("first"),
                                    to: clerk, date: originalDate, sequence: 1)
      storage.failNextMutation(of: failingKey)
      await #expect(throws: ObservedLegacyKeychain.Failure.self) {
        try await applyLegacyResponse(.client(makeClient(id: "second-client")), token: .set("second"),
                                      to: clerk, date: Date(timeIntervalSince1970: 200), sequence: 2)
      }
      let relaunched = makeLegacyClerk(keychain: storage)
      relaunched.cacheManager?.loadCachedIdentity()
      #expect(relaunched.client?.id == "first-client")
      #expect(relaunched.identityController.currentDeviceToken == "first")
      #expect(relaunched.lastClientServerFetchDate == originalDate)
      #expect(clerk.client?.id == "first-client")
      let replacementDate = Date(timeIntervalSince1970: 200)
      try await applyLegacyResponse(.client(makeClient(id: "second-client")), token: .set("second"),
                                    to: clerk, date: replacementDate, sequence: 3)
      let replacement = makeLegacyClerk(keychain: storage)
      replacement.cacheManager?.loadCachedIdentity()
      #expect(replacement.client?.id == "second-client")
      #expect(replacement.identityController.currentDeviceToken == "second")
      #expect(replacement.lastClientServerFetchDate == replacementDate)
    }
  }

  @Test
  func keychainOnlyStorageDoesNotCreateOrRepairASharedRecoveryRecord() async throws {
    let keychain = ObservedLegacyKeychain(coordinatesLegacyIdentity: false)
    let clerk = makeLegacyClerk(keychain: keychain)
    let first = makeClient(id: "original")
    let date = Date(timeIntervalSince1970: 100)
    try await applyLegacyResponse(.client(first), token: .set("token"), to: clerk, date: date, sequence: 1)
    let writes = keychain.mutations
    try await applyLegacyResponse(.client(first), token: .set("token"), to: clerk, date: date, sequence: 2)
    #expect(keychain.mutations == writes)
    #expect(try keychain.data(forKey: ClerkKeychainKey.legacyIdentity.rawValue) == nil)

    let external = try JSONEncoder.clerkEncoder.encode(makeClient(id: "external"))
    try keychain.set(external, forKey: ClerkKeychainKey.cachedClient.rawValue)
    let reader = makeLegacyClerk(keychain: keychain)
    reader.cacheManager?.loadCachedIdentity()
    #expect(reader.client?.id == "external")
    try await applyLegacyResponse(.explicitClear, token: .clear, to: reader, date: date, sequence: 3)
    #expect(try keychain.data(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue) == nil)
    #expect(try keychain.data(forKey: ClerkKeychainKey.cachedClient.rawValue) == nil)
  }

  @Test
  func keychainOnlyRotationFailureDoesNotHydrateTheNextClientWithTheOldToken() async throws {
    let keychain = ObservedLegacyKeychain(coordinatesLegacyIdentity: false)
    let writer = makeLegacyClerk(keychain: keychain)
    let date = Date(timeIntervalSince1970: 100)
    try await applyLegacyResponse(.client(makeClient(id: "first")), token: .set("one"),
                                  to: writer, date: date, sequence: 1)
    keychain.failNextMutation(of: .clerkDeviceToken)
    await #expect(throws: ObservedLegacyKeychain.Failure.self) {
      try await applyLegacyResponse(.client(makeClient(id: "next")), token: .set("two"),
                                    to: writer, date: date.addingTimeInterval(1), sequence: 2)
    }
    let restored = makeLegacyClerk(keychain: keychain)
    restored.cacheManager?.loadCachedIdentity()
    #expect(restored.identityController.currentDeviceToken == "one")
    #expect(restored.client == nil)
    #expect(restored.lastClientServerFetchDate == nil)
    try await applyLegacyResponse(.client(makeClient(id: "next")), token: .set("two"),
                                  to: restored, date: date.addingTimeInterval(1), sequence: 3)
    let refreshed = makeLegacyClerk(keychain: keychain)
    refreshed.cacheManager?.loadCachedIdentity()
    #expect(refreshed.client?.id == "next")
    #expect(refreshed.identityController.currentDeviceToken == "two")
  }

  @Test
  func reloadingStoredClientDateAndClearDoesNotScheduleAnotherCacheWrite() async throws {
    let keychain = ObservedLegacyKeychain()
    try keychain.set("token", forKey: ClerkKeychainKey.clerkDeviceToken.rawValue)
    try keychain.set(JSONEncoder.clerkEncoder.encode(makeClient(id: "saved")), forKey: ClerkKeychainKey.cachedClient.rawValue)
    try keychain.set("100.0", forKey: ClerkKeychainKey.cachedClientServerDate.rawValue)
    let reader = makeLegacyClerk(keychain: keychain)
    let backgroundReads = keychain.backgroundClientReads
    #expect(await reader.reloadFromSharedStorage())
    #expect(reader.client?.id == "saved")
    await reader.cacheManager?.waitForPendingPersistence()
    try keychain.set("200.0", forKey: ClerkKeychainKey.cachedClientServerDate.rawValue)
    #expect(await reader.reloadFromSharedStorage())
    #expect(reader.lastClientServerFetchDate == Date(timeIntervalSince1970: 200))
    await reader.cacheManager?.waitForPendingPersistence()
    try keychain.deleteItem(forKey: ClerkKeychainKey.cachedClient.rawValue)
    try keychain.set("300.0", forKey: ClerkKeychainKey.cachedClientServerDate.rawValue)
    #expect(await reader.reloadFromSharedStorage())
    #expect(reader.client == nil)
    await reader.cacheManager?.waitForPendingPersistence()
    #expect(keychain.backgroundClientReads == backgroundReads)
  }

  @Test
  func aResponseOnlyUpdatesTheIdentityThatIssuedItsRequest() async throws {
    let storage = ObservedLegacyKeychain()
    let owner = makeLegacyClerk(keychain: storage)
    let date = Date(timeIntervalSince1970: 100)
    try await applyLegacyResponse(.client(makeClient(id: "first")), token: .set("one"),
                                  to: owner, date: date, sequence: 1)
    let request = try await owner.identityController.captureRequestIdentity()
    let peer = makeLegacyClerk(keychain: storage)
    try await applyLegacyResponse(.client(makeClient(id: "second")), token: .set("two"),
                                  to: peer, date: date.addingTimeInterval(1), sequence: 1)
    let writes = storage.mutations
    try await owner.identityController.applyNetworkResponse(ClientSyncResponseContext(
      update: .client(makeClient(id: "first")), deviceTokenUpdate: .absent,
      requestDeviceToken: request.deviceToken, baseGeneration: nil, serverDate: date.addingTimeInterval(2),
      isCanonicalClientRequest: true, clientResponseGeneration: request.clientResponseGeneration, responseSequence: 2
    ))
    #expect(storage.mutations == writes)
    #expect(try LegacyIdentityItems.load(from: storage).decodedClient?.id == "second")
    #expect(try LegacyIdentityItems.token(in: storage) == "two")
  }

  @Test
  func concurrentLegacyCacheFlushLeavesTheActiveWriteIntact() async throws {
    let keychain = ObservedLegacyKeychain(pauseAfterStoringClient: "next")
    let writer = makeLegacyClerk(keychain: keychain)
    let date = Date(timeIntervalSince1970: 100)
    let original = makeClient(id: "original")
    try await applyLegacyResponse(.client(original), token: .set("one"), to: writer, date: date, sequence: 1)
    async let rotation: Void = applyLegacyResponse(.client(makeClient(id: "next")), token: .set("two"),
                                                   to: writer, date: date.addingTimeInterval(1), sequence: 2)
    for await _ in keychain.firstDelayedWrite {
      break
    }
    defer { keychain.resumeWrite() }
    let otherWriter = LegacyIdentityStorage()
    try await otherWriter.cacheClient(original, serverDate: date, in: keychain)
    let release = Task {
      try await Task.sleep(for: .milliseconds(100))
      keychain.resumeWrite()
    }
    await #expect(throws: LegacyIdentityStorageError.requestIdentityChanged) {
      try await otherWriter.cacheClient(original, serverDate: date.addingTimeInterval(2), in: keychain)
    }
    try await release.value
    try await rotation
    let restored = makeLegacyClerk(keychain: keychain)
    restored.cacheManager?.loadCachedIdentity()
    #expect(restored.client?.id == "next")
    #expect(restored.identityController.currentDeviceToken == "two")
  }

  @Test(arguments: [false, true])
  func durableOperationWaitsForConcurrentLegacyWriter(clear: Bool) async throws {
    let storage = ObservedLegacyKeychain()
    let clerk = makeLegacyClerk(keychain: storage)
    let initialDate = Date(timeIntervalSince1970: 100)
    try await applyLegacyResponse(.client(makeClient(id: "initial")), token: .set("first"),
                                  to: clerk, date: initialDate, sequence: 1)
    let (acquired, notify) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    let writer = Task.detached {
      try storage.withLegacyIdentityWrite {
        notify.finish()
        let mainActorRan = release.wait(timeout: .now() + 3) == .success
        return try (mainActorRan, storage.string(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue))
      }
    }
    for await _ in acquired {}
    let releaseOnMain = Task { @MainActor in
      try await Task.sleep(for: .milliseconds(100))
      release.signal()
    }
    defer { release.signal() }
    if clear {
      try await clerk.clearAllKeychainItemsAndWait()
    } else {
      try await applyLegacyResponse(.client(makeClient(id: "changed")), token: .set("second"),
                                    to: clerk, date: initialDate.addingTimeInterval(1), sequence: 2)
    }
    try await releaseOnMain.value
    let (mainActorRan, storedWhileLocked) = try await writer.value
    let storedAfterwards = try storage.string(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue)
    #expect(mainActorRan)
    #expect(storedWhileLocked == "first")
    #expect(storedAfterwards == (clear ? nil : "second"))
  }

  @Test
  func unreadableRecoveryDataDoesNotHydrateAPartialClient() async throws {
    let storage = ObservedLegacyKeychain()
    let clerk = makeLegacyClerk(keychain: storage)
    try await applyLegacyResponse(.client(makeClient(id: "stored")), token: .set("token"),
                                  to: clerk, date: Date(timeIntervalSince1970: 100), sequence: 1)
    try storage.set(Data("{}".utf8), forKey: ClerkKeychainKey.legacyIdentity.rawValue)
    let relaunched = makeLegacyClerk(keychain: storage)
    relaunched.cacheManager?.loadCachedIdentity()
    #expect(relaunched.client == nil)
    #expect(relaunched.identityController.currentDeviceToken == "token")
    try await applyLegacyResponse(.explicitClear, token: .clear, to: relaunched,
                                  date: Date(timeIntervalSince1970: 200), sequence: 2)
    let afterSignOut = makeLegacyClerk(keychain: storage)
    afterSignOut.cacheManager?.loadCachedIdentity()
    #expect(afterSignOut.client == nil)
    #expect(try storage.data(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue) == nil)
    #expect(try storage.data(forKey: ClerkKeychainKey.cachedClient.rawValue) == nil)
  }

  @Test
  func failedSignOutCannotExposePartiallyRestoredCompatibilityItemsOnRelaunch() async throws {
    let storage = ObservedLegacyKeychain()
    let clerk = makeLegacyClerk(keychain: storage)
    let date = Date(timeIntervalSince1970: 100)
    try await applyLegacyResponse(.client(makeClient(id: "existing")), token: .set("token"), to: clerk, date: date, sequence: 1)
    storage.failNextMutations(of: [.clerkDeviceToken, .cachedClient])
    await #expect(throws: ObservedLegacyKeychain.Failure.self) {
      try await applyLegacyResponse(.explicitClear, token: .clear, to: clerk, date: Date(timeIntervalSince1970: 200), sequence: 2)
    }
    let relaunched = makeLegacyClerk(keychain: storage)
    relaunched.cacheManager?.loadCachedIdentity()
    #expect(relaunched.identityController.currentDeviceToken == "token")
    #expect(relaunched.client?.id == "existing")
    #expect(relaunched.lastClientServerFetchDate == date)
    try await applyLegacyResponse(.explicitClear, token: .clear, to: relaunched, date: Date(timeIntervalSince1970: 200), sequence: 3)
    let signedOut = makeLegacyClerk(keychain: storage)
    signedOut.cacheManager?.loadCachedIdentity()
    #expect(signedOut.identityController.currentDeviceToken == nil)
    #expect(signedOut.client == nil)
    #expect(signedOut.lastClientServerFetchDate == Date(timeIntervalSince1970: 200))
  }

  @Test
  func sharedHistoricalStorageRemainsAuthoritativeAcrossVersions() async throws {
    let keychain = ObservedLegacyKeychain()
    let writer = makeLegacyClerk(keychain: keychain)
    let date = Date(timeIntervalSince1970: 100)
    try await applyLegacyResponse(.client(makeClient(id: "original")), token: .set("token"), to: writer, date: date, sequence: 1)
    let changed = try JSONEncoder.sortedClerkEncoder.encode(makeClient(id: "updated"))
    try keychain.set(changed, forKey: ClerkKeychainKey.cachedClient.rawValue)
    let reader = makeLegacyClerk(keychain: keychain)
    reader.cacheManager?.loadCachedIdentity()
    #expect(reader.client?.id == "updated")

    try keychain.set(Data(#"{"identity":{}}"#.utf8), forKey: ClerkKeychainKey.legacyIdentity.rawValue)
    #expect(try LegacyIdentityItems.load(from: keychain).decodedClient?.id == "updated")

    for key in [ClerkKeychainKey.cachedClient, .cachedClientServerDate, .clerkDeviceToken] {
      try keychain.deleteItem(forKey: key.rawValue)
    }
    let signedOut = makeLegacyClerk(keychain: keychain)
    signedOut.cacheManager?.loadCachedIdentity()
    #expect(signedOut.client == nil)
    let request = try await signedOut.identityController.captureRequestIdentity()
    #expect(request.deviceToken == nil)
    #expect(request.clientID == nil)
  }

  @Test
  func failingToRemoveThePreviousClientDoesNotCommitANewIdentity() async throws {
    for nextToken in ["existing", "replacement"] {
      let keychain = ObservedLegacyKeychain()
      let clerk = makeLegacyClerk(keychain: keychain)
      let date = Date(timeIntervalSince1970: 100)
      try await applyLegacyResponse(.client(makeClient(id: "original")), token: .set("existing"), to: clerk, date: date, sequence: 1)
      keychain.rejectClientDeletion()
      await #expect(throws: ObservedLegacyKeychain.Failure.self) {
        try await applyLegacyResponse(.explicitClear, token: .set(nextToken), to: clerk, date: date, sequence: 2)
      }
      #expect(try keychain.string(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue) == "existing")
      #expect(clerk.client?.id == "original")
    }
  }

  private func makeLegacyClerk(keychain: any KeychainStorage) -> Clerk {
    let clerk = Clerk()
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain
    )
    clerk.cacheManager = CacheManager(coordinator: clerk, keychain: keychain)
    return clerk
  }

  private func applyLegacyResponse(
    _ update: ClientResponseUpdate,
    token: ClerkDeviceTokenResponseUpdate,
    to clerk: Clerk,
    date: Date,
    sequence: Int
  ) async throws {
    let request = try await clerk.identityController.captureRequestIdentity()
    try await clerk.identityController.applyNetworkResponse(
      ClientSyncResponseContext(
        update: update,
        deviceTokenUpdate: token,
        requestDeviceToken: request.deviceToken,
        baseGeneration: nil,
        serverDate: date,
        isCanonicalClientRequest: true,
        clientResponseGeneration: nil,
        responseSequence: sequence
      )
    )
  }

  @Test
  func legacyResponseTokenRotationFencesOldTokenResponses() async throws {
    configureClerkForTesting()
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    try keychain.set("old-token", forKey: ClerkKeychainKey.clerkDeviceToken.rawValue)
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain
    )
    let previousGeneration = clerk.clientResponseGeneration

    try await clerk.identityController.applyNetworkResponse(
      ClientSyncResponseContext(
        update: .client(makeClient(id: "new-client")),
        deviceTokenUpdate: .set("new-token"),
        requestDeviceToken: "old-token",
        baseGeneration: 0,
        serverDate: Date(timeIntervalSince1970: 100),
        isCanonicalClientRequest: true,
        clientResponseGeneration: previousGeneration,
        responseSequence: 1
      )
    )

    #expect(clerk.client?.id == "new-client")
    #expect(try keychain.string(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue) == "new-token")
    #expect(clerk.clientResponseGeneration != previousGeneration)

    try await clerk.identityController.applyNetworkResponse(
      ClientSyncResponseContext(
        update: .client(makeClient(id: "old-client")),
        deviceTokenUpdate: .absent,
        requestDeviceToken: "old-token",
        baseGeneration: 0,
        serverDate: Date(timeIntervalSince1970: 200),
        isCanonicalClientRequest: true,
        clientResponseGeneration: previousGeneration,
        responseSequence: 2
      )
    )

    #expect(clerk.client?.id == "new-client")
    #expect(try keychain.string(forKey: ClerkKeychainKey.clerkDeviceToken.rawValue) == "new-token")
  }

  @Test
  func acceptedServerDateIsStableAcrossRelaunchAndForegroundWatchSync() async throws {
    let keychain = ObservedLegacyKeychain()
    let clerk = makeLegacyClerk(keychain: keychain)
    let date = Date(timeIntervalSince1970: 200)
    let transport = RecordingWatchTransport()
    let coordinator = WatchConnectivityCoordinator(sync: transport)
    clerk.internalStateChanges.addObserver(coordinator)
    try await applyLegacyResponse(.client(makeClient(id: "first")), token: .set("token"), to: clerk, date: date, sequence: 1)
    try await applyLegacyResponse(.client(makeClient(id: "second")), token: .set("token"), to: clerk,
                                  date: Date(timeIntervalSince1970: 100), sequence: 2)
    try coordinator.handle(.applicationDidEnterForeground, from: clerk)
    await clerk.identityController.waitForPendingLocalOperations()
    let before = try #require(transport.payloads.last)
    #expect(before.client?.id == "second")
    #expect(before.clientServerFetchDate == date)
    let version = try #require(before.clientUpdate.version)
    #expect(try LegacyIdentityItems.legacyItems(in: keychain).decodedDate == date)

    let relaunched = makeLegacyClerk(keychain: keychain)
    relaunched.cacheManager?.loadCachedIdentity()
    let nextTransport = RecordingWatchTransport()
    let nextCoordinator = WatchConnectivityCoordinator(sync: nextTransport)
    try nextCoordinator.handle(.applicationDidEnterForeground, from: relaunched)
    await relaunched.identityController.waitForPendingLocalOperations()
    let after = try #require(nextTransport.payloads.last)
    #expect(after.client?.id == "second")
    #expect(after.clientServerFetchDate == date)
    #expect(after.clientUpdate.version == version)
  }

  @Test
  func acceptedPhoneIdentityKeepsTheDateBelongingToItsWatchVersion() async throws {
    let keychain = ObservedLegacyKeychain()
    let clerk = makeLegacyClerk(keychain: keychain)
    try await applyLegacyResponse(.client(makeClient(id: "local")), token: .set("token"), to: clerk,
                                  date: Date(timeIntervalSince1970: 200), sequence: 1)
    let date = Date(timeIntervalSince1970: 100)
    let version = WatchSyncVersion(rawValue: 5)
    let payload = WatchSyncPayload(
      deviceTokenUpdate: .tokenSet(token: "phone-token", version: version),
      clientUpdate: .snapshot(client: makeClient(id: "phone"), serverFetchDate: date, version: version),
      environment: nil
    )
    let transport = RecordingWatchTransport()
    let coordinator = WatchConnectivityCoordinator(sync: transport)
    coordinator.apply(payload, from: .phone, to: clerk)
    await coordinator.waitForIdentityPublications()
    #expect(clerk.client?.id == "phone")
    #expect(clerk.lastClientServerFetchDate == date)
    let metadata = try WatchSyncMetadataStore(keychain: keychain).load()
    let fingerprint = try WatchConnectivityCoordinator.authFingerprint(client: clerk.client, serverDate: date)
    #expect(metadata.authFingerprint == fingerprint)
    let relaunched = makeLegacyClerk(keychain: keychain)
    relaunched.cacheManager?.loadCachedIdentity()
    #expect(relaunched.lastClientServerFetchDate == date)
  }

  @Test
  func undatedAcceptedIdentityPreservesServerDateWatermark() async throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain
    )
    try keychain.set("token", forKey: ClerkKeychainKey.clerkDeviceToken.rawValue)
    var currentClient = makeClient(id: "current-client")
    currentClient.updatedAt = Date(timeIntervalSince1970: 100)
    clerk.client = currentClient
    clerk.identityController.lastServerDate = Date(timeIntervalSince1970: 200)
    var undatedClient = makeClient(id: "undated-client")
    undatedClient.updatedAt = Date(timeIntervalSince1970: 300)

    try await clerk.identityController.applyNetworkResponse(
      ClientSyncResponseContext(
        update: .client(undatedClient),
        deviceTokenUpdate: .set("token"),
        requestDeviceToken: "token",
        baseGeneration: nil,
        serverDate: nil,
        isCanonicalClientRequest: true,
        clientResponseGeneration: clerk.clientResponseGeneration,
        responseSequence: 1
      )
    )

    #expect(clerk.client?.id == "undated-client")
    #expect(clerk.lastClientServerFetchDate == Date(timeIntervalSince1970: 200))
    var siblingClient = makeClient(id: "sibling")
    siblingClient.updatedAt = Date(timeIntervalSince1970: 1000)
    try keychain.set(
      JSONEncoder.clerkEncoder.encode(siblingClient),
      forKey: ClerkKeychainKey.cachedClient.rawValue
    )
    try keychain.deleteItem(forKey: ClerkKeychainKey.cachedClientServerDate.rawValue)

    let didChange = await clerk.reloadFromSharedStorage()

    #expect(!didChange)
    #expect(clerk.client?.id == "undated-client")
    #expect(clerk.lastClientServerFetchDate == Date(timeIntervalSince1970: 200))

    // Equal server dates use the newer Client.updatedAt written by a sibling SDK.
    try keychain.set("200.0", forKey: ClerkKeychainKey.cachedClientServerDate.rawValue)
    #expect(await clerk.reloadFromSharedStorage())
    #expect(clerk.client?.id == "sibling")
  }

  @Test
  func manualReloadStillAppliesLegacyClientAndEnvironmentWithoutCoordinator() async throws {
    let clerk = Clerk()
    let keychain = InMemoryKeychain()
    var persistedClient = Client.mock
    persistedClient.id = "persisted-client"
    persistedClient.updatedAt = Date(timeIntervalSince1970: 200)
    try keychain.set(
      JSONEncoder.clerkEncoder.encode(persistedClient),
      forKey: ClerkKeychainKey.cachedClient.rawValue
    )
    try keychain.set(
      "200",
      forKey: ClerkKeychainKey.cachedClientServerDate.rawValue
    )
    try keychain.set(
      JSONEncoder.clerkEncoder.encode(Clerk.Environment.mock),
      forKey: ClerkKeychainKey.cachedEnvironment.rawValue
    )
    clerk.dependencies = MockDependencyContainer(
      apiClient: createMockAPIClient(runtimeScope: clerk.runtimeScope),
      keychain: keychain
    )
    var currentClient = Client.mock
    currentClient.id = "current-client"
    currentClient.updatedAt = Date(timeIntervalSince1970: 100)
    clerk.client = currentClient

    let didChange = await clerk.reloadFromSharedStorage()

    #expect(didChange)
    #expect(clerk.client?.id == "persisted-client")
    #expect(clerk.lastClientServerFetchDate == Date(timeIntervalSince1970: 200))
    #expect(clerk.environment == .mock)
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(1)
    while ContinuousClock.now < deadline {
      if condition() { return }
      await Task.yield()
    }
    throw ClerkClientError(message: "Timed out waiting for suspended identity persistence.")
  }

  private func makeClient(id: String) -> Client {
    var client = Client.mock
    client.id = id
    return client
  }
}

@MainActor
private final class LocalIdentityOperationGate {
  private(set) var isSuspended = false
  private var continuation: CheckedContinuation<Void, Never>?

  func suspend() async {
    isSuspended = true
    await withCheckedContinuation { continuation in
      self.continuation = continuation
    }
    isSuspended = false
  }

  func resume() {
    continuation?.resume()
    continuation = nil
  }
}

private final class ControllerFailingOnceIdentityStore: @unchecked Sendable,
  SharedSessionLocalIdentityStoring
{
  enum Failure: Error {
    case save
  }

  private let lock = NSLock()
  private var record: SharedSessionLocalIdentityRecord?
  private var shouldFailNextSave = false

  init(identity: SharedSessionLocalIdentity) {
    record = SharedSessionLocalIdentityRecord(
      acceptedIdentity: identity,
      pendingPublication: nil
    )
  }

  func failNextSave() {
    lock.withLock { shouldFailNextSave = true }
  }

  func loadRecord() throws -> SharedSessionLocalIdentityRecord? {
    lock.withLock { record }
  }

  func updateRecord(
    _ update: (SharedSessionLocalIdentityRecord?) throws -> SharedSessionLocalIdentityRecord?
  ) throws {
    try lock.withLock {
      let updated = try update(record)
      if shouldFailNextSave {
        shouldFailNextSave = false
        throw Failure.save
      }
      record = updated
    }
  }
}

@MainActor
private final class RecordingWatchTransport: WatchConnectivitySyncing {
  var payloads: [WatchSyncPayload] = []

  func sync(_ payload: WatchSyncPayload) {
    payloads.append(payload)
  }
}

private final class ObservedLegacyKeychain: KeychainStorage, @unchecked Sendable {
  enum Failure: Error { case clientDeletion, write }

  struct Mutation: Equatable {
    let key: String
    let onMainThread: Bool
  }

  private let storage = InMemoryKeychain()
  private let lock = NSLock()
  private let delayFirstTokenWrite: Bool
  private let pauseAfterStoringToken: String?
  private let pauseAfterStoringClient: String?
  let coordinatesLegacyIdentity: Bool
  private let writeReleased = DispatchSemaphore(value: 0)
  private var recordedMutations: [Mutation] = []
  private var recordedBackgroundClientReads = 0

  var backgroundClientReads: Int {
    lock.withLock { recordedBackgroundClientReads }
  }

  private var finishedDelayedWrite = false
  private var rejectsClientDeletion = false
  private var failingMutationKeys: [String] = []
  private let delayedWriteContinuation: AsyncStream<Void>.Continuation
  let firstDelayedWrite: AsyncStream<Void>

  init(delayFirstTokenWrite: Bool = false, pauseAfterStoringToken: String? = nil,
       pauseAfterStoringClient: String? = nil, coordinatesLegacyIdentity: Bool = true)
  {
    self.delayFirstTokenWrite = delayFirstTokenWrite
    self.pauseAfterStoringToken = pauseAfterStoringToken
    self.pauseAfterStoringClient = pauseAfterStoringClient
    self.coordinatesLegacyIdentity = coordinatesLegacyIdentity
    (firstDelayedWrite, delayedWriteContinuation) = AsyncStream.makeStream()
  }

  var mutations: [Mutation] {
    lock.withLock { recordedMutations }
  }

  var didFinishDelayedWrite: Bool {
    lock.withLock { finishedDelayedWrite }
  }

  func set(_ data: Data, forKey key: String) throws {
    try failMutationIfRequested(key)
    let shouldDelay = lock.withLock {
      let shouldDelay = delayFirstTokenWrite && key == ClerkKeychainKey.clerkDeviceToken.rawValue
        && !recordedMutations.contains { $0.key == key }
      recordedMutations.append(Mutation(key: key, onMainThread: Thread.isMainThread))
      return shouldDelay
    }
    if shouldDelay {
      delayedWriteContinuation.yield()
      delayedWriteContinuation.finish()
      Thread.sleep(forTimeInterval: 2.1)
      lock.withLock { finishedDelayedWrite = true }
    }
    try storage.set(data, forKey: key)
    let tokenMatches = pauseAfterStoringToken.map { key == ClerkKeychainKey.clerkDeviceToken.rawValue && data == Data($0.utf8) } == true
    let clientMatches = pauseAfterStoringClient.map { id in
      key == ClerkKeychainKey.cachedClient.rawValue && (try? JSONDecoder.clerkDecoder.decode(Client.self, from: data).id) == id
    } == true
    if tokenMatches || clientMatches {
      delayedWriteContinuation.yield()
      delayedWriteContinuation.finish()
      _ = writeReleased.wait(timeout: .now() + 5)
    }
  }

  func resumeWrite() {
    writeReleased.signal()
  }

  func rejectClientDeletion() {
    lock.withLock { rejectsClientDeletion = true }
  }

  func failNextMutation(of key: ClerkKeychainKey) {
    failNextMutations(of: [key])
  }

  func failNextMutations(of keys: [ClerkKeychainKey]) {
    lock.withLock { failingMutationKeys = keys.map(\.rawValue) }
  }

  private func failMutationIfRequested(_ key: String) throws {
    try lock.withLock {
      if key == failingMutationKeys.first {
        failingMutationKeys.removeFirst()
        throw Failure.write
      }
    }
  }

  func data(forKey key: String) throws -> Data? {
    if key == ClerkKeychainKey.cachedClient.rawValue, !Thread.isMainThread {
      lock.withLock { recordedBackgroundClientReads += 1 }
    }
    return try storage.data(forKey: key)
  }

  func deleteItem(forKey key: String) throws {
    try failMutationIfRequested(key)
    if key == ClerkKeychainKey.cachedClient.rawValue, lock.withLock({ rejectsClientDeletion }) {
      throw Failure.clientDeletion
    }
    lock.withLock { recordedMutations.append(Mutation(key: key, onMainThread: Thread.isMainThread)) }
    try storage.deleteItem(forKey: key)
  }

  func hasItem(forKey key: String) throws -> Bool {
    try storage.hasItem(forKey: key)
  }
}
