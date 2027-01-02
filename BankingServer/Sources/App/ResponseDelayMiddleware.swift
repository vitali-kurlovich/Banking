import Hummingbird

/// Holds back every response, to try out clients on a slow connection.
///
/// It waits after the request is handled, so a payment is made at once even if the client gives up waiting. Event
/// streams start late, but their events are not delayed.
struct ResponseDelayMiddleware: RouterMiddleware {
    typealias Context = AppRequestContext
    let delay: Duration

    func handle(
        _ request: Request,
        context: Context,
        next: (Request, Context) async throws -> Response
    ) async throws -> Response {
        let result: Result<Response, any Error>
        do {
            result = .success(try await next(request, context))
        } catch {
            result = .failure(error)
        }
        try await Task.sleep(for: delay)
        return try result.get()
    }
}
