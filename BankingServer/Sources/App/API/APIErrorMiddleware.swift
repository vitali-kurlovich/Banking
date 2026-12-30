import Hummingbird
import OpenAPIRuntime

/// Adapts requests and errors between Hummingbird and the generated OpenAPI server.
struct APIErrorMiddleware: RouterMiddleware {
    typealias Context = AppRequestContext

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        // The generated code reads bodies of any size, so apply the size limit first.
        var request = request
        _ = try await request.collectBody(upTo: context.maxUploadSize)

        do {
            return try await next(request, context)
        } catch let error as ServerError {
            // Errors thrown by our handlers arrive wrapped. Unwrap them so responses keep their status and message.
            if error.underlyingError is any HTTPResponseError || error.httpStatus.code >= 500 {
                throw error.underlyingError
            }
            throw HTTPError(error.httpStatus, message: Self.message(for: error))
        }
    }

    private static func message(for error: ServerError) -> String {
        if error.httpStatus == .unsupportedMediaType {
            return "Send the request body with Content-Type: application/json"
        }
        guard let error = error.underlyingError as? DecodingError else {
            // For example, which required header is missing.
            return error.causeDescription
        }
        func path(_ context: DecodingError.Context, _ key: (any CodingKey)? = nil) -> String {
            let keys = context.codingPath + (key.map { [$0] } ?? [])
            return keys.isEmpty ? "value" : keys.map(\.stringValue).joined(separator: ".")
        }
        return switch error {
        case .keyNotFound(let key, let context): "\(path(context, key)) is required"
        case .typeMismatch(_, let context), .valueNotFound(_, let context): "\(path(context)) has the wrong type"
        case .dataCorrupted(let context): "\(path(context)) is not valid"
        @unknown default: "Invalid request"
        }
    }
}
