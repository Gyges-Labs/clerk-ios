import Foundation

/// Coordinates temporary ownership of configure-time client loading by
/// tokenless authentication requests.
@MainActor
final class StartupClientRefreshTakeover {
  private struct Checkpoint: Equatable {
    let clientResponseGeneration: ClientResponseGeneration
    let deviceToken: String?
    let client: Client?
    let serverDate: Date?
  }

  private struct ActiveTakeover {
    let checkpoint: Checkpoint
    var requestIDs: Set<UUID>
  }

  private weak var clerk: Clerk?
  private var activeTakeover: ActiveTakeover?

  init(clerk: Clerk) {
    self.clerk = clerk
  }

  func beginIfNeeded(id: UUID?, deviceToken: String?) {
    guard deviceToken == nil,
          let id,
          let clerk
    else {
      return
    }

    if var activeTakeover {
      activeTakeover.requestIDs.insert(id)
      self.activeTakeover = activeTakeover
      return
    }

    guard clerk.cancelStartupClientRefreshTask() else { return }
    clerk.identityController.fenceClientResponses()
    activeTakeover = ActiveTakeover(
      checkpoint: checkpoint(deviceToken: deviceToken, clerk: clerk),
      requestIDs: [id]
    )
  }

  func finish(id: UUID) async {
    guard let clerk,
          activeTakeover?.requestIDs.contains(id) == true
    else {
      return
    }

    if let coordinator = clerk.sharedSessionSyncCoordinator {
      let task = coordinator.enqueueSerializedLocalIdentityOperation { [weak self] in
        guard let self else { throw CancellationError() }
        finishSerialized(id: id, deviceToken: coordinator.currentDeviceToken)
      }
      await finish(task: task, id: id)
    } else {
      let task = clerk.identityController.enqueueLocalOperation { [weak self] revision in
        guard let self else { throw CancellationError() }
        let token = await clerk.identityController.currentLocalRequestToken(in: clerk)
        guard revision > clerk.identityController.invalidatedThroughRevision else { throw CancellationError() }
        finishSerialized(id: id, deviceToken: token)
      }
      await finish(task: task, id: id)
    }
  }

  func cancel() {
    activeTakeover = nil
  }

  private func finish(task: Task<Void, Error>, id: UUID) async {
    do {
      try await task.value
    } catch {
      guard activeTakeover?.requestIDs.contains(id) == true else { return }
      ClerkLogger.logError(
        error,
        message: "Failed to serialize startup client refresh takeover completion"
      )
      guard let clerk else { return }
      let token: String? = if let coordinator = clerk.sharedSessionSyncCoordinator {
        coordinator.currentDeviceToken
      } else {
        await clerk.identityController.currentLocalRequestToken(in: clerk)
      }
      finishSerialized(id: id, deviceToken: token)
    }
  }

  private func finishSerialized(id: UUID, deviceToken: String?) {
    guard let clerk,
          var activeTakeover,
          activeTakeover.requestIDs.remove(id) != nil
    else {
      return
    }

    guard activeTakeover.requestIDs.isEmpty else {
      self.activeTakeover = activeTakeover
      return
    }

    self.activeTakeover = nil
    guard checkpoint(
      deviceToken: deviceToken,
      clerk: clerk
    ) == activeTakeover.checkpoint else {
      return
    }
    clerk.startStartupClientRefreshIfNeeded()
  }

  private func checkpoint(deviceToken: String?, clerk: Clerk) -> Checkpoint {
    Checkpoint(
      clientResponseGeneration: clerk.clientResponseGeneration,
      deviceToken: deviceToken.nilIfEmpty,
      client: clerk.client,
      serverDate: clerk.lastClientServerFetchDate
    )
  }
}

extension ClerkIdentityController {
  func captureRequestIdentity(
    startupClientRefreshTakeoverID: UUID? = nil
  ) async throws -> ClerkIdentityRequestSnapshot {
    guard let clerk else { throw CancellationError() }
    let authFlowRegistrationId = AuthFlowRequestScope.ownerId
    if let coordinator = clerk.sharedSessionSyncCoordinator {
      try await coordinator.waitForInitialReconciliation()
      await waitForPendingLocalOperations()
      return try await coordinator.captureRequestIdentity(
        startupClientRefreshTakeoverID: startupClientRefreshTakeoverID,
        authFlowRegistrationId: authFlowRegistrationId
      )
    }

    let task = enqueueLocalOperation { [weak self] revision in
      guard let self else { throw CancellationError() }
      let token = await currentLocalRequestToken(in: clerk)
      guard revision > invalidatedThroughRevision else { throw CancellationError() }
      return try captureSerializedRequestIdentity(
        baseGeneration: 0,
        deviceToken: token,
        startupClientRefreshTakeoverID: startupClientRefreshTakeoverID,
        authFlowRegistrationId: authFlowRegistrationId
      )
    }
    return try await task.value
  }

  func captureSerializedRequestIdentity(
    baseGeneration: UInt64,
    deviceToken: String?,
    startupClientRefreshTakeoverID: UUID?,
    authFlowRegistrationId: UUID?
  ) throws -> ClerkIdentityRequestSnapshot {
    guard let clerk else { throw CancellationError() }
    let deviceToken = deviceToken.nilIfEmpty
    clerk.startupClientRefreshTakeover.beginIfNeeded(
      id: startupClientRefreshTakeoverID,
      deviceToken: deviceToken
    )
    return ClerkIdentityRequestSnapshot(
      baseGeneration: baseGeneration,
      deviceToken: deviceToken,
      clientID: clerk.authoritativeClient?.id,
      clientResponseGeneration: clientResponseGeneration,
      authFlowRegistrationId: authFlowRegistrationId
    )
  }
}
