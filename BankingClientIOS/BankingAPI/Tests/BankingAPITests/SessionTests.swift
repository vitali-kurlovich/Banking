import BankingAPI
import BankingAPITestSupport
import Foundation
import HTTPTypes
import Testing

struct SessionTests {
    @Test func parallelRequestsShareOneRefresh() async throws {
        let server = FakeServer { request in
            switch request.path {
            case "/api/login": return (200, tokensJSON("old"))
            case "/api/refresh":
                try await Task.sleep(for: .milliseconds(50))
                return (200, tokensJSON("new"))
            default:
                return request.headerFields[.authorization] == "Bearer new" ? (200, "[]") : (401, errorJSON("Expired"))
            }
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<10 { group.addTask { _ = try await service.accounts() } }
            try await group.waitForAll()
        }
        #expect(server.requests(to: "/api/refresh").count == 1)
    }

    @Test func refusedRefreshEndsTheSession() async throws {
        let store = MemoryStore()
        let server = FakeServer { request in
            request.path == "/api/login" ? (200, tokensJSON("old")) : (401, errorJSON("Expired"))
        }
        let service = server.service(store: store)
        try await service.signIn(email: "a@b.c", password: "password")
        #expect(store.load() != nil)
        await #expect(throws: SignedOutError.self) { try await service.accounts() }
        #expect(await !service.isSignedIn)
        #expect(store.load() == nil)
        var expirations = service.sessionExpirations.makeAsyncIterator()
        #expect(await expirations.next() != nil)
    }

    @Test func failedRefreshKeepsTheSession() async throws {
        let server = FakeServer { request in
            switch request.path {
            case "/api/login": return (200, tokensJSON("old"))
            case "/api/refresh": throw URLError(.timedOut)
            default: return (401, errorJSON("Expired"))
            }
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        await #expect(throws: URLError.self) { try await service.accounts() }
        #expect(await service.isSignedIn)
    }

    @Test func sessionSurvivesARestart() async throws {
        let store = MemoryStore()
        let server = FakeServer { request in request.path == "/api/login" ? (200, tokensJSON("one")) : (200, "[]") }
        try await server.service(store: store).signIn(email: "a@b.c", password: "password")
        let restarted = server.service(store: store)
        #expect(await restarted.isSignedIn)
        _ = try await restarted.accounts()
        #expect(server.requests(to: "/api/accounts").last?.headerFields[.authorization] == "Bearer one")
    }

    @Test func signOutWithAnExpiredTokenStillCancelsTheSession() async throws {
        let server = FakeServer { request in
            switch request.path {
            case "/api/login": return (200, tokensJSON("old"))
            case "/api/refresh": return (200, tokensJSON("new"))
            default: return request.headerFields[.authorization] == "Bearer new" ? (204, "") : (401, errorJSON("Expired"))
            }
        }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        await service.signOut()
        #expect(await !service.isSignedIn)
        #expect(server.requests(to: "/api/logout").last?.headerFields[.authorization] == "Bearer new")
    }

    @Test func showsTheServersMessage() async throws {
        let server = FakeServer { _ in (401, errorJSON("Wrong email or password")) }
        await #expect(throws: APIError(status: 401, message: "Wrong email or password")) {
            try await server.service().signIn(email: "a@b.c", password: "password")
        }
    }
}
