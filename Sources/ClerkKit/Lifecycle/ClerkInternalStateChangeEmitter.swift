//
//  ClerkInternalStateChangeEmitter.swift
//  Clerk
//

import Foundation

@MainActor
enum ClerkInternalStateChange {
  case clientDidChange(previous: Client?, current: Client?)
  case environmentDidChange
  case deviceTokenDidChange(previous: String?, current: String?)
  case identityDidChange
  case localStorageDidClear
  case applicationDidEnterForeground
}

@MainActor
protocol ClerkInternalStateChangeObserver: AnyObject {
  func handle(_ change: ClerkInternalStateChange, from clerk: Clerk) throws
  func handleLegacyIdentityChange(_ identity: ClerkIdentitySnapshot, from clerk: Clerk) async throws
}

extension ClerkInternalStateChangeObserver {
  func handleLegacyIdentityChange(_: ClerkIdentitySnapshot, from clerk: Clerk) async throws {
    try handle(.identityDidChange, from: clerk)
  }
}

@MainActor
struct ClerkInternalStateChangeEmitter {
  private var observers: [any ClerkInternalStateChangeObserver] = []

  mutating func addObserver(_ observer: any ClerkInternalStateChangeObserver) {
    observers.append(observer)
  }

  mutating func removeAllObservers() {
    observers.removeAll()
  }

  func emitLegacyIdentityChange(deviceToken: String?, from clerk: Clerk) async {
    let client = clerk.authoritativeClient
    let identity = ClerkIdentitySnapshot(
      state: client == nil ? .cleared : .present, deviceToken: deviceToken,
      client: client, serverDate: clerk.lastClientServerFetchDate
    )
    for observer in observers {
      do {
        try await observer.handleLegacyIdentityChange(identity, from: clerk)
      } catch {
        ClerkLogger.logError(error, message: "Failed to notify Clerk state observer")
      }
    }
  }

  func emit(_ change: ClerkInternalStateChange, from clerk: Clerk) throws {
    var firstError: Error?

    for observer in observers {
      do {
        try observer.handle(change, from: clerk)
      } catch {
        if firstError == nil {
          firstError = error
        }
      }
    }

    if let firstError {
      throw firstError
    }
  }
}
