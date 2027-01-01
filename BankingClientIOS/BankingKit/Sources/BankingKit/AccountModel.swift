import BankingAPI
import Foundation
import Observation

/// One account with its history, kept up to date by the server. Starts with what is saved on this device.
@MainActor @Observable
public final class AccountModel {
    public private(set) var account: Account
    /// Newest first.
    public private(set) var transactions: [Transaction] = []
    /// Categories and notes by transaction id, also of transactions that are not loaded yet. Cleared ones are empty.
    public private(set) var metadata: [Int: TransactionMetadata] = [:]
    /// Whether the history has come from the server, and not only from this device.
    public private(set) var hasLoaded = false
    public private(set) var hasMore = false
    public private(set) var isLive = false
    public private(set) var problem: String?

    private let service: any BankingServiceProtocol
    private let storage: BankingStorage
    private let pageSize: Int
    private var isLoadingMore = false
    /// When the newest metadata received from the server was saved.
    private var lastMetadataUpdate: Date?

    public init(account: Account, service: any BankingServiceProtocol, storage: BankingStorage, pageSize: Int = 50) {
        self.account = account
        self.service = service
        self.storage = storage
        self.pageSize = pageSize
    }

    /// Loads the history, then follows changes until cancelled. Reconnects when the connection is lost.
    public func follow(retryDelay: Duration = .seconds(3)) async {
        defer { isLive = false }
        if !hasLoaded, transactions.isEmpty {
            transactions = storage.transactions(of: account.id)
            metadata = storage.metadata(of: account.id)
        }
        while !Task.isCancelled {
            do {
                if !hasLoaded { try await loadFirstPage() }
                var isSynced = false
                for try await event in try await service.events(of: account.id) {
                    isLive = true
                    problem = nil
                    apply(event)
                    // The server does not send what happened while disconnected, so look once per connection. Only
                    // now, after the first event, can nothing fall between the two.
                    if !isSynced {
                        try await loadMissedTransactions()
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
            // The history was replaced in the meantime, so this page no longer follows it.
            guard transactions.last?.id == last.id else { return }
            transactions += page
            storage.save(page)
            hasMore = page.count == pageSize
        } catch {
            if !error.isCancellation { problem = error.localizedDescription }
        }
    }

    private func loadFirstPage() async throws {
        show(try await service.transactions(of: account.id, limit: pageSize))
    }

    private func loadMissedTransactions() async throws {
        let page = try await service.transactions(of: account.id, limit: pageSize)
        let missed = page.filter { $0.id > transactions.first?.id ?? 0 }
        if missed.count == pageSize {
            // There could be more between these and the ones shown, so start again from the newest.
            show(page)
        } else if !missed.isEmpty {
            transactions = missed + transactions
            storage.save(missed)
        }
    }

    /// Replaces the history with its newest page.
    private func show(_ page: [Transaction]) {
        transactions = page
        storage.replaceTransactions(of: account.id, with: page)
        hasMore = page.count == pageSize
        hasLoaded = true
        problem = nil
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

    func apply(_ event: AccountEvent) {
        switch event {
        case .transaction(let transaction):
            // Ids only increase, so anything else has been received already.
            guard transaction.id > transactions.first?.id ?? 0 else { return }
            transactions.insert(transaction, at: 0)
            storage.save([transaction])
        case .balance(let balance):
            account.balance = balance
            storage.setBalance(balance.amountMinor, of: account.id)
        case .metadata(let metadata):
            apply(metadata)
            noteReceived([metadata])
        }
    }
}
