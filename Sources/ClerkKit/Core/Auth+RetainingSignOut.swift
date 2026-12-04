//
//  Auth+RetainingSignOut.swift
//  Clerk
//

import Foundation

extension Auth {
  /// Signs out, keeping the device token and the client when the request fails.
  ///
  /// Use it when your app retries a failed sign-out: the device token is the only credential that
  /// can finish the revoke later. It differs from ``signOut(sessionId:)`` in two ways:
  /// - With a `sessionId`, it always sends `POST /v1/client/sessions/{id}/remove`, which removes
  ///   exactly that session, even when it is the only signed-in session or not the current one.
  ///   ``signOut(sessionId:)`` sends the client-wide `DELETE /v1/client/sessions` when the client
  ///   has at most one signed-in session, which also removes a session another flow has just
  ///   created on this client.
  /// - A failed request, cancellation included, only throws. The device token and the client are
  ///   left as they were.
  ///
  /// Without a `sessionId`, it sends `DELETE /v1/client/sessions` and, on success, ends the
  /// signed-in sessions as ``signOut(sessionId:)`` does. The response's client updates
  /// ``Clerk/client`` through the client-sync middleware.
  ///
  /// - Parameter sessionId: The session to remove, or nil to remove every session on this client.
  /// - Throws: The request's error.
  public func signOutRetainingCredentialsOnFailure(sessionId: String? = nil) async throws {
    let identityController = Clerk.shared.identityController
    identityController.adoptStoredDeviceToken()
    if let sessionId {
      _ = try await transport.send(SessionAPI.remove(sessionId: sessionId))
      identityController.invalidateSessionTokens(sessionId: sessionId)
      return
    }

    let signedInSessions = Clerk.shared.client?.signedInSessions ?? []
    _ = try await transport.send(SessionAPI.removeAll())
    identityController.invalidateAllSessionTokens()
    for session in signedInSessions {
      send(.signedOut(session: session.removedFromClient))
    }
  }
}
