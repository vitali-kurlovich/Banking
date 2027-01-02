import BankingAPI
import BankingKit
import SwiftUI

struct AccountsView: View {
    private let service: any BankingServiceProtocol
    private let storage: BankingStorage
    @Environment(AppSession.self) private var session
    @State private var model: AccountsModel
    @State private var isCreating = false

    init(service: any BankingServiceProtocol, storage: BankingStorage) {
        self.service = service
        self.storage = storage
        _model = State(initialValue: AccountsModel(service: service, storage: storage))
    }

    var body: some View {
        NavigationStack {
            List {
                if let problem = model.problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
                ForEach(model.accounts ?? []) { account in
                    NavigationLink(value: account) { AccountRow(account: account, balance: model.balances[account.id]) }
                }
            }
            .overlay {
                if model.accounts == nil, model.problem == nil {
                    ProgressView()
                } else if model.accounts?.isEmpty == true {
                    ContentUnavailableView {
                        Label("No accounts", systemImage: "creditcard")
                    } actions: {
                        Button("New account") { isCreating = true }
                    }
                }
            }
            .navigationTitle("Accounts")
            .navigationDestination(for: Account.self) {
                AccountView(account: $0, balance: model.balances[$0.id], service: service, storage: storage)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Sign out") { session.signOut() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("New account", systemImage: "plus") { isCreating = true }
                }
            }
            .refreshable { await model.load() }
            // Also runs when returning from an account, whose balance may have changed.
            .onAppear { Task { await model.load() } }
            .sheet(isPresented: $isCreating) {
                NewAccountView(service: service) { model.add($0) }
            }
        }
    }
}

private struct AccountRow: View {
    let account: Account
    let balance: Amount?

    var body: some View {
        LabeledContent {
            BalanceText(balance: balance).monospacedDigit()
        } label: {
            Text(account.owner)
            Text(account.currency)
        }
    }
}

struct NewAccountView: View {
    let service: any BankingServiceCommands
    let onCreate: (Account) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var owner = ""
    @State private var currency = Locale.current.currency?.identifier ?? "USD"
    @State private var isSending = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Owner", text: $owner)
                        .textContentType(.name)
                        .accessibilityIdentifier("owner")
                    Picker("Currency", selection: $currency) {
                        ForEach(Self.currencies, id: \.self) { code in
                            Text("\(code) – \(Locale.current.localizedString(forCurrencyCode: code) ?? code)").tag(code)
                        }
                    }
                    .pickerStyle(.navigationLink)
                } footer: {
                    if let problem { Text(problem).foregroundStyle(.red) }
                }
            }
            .disabled(isSending)
            .navigationTitle("New account")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isSending)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: create)
                        .disabled(isSending || owner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private static let currencies = Set(Locale.commonISOCurrencyCodes)
        .union([Locale.current.currency?.identifier ?? "USD"]).sorted()

    private func create() {
        isSending = true
        problem = nil
        Task {
            defer { isSending = false }
            do {
                onCreate(try await service.createAccount(owner: owner, currency: currency))
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
