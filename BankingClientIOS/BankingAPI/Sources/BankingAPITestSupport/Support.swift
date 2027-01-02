import BankingAPI
import Foundation
import HTTPTypes
import OpenAPIRuntime
import Synchronization

public final class MemoryStore: TokenStore {
    private let data = Mutex<Data?>(nil)

    public init() {}

    public func load() -> Data? { data.withLock { $0 } }
    public func save(_ new: Data?) { data.withLock { $0 = new } }
}

/// Answers requests in place of the server and records them.
public final class FakeServer: ClientTransport {
    public typealias Handler = @Sendable (HTTPRequest) async throws -> (Int, String)
    private let handler: Handler
    private let log = Mutex<[HTTPRequest]>([])

    public init(_ handler: @escaping Handler) { self.handler = handler }

    public func requests(to path: String) -> [HTTPRequest] { log.withLock { $0.filter { $0.path == path } } }

    public func send(
        _ request: HTTPRequest, body: HTTPBody?, baseURL: URL, operationID: String
    ) async throws -> (HTTPResponse, HTTPBody?) {
        log.withLock { $0.append(request) }
        let (status, text) = try await handler(request)
        let isStream = request.path?.hasSuffix("/events") == true
        let headers: HTTPFields = [
            .contentType: isStream ? "text/event-stream" : "application/json", .init("Idempotency-Replayed")!: "false",
        ]
        return (HTTPResponse(status: .init(code: status), headerFields: headers), HTTPBody(text))
    }

    public func service(store: any TokenStore = MemoryStore()) -> BankingService {
        BankingService(serverURL: URL(string: "http://bank.test")!, store: store, transport: self)
    }
}

public func tokensJSON(_ name: String) -> String {
    """
    {"token":"\(name)","refreshToken":"refresh-\(name)",
     "expiresAt":"2030-01-01T00:00:00Z","refreshExpiresAt":"2030-01-01T00:00:00Z"}
    """
}

public let accountID = UUID(uuidString: "6F1C2F0E-6F0B-4A55-9D2C-0C9A0F1B7E11")!

public func balanceJSON(_ amount: Int64) -> String {
    #"{"accountId":"\#(accountID)","amount":{"amountMinor":\#(amount),"currency":"USD"},"updateDate":"2026-01-01T00:00:00Z"}"#
}

public func transactionJSON(id: Int, amount: Int64 = 100) -> String {
    """
    {"id":\(id),"accountId":"\(accountID)","kind":"deposit","amount":{"amountMinor":\(amount),"currency":"USD"},
     "balanceAfter":{"amountMinor":\(amount),"currency":"USD"},"createdAt":"2026-01-01T00:00:00Z"}
    """
}

public func errorJSON(_ message: String) -> String { #"{"error":{"message":"\#(message)"}}"# }

public func transaction(id: Int, amount: Int64 = 100) throws -> Transaction {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(Transaction.self, from: Data(transactionJSON(id: id, amount: amount).utf8))
}
