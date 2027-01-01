import BankingAPI
import BankingKit
import SwiftUI

/// Edits the category and note of one transaction.
struct MetadataView: View {
    private let currency: String
    private let onSave: (TransactionMetadata) -> Void
    @State private var model: MetadataModel
    @Environment(\.dismiss) private var dismiss

    init(
        transaction: BankingAPI.Transaction, currency: String, service: any BankingServiceProtocol,
        onSave: @escaping (TransactionMetadata) -> Void
    ) {
        self.currency = currency
        self.onSave = onSave
        _model = State(initialValue: MetadataModel(transaction: transaction, service: service))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { TransactionRow(transaction: model.transaction, currency: currency, showsMetadata: false) }
                switch model.state {
                case .loading:
                    ProgressView().frame(maxWidth: .infinity)
                case .failed(let problem):
                    Section {
                        Button("Try again") { Task { await model.load() } }
                    } footer: {
                        Text(problem).foregroundStyle(.red)
                    }
                case .editing, .saving, .saved:
                    fields
                }
            }
            .navigationTitle("Transaction")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(model.hasChanges)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(model.state == .saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.state == .saving {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await model.save() } }
                            .disabled(!model.canSave)
                            .accessibilityIdentifier("save")
                    }
                }
            }
            .task { await model.load() }
            .onChange(of: model.state) { _, state in
                if case .saved(let metadata) = state {
                    onSave(metadata)
                    dismiss()
                }
            }
        }
    }

    private var fields: some View {
        Section {
            TextField("Category", text: $model.category)
                .accessibilityIdentifier("category")
            TextField("Note", text: $model.note, axis: .vertical)
                .lineLimit(3...10)
                .accessibilityIdentifier("note")
        } header: {
            Text("Category and note")
        } footer: {
            if let problem { Text(problem).foregroundStyle(.red) } else { Text("Only you can see these.") }
        }
        .disabled(model.state == .saving)
    }

    private var problem: String? {
        if let problem = model.lengthProblem { return problem }
        if case .editing(let problem) = model.state { return problem }
        return nil
    }
}
