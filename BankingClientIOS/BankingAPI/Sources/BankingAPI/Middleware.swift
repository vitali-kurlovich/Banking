import Foundation
import HTTPTypes
import OpenAPIRuntime

/// Turns every error response into an `APIError`, so callers only handle the successful one.
struct ErrorMiddleware: ClientMiddleware {
    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let (response, responseBody) = try await next(request, body, baseURL)
        guard response.status.kind != .successful else { return (response, responseBody) }

        var message = "The server returned an error (\(response.status.code))."
        if let responseBody,
            let data = try? await Data(collecting: responseBody, upTo: 64 * 1024),
            let content = try? JSONDecoder().decode(Components.Schemas._Error.self, from: data)
        {
            message = content.error.message
        }
        throw APIError(status: response.status.code, message: message)
    }
}

/// Signs requests. If the token has expired, gets a new one and repeats the request once.
/// Repeating is safe because the server checks the token before doing anything else.
struct AuthMiddleware: ClientMiddleware {
    let session: SessionManager

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        let token = try await session.accessToken()
        let (response, responseBody) = try await next(request.signed(with: token), body, baseURL)
        guard response.status == .unauthorized else { return (response, responseBody) }
        let newToken = try await session.replacement(for: token)
        return try await next(request.signed(with: newToken), body, baseURL)
    }
}

/// Signs requests with one fixed token.
struct TokenMiddleware: ClientMiddleware {
    let token: String

    func intercept(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String,
        next: @Sendable (HTTPRequest, HTTPBody?, URL) async throws -> (HTTPResponse, HTTPBody?)
    ) async throws -> (HTTPResponse, HTTPBody?) {
        try await next(request.signed(with: token), body, baseURL)
    }
}

extension HTTPRequest {
    fileprivate func signed(with token: String) -> HTTPRequest {
        var request = self
        request.headerFields[.authorization] = "Bearer \(token)"
        return request
    }
}
