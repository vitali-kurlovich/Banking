import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent
import ServiceLifecycle

/// Server-sent events for all of a user's accounts, as chunks of `text/event-stream`.
///
/// The first chunk has every account, oldest first, as an `account` event followed by a `balance` event. After that, both
/// are sent for a new account, and only `balance` when it changes. Events have no ids, because each connection starts
/// with everything.
struct AccountListEvents: AsyncSequence, Sendable {
    typealias Element = ArraySlice<UInt8>

    let userID: UUID
    let fluent: Fluent
    /// Checked before every chunk; the stream ends once it returns false.
    let isAuthorized: @Sendable () async throws -> Bool
    private let wakeUps: AsyncStream<Void>

    init(
        userID: UUID,
        fluent: Fluent,
        changes: AccountChanges,
        isAuthorized: @escaping @Sendable () async throws -> Bool
    ) {
        self.userID = userID
        self.fluent = fluent
        self.isAuthorized = isAuthorized
        // Subscribe before the first read, so nothing falls between the two.
        self.wakeUps = changes.subscribe(to: userID)
    }

    func makeAsyncIterator() -> Iterator {
        // Open streams would otherwise keep the server from shutting down.
        Iterator(events: self, wakeUps: wakeUps.cancelOnGracefulShutdown().makeAsyncIterator())
    }

    struct Iterator: AsyncIteratorProtocol {
        let events: AccountListEvents
        var wakeUps: AsyncCancelOnGracefulShutdownSequence<AsyncStream<Void>>.AsyncIterator
        /// What the client has, by account id.
        private var sentAccounts: [UUID: Components.Schemas.Account] = [:]
        private var sentBalances: [UUID: Components.Schemas.AccountBalance] = [:]
        private var started = false

        init(
            events: AccountListEvents,
            wakeUps: AsyncCancelOnGracefulShutdownSequence<AsyncStream<Void>>.AsyncIterator
        ) {
            self.events = events
            self.wakeUps = wakeUps
        }

        mutating func next() async throws -> ArraySlice<UInt8>? {
            if started {
                guard await wakeUps.next() != nil else { return nil }
            }
            guard try await events.isAuthorized() else { return nil }

            let accounts = try await Account.all(ownedBy: events.userID, on: events.fluent.db())
            var text = started ? "" : ServerSentEvent.retry
            for stored in accounts {
                let account = try Components.Schemas.Account(stored)
                if sentAccounts.updateValue(account, forKey: account.id) != account {
                    text += try ServerSentEvent.encode("account", account)
                }
                let balance = try Components.Schemas.AccountBalance(stored)
                if sentBalances.updateValue(balance, forKey: account.id) != balance {
                    text += try ServerSentEvent.encode("balance", balance)
                }
            }
            started = true
            return ArraySlice((text.isEmpty ? ServerSentEvent.keepAlive : text).utf8)
        }
    }
}
