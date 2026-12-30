import Foundation
import Hummingbird
import HummingbirdFluent
import Logging
import Mustache
import OpenAPIHummingbird
import OpenAPIRuntime

typealias AppRequestContext = BasicRequestContext

func buildApplication(
    hostname: String,
    port: Int,
    database: DatabaseLocation,
    logLevel: Logger.Level = .info
) async throws -> some ApplicationProtocol {
    var logger = Logger(label: "Banking")
    logger.logLevel = logLevel

    let templates = try await MustacheLibrary.bundled()
    let fluent = await buildDatabase(database, logger: logger)

    var app = Application(
        router: try buildRouter(templates: templates, fluent: fluent),
        configuration: .init(
            address: .hostname(hostname, port: port),
            serverName: "Banking"
        ),
        services: [fluent],
        logger: logger
    )
    app.beforeServerStarts {
        try await fluent.migrate()
    }
    return app
}

func buildRouter(templates: MustacheLibrary, fluent: Fluent) throws -> Router<AppRequestContext> {
    let router = Router(context: AppRequestContext.self)
    router.addMiddleware {
        LogRequestsMiddleware(.info)
    }

    router.get("/") { _, _ in
        try templates.page("home", HomePage(title: "Banking", message: "Banking server is running"))
    }
    let ledger = Ledger(fluent: fluent)
    WebController(templates: templates, fluent: fluent, ledger: ledger).addRoutes(to: router)

    // Every route in openapi.yaml, including /health.
    try APIHandler(fluent: fluent, ledger: ledger).registerHandlers(
        on: router.group().add(middleware: APIErrorMiddleware()),
        configuration: .init(jsonEncodingOptions: [.sortedKeys, .withoutEscapingSlashes])
    )

    let document = try openAPIDocument()
    router.get("/openapi.yaml") { _, _ in
        Response(
            status: .ok,
            headers: [.contentType: "application/yaml"],
            body: .init(byteBuffer: document)
        )
    }
    return router
}

struct HomePage {
    let title: String
    let message: String
}

private func openAPIDocument() throws -> ByteBuffer {
    guard let url = Bundle.module.url(forResource: "openapi", withExtension: "yaml") else {
        throw CocoaError(.fileNoSuchFile)
    }
    return ByteBuffer(bytes: try Data(contentsOf: url))
}
