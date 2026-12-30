import BankingKit
import SwiftUI

struct AccountsView: View {
    let service: BankingService
    @Environment(AppSession.self) private var session
    @State private var accounts: [Account]?
    @State private var problem: String?
    @State private var isCreating = false

    var body: some View {
        NavigationStack {
            List {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                }
                ForEach(accounts ?? []) { account in
                    NavigationLink(value: account) { AccountRow(account: account) }
                }
            }
            .overlay {
                if accounts == nil, problem == nil {
                    ProgressView()
                } else if accounts?.isEmpty == true {
                    ContentUnavailableView {
                        Label("No accounts", systemImage: "creditcard")
                    } actions: {
                        Button("New account") { isCreating = true }
                    }
                }
            }
            .navigationTitle("Accounts")
            .navigationDestination(for: Account.self) { AccountView(account: $0, service: service) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Sign out") { session.signOut() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("New account", systemImage: "plus") { isCreating = true }
                }
            }
            .refreshable { await load() }
            // Also runs when returning from an account, whose balance may have changed.
            .onAppear { Task { await load() } }
            .sheet(isPresented: $isCreating) {
                NewAccountView(service: service) { accounts = (accounts ?? []) + [$0] }
            }
        }
    }

    private func load() async {
        do {
            accounts = try await service.accounts()
            problem = nil
        } catch {
            if !error.isCancellation { problem = error.localizedDescription }
        }
    }
}

private struct AccountRow: View {
    let account: Account

    var body: some View {
        LabeledContent {
            Text(Money.format(account.balanceMinor, currency: account.currency)).monospacedDigit()
        } label: {
            Text(account.owner)
            Text(account.currency)
        }
    }
}

struct NewAccountView: View {
    let service: BankingService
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
