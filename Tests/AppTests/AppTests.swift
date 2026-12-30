import Foundation
import Hummingbird
import HummingbirdTesting
import Mustache
import Testing

@testable import App

@Suite struct AppTests {
    var app: some ApplicationProtocol {
        get async throws {
            try await buildApplication(hostname: "127.0.0.1", port: 0, database: .memory, logLevel: .critical)
        }
    }

    @Test func root() async throws {
        try await app.test(.router) { client in
            try await client.execute(uri: "/", method: .get) { response in
                #expect(response.status == .ok)
                #expect(response.headers[.contentType] == "text/html; charset=utf-8")
                let html = String(buffer: response.body)
                #expect(html.contains("<title>Banking</title>"))
                #expect(html.contains("<p>Banking server is running</p>"))
            }
        }
    }

    @Test func templatesEscapeHTML() async throws {
        let templates = try await MustacheLibrary.bundled()
        let page = try templates.page("home", HomePage(title: "Banking", message: "<script>alert(1)</script>"))
        #expect(!page.html.contains("<script>alert"))
        #expect(page.html.contains("&lt;script&gt;"))
    }

    @Test func missingTemplateThrows() async throws {
        let templates = try await MustacheLibrary.bundled()
        #expect(throws: TemplateError.self) {
            try templates.page("does-not-exist", [String: String]())
        }
    }

    @Test func health() async throws {
        try await app.test(.router) { client in
            try await client.execute(uri: "/health", method: .get) { response in
                #expect(response.status == .ok)
                let health = try JSONDecoder().decode(Components.Schemas.Health.self, from: Data(buffer: response.body))
                #expect(health.status == "ok")
            }
        }
    }

    @Test func unknownRouteReturns404() async throws {
        try await app.test(.router) { client in
            try await client.execute(uri: "/missing", method: .get) { response in
                #expect(response.status == .notFound)
            }
        }
    }
}
