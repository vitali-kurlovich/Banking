import Foundation
import Hummingbird

/// Serves `openapi.yaml` and the documentation page that Swagger UI generates from it in the browser.
struct DocsController: Sendable {
    /// Only files bundled with the app may run or load, and other sites cannot embed the page.
    /// Swagger UI needs inline styles and `data:` images for its icons.
    private static let contentSecurityPolicy = """
        default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; \
        object-src 'none'; base-uri 'none'; frame-ancestors 'none'
        """

    private struct File {
        let path: RouterPath
        let resource: String
        let contentType: String
    }

    private static let files: [File] = [
        .init(path: "openapi.yaml", resource: "openapi.yaml", contentType: "application/yaml"),
        .init(path: "docs", resource: "Docs/index.html", contentType: "text/html; charset=utf-8"),
        .init(path: "docs/init.js", resource: "Docs/init.js", contentType: "text/javascript; charset=utf-8"),
        .init(path: "docs/swagger-ui.css", resource: "Docs/swagger-ui.css", contentType: "text/css; charset=utf-8"),
        .init(
            path: "docs/swagger-ui-bundle.js",
            resource: "Docs/swagger-ui-bundle.js",
            contentType: "text/javascript; charset=utf-8"
        ),
    ]

    /// Reads every file now, so a missing one stops the app at startup.
    func addRoutes(to router: Router<AppRequestContext>) throws {
        for file in Self.files {
            guard let url = Bundle.module.url(forResource: file.resource, withExtension: nil) else {
                throw TemplateError(description: "\(file.resource) is missing from the app bundle")
            }
            let body = ByteBuffer(bytes: try Data(contentsOf: url))
            var headers: HTTPFields = [
                .contentType: file.contentType,
                .cacheControl: "no-cache",
                .contentSecurityPolicy: Self.contentSecurityPolicy,
            ]
            headers[.xContentTypeOptions] = "nosniff"
            router.get(file.path) { [headers] _, _ in
                Response(status: .ok, headers: headers, body: .init(byteBuffer: body))
            }
        }
    }
}
