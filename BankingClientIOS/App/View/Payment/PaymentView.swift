import BankingAPI
import BankingKit
import SwiftUI

/// A deposit to, or a transfer from, `account`.
struct PaymentView: View {
    let account: Account
    let isTransfer: Bool
    private let service: any BankingServiceProtocol
    @State private var model: PaymentModel
    @State private var amount = ""
    @State private var recipients: [Account] = []
    /// Nil means an account that is not in the list, entered as an id.
    @State private var recipient: UUID?
    @State private var otherID = ""
    @Environment(\.dismiss) private var dismiss

    init(account: Account, isTransfer: Bool, service: any BankingServiceProtocol) {
        self.account = account
        self.isTransfer = isTransfer
        self.service = service
        _model = State(initialValue: PaymentModel(service: service))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(account.balance.currency) {
                        TextField("Amount", text: $amount)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("amount")
                    }
                    if isTransfer {
                        Picker("To", selection: $recipient) {
                            ForEach(recipients) { Text($0.owner).tag(UUID?.some($0.id)) }
                            Text("Another account").tag(UUID?.none)
                        }
                        if recipient == nil {
                            TextField("Account ID", text: $otherID)
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                        }
                    }
                } footer: {
                    if case .editing(let problem?) = model.state { Text(problem).foregroundStyle(.red) }
                }
                .disabled(!isEditing)

                if model.state == .unconfirmed {
                    Section {
                        Button("Try again") { Task { await model.retry() } }
                    } footer: {
                        Text("""
                            No answer from the server, so this payment may or may not have gone through. \
                            Trying again is safe: it will not be paid twice. If you close this instead, check the \
                            history before making the payment again.
                            """)
                    }
                }
            }
            .navigationTitle(isTransfer ? "Transfer" : "Deposit")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(!isEditing)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isEditing ? "Cancel" : "Close") { dismiss() }.disabled(model.state == .sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.state == .sending {
                        ProgressView()
                    } else {
                        Button(isTransfer ? "Send" : "Deposit") {
                            if let payment { Task { await model.send(payment) } }
                        }
                        .disabled(!isEditing || payment == nil)
                        .accessibilityIdentifier("confirm")
                    }
                }
            }
            .task { if isTransfer { await loadRecipients() } }
            .onChange(of: model.state) { _, state in
                if case .done = state { dismiss() }
            }
        }
    }

    private var isEditing: Bool {
        if case .editing = model.state { true } else { false }
    }

    /// Nil until the form is filled in correctly.
    private var payment: Payment? {
        guard let amount = Money.parse(amount, currency: account.balance.currency) else { return nil }
        guard isTransfer else { return .deposit(amountMinor: amount, to: account.id) }
        let id = recipient ?? UUID(uuidString: otherID.trimmingCharacters(in: .whitespacesAndNewlines))
        guard let id, id != account.id else { return nil }
        return .transfer(amountMinor: amount, from: account.id, to: id)
    }

    /// Without the list, the user can still enter an id.
    private func loadRecipients() async {
        let accounts = (try? await service.accounts()) ?? []
        recipients = accounts.filter { $0.id != account.id && $0.balance.currency == account.balance.currency }
        // Do not change the form under someone who has started typing an id.
        if otherID.isEmpty, isEditing { recipient = recipients.first?.id }
    }
}
