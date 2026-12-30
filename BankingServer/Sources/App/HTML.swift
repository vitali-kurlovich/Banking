import Foundation
import Hummingbird
import Mustache

/// HTML page returned from a route handler.
struct HTML: ResponseGenerator {
    let html: String
    var status: HTTPResponse.Status = .ok

    func response(from request: Request, context: some RequestContext) throws -> Response {
        Response(
            status: status,
            headers: [.contentType: "text/html; charset=utf-8"],
            body: .init(byteBuffer: ByteBuffer(string: html))
        )
    }
}

struct TemplateError: Error, CustomStringConvertible {
    let description: String
}

extension MustacheLibrary {
    /// Load the templates bundled with the app from `Resources/Templates`.
    static func bundled() async throws -> MustacheLibrary {
        guard let directory = Bundle.module.url(forResource: "Templates", withExtension: nil) else {
            throw TemplateError(description: "Templates folder is missing from the app bundle")
        }
        return try await MustacheLibrary(directory: directory.path)
    }

    /// Render a template as an HTML page. `{{value}}` is HTML-escaped; `{{{value}}}` is not.
    func page(_ name: String, _ model: Any, status: HTTPResponse.Status = .ok) throws -> HTML {
        guard let html = render(model, withTemplate: name) else {
            throw TemplateError(description: "Template '\(name)' not found")
        }
        return HTML(html: html, status: status)
    }
}
