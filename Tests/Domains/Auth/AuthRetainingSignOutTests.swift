@testable import ClerkKit
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct AuthRetainingSignOutTests {
  init() {
    configureClerkForTesting()
  }

  private func configureDependencies(transport: FakeTransport) {
    configureClerkForTesting()
    let apiClient = createMockAPIClient(baseURL: mockBaseUrl)
    Clerk.shared.dependencies = MockDependencyContainer(
      apiClient: apiClient,
      transport: transport,
      keychain: InMemoryKeychain()
    )
    try! (Clerk.shared.dependencies as! MockDependencyContainer)
      .configurationManager
      .configure(publishableKey: testPublishableKey, options: .init())
    Clerk.shared.environment = .mock
    Clerk.shared.setCallbackContinuation(nil)
  }

  private func clientWithOnlySession(_ session: Session = .mock) -> Client {
    var client = Client.mock
    client.sessions = [session]
    return client
  }

  @Test
  func removesOnlyTheNamedSessionEvenWhenItIsTheOnlySignedInSession() async throws {
    let transport = FakeTransport.mockDefaults()
    configureDependencies(transport: transport)
    try Clerk.shared.seedIdentity(deviceToken: "token")
    Clerk.shared.client = clientWithOnlySession()

    try await Clerk.shared.auth.signOutRetainingCredentialsOnFailure(sessionId: Session.mock.id)

    let call = try #require(transport.calls.last)
    #expect(call.method == .post)
    #expect(call.path == "/v1/client/sessions/\(Session.mock.id)/remove")
  }

  @Test
  func removesANamedSessionThatIsNotOnThisClient() async throws {
    let transport = FakeTransport.mockDefaults()
    configureDependencies(transport: transport)
    try Clerk.shared.seedIdentity(deviceToken: "token")
    Clerk.shared.client = clientWithOnlySession(.mock2)

    try await Clerk.shared.auth.signOutRetainingCredentialsOnFailure(sessionId: Session.mock.id)

    #expect(transport.calls.map(\.path) == ["/v1/client/sessions/\(Session.mock.id)/remove"])
  }

  @Test(arguments: [
    URLError(.notConnectedToInternet) as any Error,
    CancellationError() as any Error,
  ])
  func aFailedRemovalOfTheOnlySessionKeepsTheDeviceTokenAndTheClient(error: any Error) async throws {
    let transport = FakeTransport.mockDefaults()
    transport.stub(SessionAPI.remove(sessionId: Session.mock.id)) { _ in throw error }
    configureDependencies(transport: transport)
    try Clerk.shared.seedIdentity(deviceToken: "token")
    Clerk.shared.client = clientWithOnlySession()

    await #expect(throws: (any Error).self) {
      try await Clerk.shared.auth.signOutRetainingCredentialsOnFailure(sessionId: Session.mock.id)
    }

    #expect(transport.calls.map(\.path) == ["/v1/client/sessions/\(Session.mock.id)/remove"])
    #expect(Clerk.shared.identityController.currentDeviceToken == "token")
    #expect(try Clerk.shared.dependencies.identityStore.deviceToken() == "token")
    #expect(Clerk.shared.client?.sessions.map(\.id) == [Session.mock.id])
  }

  @Test
  func aFailedRemovalOfEverySessionKeepsTheDeviceTokenAndTheClient() async throws {
    let transport = FakeTransport.mockDefaults()
    transport.stub(SessionAPI.removeAll()) { _ in throw URLError(.notConnectedToInternet) }
    configureDependencies(transport: transport)
    try Clerk.shared.seedIdentity(deviceToken: "token")
    Clerk.shared.client = .mock

    await #expect(throws: URLError.self) {
      try await Clerk.shared.auth.signOutRetainingCredentialsOnFailure()
    }

    #expect(transport.calls.map(\.method) == [.delete])
    #expect(transport.calls.map(\.path) == ["/v1/client/sessions"])
    #expect(Clerk.shared.identityController.currentDeviceToken == "token")
    #expect(try Clerk.shared.dependencies.identityStore.deviceToken() == "token")
    #expect(Clerk.shared.client?.id == Client.mock.id)
  }
}
