import BankingAPI
import BankingAPITestSupport
import Foundation
import HTTPTypes
import Testing

struct EventTests {
    /// The server sends only new transactions without the header, and all of them after 0.
    @Test func sendsTheLastIDOnlyIfThereIsOne() async throws {
        let server = FakeServer { request in request.path == "/api/login" ? (200, tokensJSON("t")) : (200, "") }
        let service = server.service()
        try await service.signIn(email: "a@b.c", password: "password")
        for lastID in [nil, 0, 7] { _ = try await service.events(of: accountID, after: lastID) }
        let sent = server.requests(to: "/api/accounts/\(accountID)/events")
            .map { $0.headerFields[HTTPField.Name("Last-Event-ID")!] }
        #expect(sent == [nil, "0", "7"])
    }
}
