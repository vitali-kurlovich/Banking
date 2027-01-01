import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent
import ServiceLifecycle

/// Server-sent events for one account, as chunks of `text/event-stream`.
///
/// Sends a `transaction` event for each new transaction, then a `balance` event. The first chunk always has the
/// current balance. Event ids are transaction ids, so a client can continue from the last one it received.
///
/// Sends a `metadata` event when a category or note is saved. Only saves made after the first chunk are sent, because
/// event ids say nothing about them. A client that loads the metadata after the first chunk misses none.
struct AccountEvents: AsyncSequence, Sendable {
    typealias Element = ArraySlice<UInt8>

    static let headers: HTTPFields = [.contentType: "text/event-stream", .cacheControl: "no-store"]
    private static let batchSize = 100

    let accountID: UUID
    let fluent: Fluent
    /// Send transactions after this id. Nil means only those that happen from now on.
    let after: Int?
    /// Checked before every chunk; the stream ends once it returns false.
    let isAuthorized: @Sendable () async throws -> Bool
    private let wakeUps: AsyncStream<Void>

    init(
        accountID: UUID,
        fluent: Fluent,
        changes: AccountChanges,
        after: Int?,
        isAuthorized: @escaping @Sendable () async throws -> Bool
    ) {
        self.accountID = accountID
        self.fluent = fluent
        self.after = after
        self.isAuthorized = isAuthorized
        // Subscribe before the first read, so nothing falls between the two.
        self.wakeUps = changes.subscribe(to: accountID)
    }

    func makeAsyncIterator() -> Iterator {
        // Open streams would otherwise keep the server from shutting down.
        Iterator(events: self, wakeUps: wakeUps.cancelOnGracefulShutdown().makeAsyncIterator())
    }

    struct Iterator: AsyncIteratorProtocol {
        let events: AccountEvents
        var wakeUps: AsyncCancelOnGracefulShutdownSequence<AsyncStream<Void>>.AsyncIterator
        private var lastID: Int?
        private var lastRevision: Int?
        private var started = false
        private var hasMore = false

        init(events: AccountEvents, wakeUps: AsyncCancelOnGracefulShutdownSequence<AsyncStream<Void>>.AsyncIterator) {
            self.events = events
            self.wakeUps = wakeUps
            self.lastID = events.after
        }

        mutating func next() async throws -> ArraySlice<UInt8>? {
            if started, !hasMore {
                guard await wakeUps.next() != nil else { return nil }
            }
            guard try await events.isAuthorized() else { return nil }

            let db = events.fluent.db()
            // Read before the transactions, so a save in between is sent rather than missed.
            let afterRevision: Int
            if let lastRevision {
                afterRevision = lastRevision
            } else {
                afterRevision = try await TransactionMetadata.latestRevision(on: db)
            }
            let after: Int
            if let lastID {
                after = lastID
            } else {
                after = try await AccountTransaction.query(on: db)
                    .filter(\.$accountID == events.accountID).sort(\.$id, .descending).first()?.requireID() ?? 0
            }
            let transactions = try await AccountTransaction.query(on: db)
                .filter(\.$accountID == events.accountID)
                .filter(\.$id > after)
                .sort(\.$id)
                .limit(AccountEvents.batchSize)
                .all()
            let metadata = try await TransactionMetadata.changes(
                in: events.accountID, after: afterRevision, limit: AccountEvents.batchSize, on: db)
            lastRevision = metadata.last?.revision ?? afterRevision
            hasMore = transactions.count == AccountEvents.batchSize || metadata.count == AccountEvents.batchSize
            let newest = try transactions.last?.requireID() ?? after
            lastID = newest

            var text = started ? "" : "retry: 3000\n\n"
            var account: Account?
            if !started || !transactions.isEmpty {
                account = try await Account.find(events.accountID, on: db)
                guard let account else { return nil }
                for transaction in transactions {
                    let transaction = try Components.Schemas.Transaction(transaction, in: account)
                    text += try Self.event("transaction", id: transaction.id, transaction)
                }
            }
            for metadata in metadata {
                text += try Self.event("metadata", id: newest, Components.Schemas.TransactionMetadata(metadata))
            }
            if let account {
                text += try Self.event(
                    "balance", id: newest,
                    Components.Schemas.Amount(amountMinor: account.balanceMinor, currency: account.currency))
            } else if metadata.isEmpty {
                text = ": keep-alive\n\n"
            }
            started = true
            return ArraySlice(text.utf8)
        }

        private static func event(_ name: String, id: Int, _ data: some Encodable) throws -> String {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            // JSON from this encoder is a single line, as the format requires.
            return "id: \(id)\nevent: \(name)\ndata: \(String(decoding: try encoder.encode(data), as: UTF8.self))\n\n"
        }
    }
}
