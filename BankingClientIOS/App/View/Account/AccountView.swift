import BankingAPI
import BankingKit
import SwiftUI

struct AccountView: View {
    private enum Sheet: Identifiable {
        case deposit, transfer
        case metadata(BankingAPI.Transaction)

        var id: String {
            switch self {
            case .deposit: "deposit"
            case .transfer: "transfer"
            case .metadata(let transaction): "metadata \(transaction.id)"
            }
        }
    }

    private let service: any BankingServiceProtocol
    @State private var model: AccountModel
    @State private var sheet: Sheet?
    /// Changes at midnight, so that "Today" stays correct.
    @State private var now = Date.now
    @Environment(\.scenePhase) private var scenePhase

    init(account: Account, balance: Amount?, service: any BankingServiceProtocol, storage: BankingStorage) {
        self.service = service
        _model = State(initialValue: AccountModel(account: account, balance: balance, service: service, storage: storage))
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    BalanceText(balance: model.balance)
                        .font(.largeTitle.bold().monospacedDigit())
                        .contentTransition(.numericText())
                        .accessibilityIdentifier("balance")
                    Label(model.isLive ? "Live" : "Connecting…", systemImage: "circle.fill")
                        .font(.caption)
                        .foregroundStyle(model.isLive ? .green : .secondary)
                }
                Button("Deposit", systemImage: "plus.circle") { sheet = .deposit }
                Button("Transfer", systemImage: "arrow.left.arrow.right.circle") { sheet = .transfer }
            } footer: {
                if let problem = model.problem { Text(problem).foregroundStyle(.red) }
            }
            if model.hasLoaded, model.transactions.isEmpty {
                Section("History") { Text("No transactions yet").foregroundStyle(.secondary) }
            }
            ForEach(model.transactions.groupedByDay()) { day in
                Section(day.title(now: now)) {
                    ForEach(day.transactions) { transaction in
                        Button { sheet = .metadata(transaction) } label: {
                            TransactionRow(
                                transaction: transaction, metadata: model.metadata[transaction.id], showsDay: false)
                        }
                        .tint(.primary)
                        .accessibilityHint("Edits the category and note")
                    }
                }
            }
            if model.hasMore {
                Section {
                    OlderTransactionsRow(problem: model.loadMoreProblem) { Task { await model.loadMore() } }
                        // A new row for each page, so that it loads the next one even if it never leaves the screen.
                        .id(model.transactions.last?.id)
                }
            }
        }
        .animation(.default, value: model.transactions.first?.id)
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            now = .now
        }
        .navigationTitle(model.account.owner)
        .toolbar {
            // Others need the id to send money here.
            ShareLink("Share account ID", item: model.account.id.uuidString)
        }
        // The system cuts connections of apps in the background, so close ours and catch up on return.
        .task(id: scenePhase == .background) {
            if scenePhase != .background { await model.follow() }
        }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .deposit: PaymentView(account: model.account, isTransfer: false, service: service)
            case .transfer: PaymentView(account: model.account, isTransfer: true, service: service)
            case .metadata(let transaction):
                MetadataView(transaction: transaction, service: service) {
                    model.apply($0)
                }
            }
        }
    }
}

struct BalanceText: View {
    /// Nil if it is not known yet.
    let balance: Amount?

    var body: some View {
        if let balance {
            Text(Money.format(balance.amountMinor, currency: balance.currency))
        } else {
            Text(verbatim: "–").accessibilityLabel("Balance not loaded")
        }
    }
}

/// The last row of the history while there is more. Loads the next page when it is scrolled into view.
private struct OlderTransactionsRow: View {
    let problem: String?
    let load: () -> Void

    var body: some View {
        if let problem {
            VStack(alignment: .leading, spacing: 4) {
                Text(problem).foregroundStyle(.red)
                Button("Try again", action: load)
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Loading older transactions")
                .onAppear(perform: load)
        }
    }
}

struct TransactionRow: View {
    let transaction: BankingAPI.Transaction
    /// Nil shows no category and note.
    let metadata: TransactionMetadata?
    /// False shows only the time, for lists that are grouped by day.
    var showsDay = true

    var body: some View {
        LabeledContent {
            Text(Money.format(transaction.amount.amountMinor, currency: transaction.amount.currency, showPlus: true))
                .monospacedDigit()
                .foregroundStyle(transaction.amount.amountMinor > 0 ? .green : .primary)
        } label: {
            Text(title)
            // One view, because each further view in a label is drawn fainter than the last.
            VStack(alignment: .leading) {
                if let metadata {
                    if !metadata.category.isEmpty { Text(metadata.category).bold() }
                    if !metadata.note.isEmpty { Text(metadata.note).lineLimit(2) }
                }
                Text(transaction.createdAt, format: showsDay ? .dateTime.day().month().year().hour().minute()
                    : .dateTime.hour().minute())
            }
        }
    }

    private var title: LocalizedStringKey {
        switch transaction.kind {
        case .deposit: "Deposit"
        case .transferIn: "Transfer received"
        case .transferOut: "Transfer sent"
        }
    }
}
