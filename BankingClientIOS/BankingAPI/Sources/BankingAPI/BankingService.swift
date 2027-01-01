import Foundation
import OpenAPIRuntime
import OpenAPIURLSession

/// Everything the app can ask the server to do.
public struct BankingService: Sendable {
    private let serverURL: URL
    private let transport: any ClientTransport
    private let session: SessionManager
    /// For requests that need no token.
    private let publicClient: Client
    private let client: Client

    public init(serverURL: URL, store: any TokenStore) {
        // Ephemeral, so that no balances or history are left in a cache on disk.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        let transport = URLSessionTransport(configuration: .init(session: URLSession(configuration: configuration)))
        self.init(serverURL: serverURL, store: store, transport: transport)
    }

    package init(serverURL: URL, store: any TokenStore, transport: any ClientTransport) {
        self.serverURL = serverURL
        self.transport = transport
        let publicClient = Client(serverURL: serverURL, transport: transport, middlewares: [ErrorMiddleware()])
        self.publicClient = publicClient
        session = SessionManager(store: store) { refreshToken in
            try await unwrappingErrors {
                try await publicClient.refresh(body: .json(.init(refreshToken: refreshToken))).ok.body.json
            }
        }
        client = Client(
            serverURL: serverURL, transport: transport,
            middlewares: [ErrorMiddleware(), AuthMiddleware(session: session)])
    }

    // MARK: - Login

    public var isSignedIn: Bool {
        get async { await session.isSignedIn }
    }

    /// Receives a value when the server ends the session, but not after `signOut()`. For one reader.
    public var sessionExpirations: AsyncStream<Void> { session.expirations }

    public func register(email: String, password: String) async throws {
        let tokens = try await unwrappingErrors {
            try await publicClient.register(body: .json(.init(email: email, password: password))).created.body.json
        }
        try await session.start(tokens)
    }

    public func signIn(email: String, password: String) async throws {
        let tokens = try await unwrappingErrors {
            try await publicClient.login(body: .json(.init(email: email, password: password))).ok.body.json
        }
        try await session.start(tokens)
    }

    /// Signs out on this device at once, then cancels the tokens on the server if it can be reached.
    public func signOut() async {
        guard let tokens = await session.end() else { return }
        do {
            try await cancel(token: tokens.token)
        } catch let error as APIError where error.status == 401 {
            // The access token has expired, but the refresh token may still work.
            let new = try? await unwrappingErrors {
                try await publicClient.refresh(body: .json(.init(refreshToken: tokens.refreshToken))).ok.body.json
            }
            if let new { try? await cancel(token: new.token) }
        } catch {}
    }

    private func cancel(token: String) async throws {
        let client = Client(
            serverURL: serverURL, transport: transport, middlewares: [ErrorMiddleware(), TokenMiddleware(token: token)])
        _ = try await unwrappingErrors { try await client.logout().noContent }
    }

    // MARK: - Accounts

    public func accounts() async throws -> [Account] {
        try await unwrappingErrors { try await client.listAccounts().ok.body.json }
    }

    public func account(_ id: UUID) async throws -> Account {
        try await unwrappingErrors { try await client.getAccount(path: .init(id: id)).ok.body.json }
    }

    public func createAccount(owner: String, currency: String) async throws -> Account {
        try await unwrappingErrors {
            try await client.createAccount(body: .json(.init(owner: owner, currency: currency))).created.body.json
        }
    }

    // MARK: - Transactions

    /// One page of history, newest first.
    public func transactions(of id: UUID, before: Int? = nil, limit: Int = 50) async throws -> [Transaction] {
        try await unwrappingErrors {
            try await client.listTransactions(path: .init(id: id), query: .init(limit: limit, before: before)).ok.body
                .json
        }
    }

    /// Categories and notes saved at `date` or later, or all of them if it is nil. Oldest change first.
    public func metadata(ofAccount id: UUID, since date: Date?) async throws -> [TransactionMetadata] {
        try await unwrappingErrors {
            try await client.listTransactionMetadata(path: .init(id: id), query: .init(lastUpdate: date)).ok.body.json
        }
    }

    /// The category and note are empty if they have never been set.
    public func metadata(of transaction: Transaction) async throws -> TransactionMetadata {
        try await unwrappingErrors {
            try await client.getTransactionMetadata(
                path: .init(id: transaction.accountId, transactionId: transaction.id)
            ).ok.body.json
        }
    }

    /// Replaces both values. Returns them as saved, without surrounding spaces.
    public func setMetadata(
        of transaction: Transaction, category: String, note: String
    ) async throws -> TransactionMetadata {
        try await unwrappingErrors {
            try await client.setTransactionMetadata(
                path: .init(id: transaction.accountId, transactionId: transaction.id),
                body: .json(.init(category: category, note: note))
            ).ok.body.json
        }
    }

    /// Repeating a payment with the same key never moves money twice, so a retry must use the key of the first attempt.
    /// Apps should pay through `PaymentModel` in BankingKit, which manages the keys.
    public func send(_ payment: Payment, key: String) async throws -> Transaction {
        try await unwrappingErrors {
            switch payment {
            case .deposit(let amount, let account):
                try await client.createDeposit(
                    path: .init(id: account), headers: .init(idempotencyKey: key),
                    body: .json(.init(amountMinor: amount))
                ).created.body.json
            case .transfer(let amount, let from, let to):
                try await client.createTransfer(
                    headers: .init(idempotencyKey: key),
                    body: .json(.init(fromAccountId: from, toAccountId: to, amountMinor: amount))
                ).created.body.json
            }
        }
    }

    /// Transactions after `lastID`, balances and metadata, as they happen. Metadata saved before connecting is not sent.
    /// Ends when the token expires; call again to continue.
    public func events(of id: UUID, after lastID: Int) async throws -> AsyncThrowingStream<AccountEvent, any Error> {
        let body = try await unwrappingErrors {
            try await client.streamAccountEvents(path: .init(id: id), headers: .init(lastEventID: lastID)).ok.body
                .textEventStream
        }
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    for try await event in body.asDecodedServerSentEvents() {
                        guard let data = event.data.map({ Data($0.utf8) }) else { continue }
                        switch event.event {
                        case "transaction":
                            continuation.yield(.transaction(try decoder.decode(Transaction.self, from: data)))
                        case "balance":
                            continuation.yield(.balance(try decoder.decode(Balance.self, from: data)))
                        case "metadata":
                            continuation.yield(.metadata(try decoder.decode(TransactionMetadata.self, from: data)))
                        default: continue
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// The generated client wraps errors in its own type, whose message is meant for developers.
private func unwrappingErrors<T: Sendable>(_ work: () async throws -> T) async throws -> T {
    do {
        return try await work()
    } catch let error as ClientError {
        throw error.underlyingError
    }
}
