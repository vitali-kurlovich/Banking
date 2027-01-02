import BankingAPI
import Foundation
import Observation

/// One account with its history, kept up to date by the server.
///
/// Transactions are always read from the storage: what the server sends is saved there first.
@MainActor @Observable
public final class AccountModel {
    public let account: Account
    /// Nil until it is known.
    public private(set) var balance: Amount?
    /// Newest first, as saved on this device.
    public private(set) var transactions: [Transaction] = []
    /// Categories and notes by transaction id, also of transactions that are not loaded yet. Cleared ones are empty.
    public private(set) var metadata: [Int: TransactionMetadata] = [:]
    /// Whether the history has come from the server, and not only from this device.
    public private(set) var hasLoaded = false
    public private(set) var hasMore = false
    public private(set) var isLive = false
    public private(set) var problem: String?

    private let service: any BankingServiceQueries
    private let storage: BankingStorage
    private let pageSize: Int
    private var isLoadingMore = false
    /// When the newest metadata received from the server was saved.
    private var lastMetadataUpdate: Date?

    /// - Parameter balance: The last one known, to show until the server sends it.
    public init(
        account: Account, balance: Amount? = nil, service: any BankingServiceQueries, storage: BankingStorage,
        pageSize: Int = 50
    ) {
        self.account = account
        self.balance = balance
        self.service = service
        self.storage = storage
        self.pageSize = pageSize
    }

    /// Loads the history, then follows changes until cancelled. Reconnects when the connection is lost.
    public func follow(retryDelay: Duration = .seconds(3)) async {
        defer { isLive = false }
        if !hasLoaded {
            readTransactions()
            metadata = storage.metadata(of: account.id)
        }
        while !Task.isCancelled {
            do {
                if !hasLoaded { try await loadFirstPage() }
                var isSynced = false
                // 0 and not nil if there are none, to get those made since the history was loaded.
                for try await event in try await service.events(of: account.id, after: transactions.first?.id ?? 0) {
                    isLive = true
                    problem = nil
                    try apply(event)
                    // The server does not send metadata saved while disconnected, so look once per connection.
                    if !isSynced {
                        try await loadMissedMetadata()
                        isSynced = true
                    }
                }
            } catch is SignedOutError {
                return
            } catch {
                if !error.isCancellation { problem = error.localizedDescription }
            }
            isLive = false
            try? await Task.sleep(for: retryDelay)
        }
    }

    public func loadMore() async {
        guard hasMore, !isLoadingMore, let last = transactions.last else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await service.transactions(of: account.id, before: last.id, limit: pageSize)
            try storage.save(page)
            readTransactions()
            hasMore = page.count == pageSize
        } catch {
            if !error.isCancellation { problem = error.localizedDescription }
        }
    }

    private func loadFirstPage() async throws {
        let page = try await service.transactions(of: account.id, limit: pageSize)
        try storage.replaceTransactions(of: account.id, with: page)
        readTransactions()
        hasMore = page.count == pageSize
        hasLoaded = true
        problem = nil
    }

    private func readTransactions() {
        transactions = storage.transactions(of: account)
    }

    /// Gets the categories and notes saved since the last ones received, or all of them the first time.
    private func loadMissedMetadata() async throws {
        let missed = try await service.metadata(ofAccount: account.id, since: lastMetadataUpdate)
        apply(missed)
        noteReceived(missed)
    }

    /// Only for metadata from the server's list or stream, which come without gaps. After a save made here, there may
    /// still be earlier ones to get.
    private func noteReceived(_ metadata: [TransactionMetadata]) {
        lastMetadataUpdate = (metadata.compactMap(\.updateDate) + [lastMetadataUpdate].compactMap { $0 }).max()
    }

    /// Shows a category and note that were just saved.
    public func apply(_ metadata: TransactionMetadata) {
        apply([metadata])
    }

    private func apply(_ new: [TransactionMetadata]) {
        let changed = new.filter { metadata[$0.transactionId] != $0 }
        guard !changed.isEmpty else { return }
        for changed in changed { metadata[changed.transactionId] = changed }
        storage.save(changed, of: account.id)
    }

    /// Throws if a transaction cannot be saved. Reconnecting then gets it again.
    func apply(_ event: AccountEvent) throws {
        switch event {
        case .transaction(let transaction):
            // Ids only increase, so anything else has been received already.
            guard transaction.id > transactions.first?.id ?? 0 else { return }
            try storage.save([transaction])
            readTransactions()
        case .balance(let balance):
            self.balance = balance.amount
            storage.save([balance])
        case .metadata(let metadata):
            apply(metadata)
            noteReceived([metadata])
        }
    }
}
