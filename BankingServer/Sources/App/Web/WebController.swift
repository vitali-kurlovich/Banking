import FluentKit
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdFluent
import Mustache

/// HTML pages for viewing accounts and moving money. All balance changes go through `Ledger`.
struct WebController: Sendable {
    private static let pageSize = 25

    let templates: MustacheLibrary
    let auth: AuthService
    let cookie: SessionCookie
    let fluent: Fluent
    let ledger: Ledger
    /// Nil if they are turned off. The account page then has no form for them.
    let mockTransactions: MockTransactions?

    func addRoutes(to group: RouterGroup<AppRequestContext>) {
        group.group("accounts")
            .add(middleware: RequireLoginMiddleware())
            .get(use: accounts)
            .post(use: createAccount)
            .get(":id", use: account)
            .get(":id/events", use: events)
            .post(":id/deposits", use: deposit)
            .post(":id/transfers", use: transfer)
            .post(":id/mock-transactions", use: makeMockTransactions)
            .get(":id/transactions/:transactionId", use: metadata)
            .post(":id/transactions/:transactionId", use: saveMetadata)
    }

    // MARK: - Accounts list

    @Sendable func accounts(_ request: Request, context: AppRequestContext) async throws -> HTML {
        try await accountsPage(context.requireUser())
    }

    @Sendable func createAccount(_ request: Request, context: AppRequestContext) async throws -> Response {
        let user = try context.requireUser()
        let form = try await request.decodeForm(AccountForm.self, context: context)
        do {
            let account = try Components.Schemas.CreateAccount(
                owner: form.owner,
                currency: form.currency.trimmingCharacters(in: .whitespaces).uppercased()
            ).validated(for: user)
            try await account.create(on: fluent.db())
            ledger.changes.notify(user.id)
            return .redirect(to: "/accounts/\(try account.requireID())?done=account", type: .normal)
        } catch let error as HTTPError where error.status.code < 500 {
            return try await accountsPage(user, form: form, error: error).response(from: request, context: context)
        }
    }

    private func accountsPage(
        _ user: CurrentUser,
        form: AccountForm? = nil,
        error: HTTPError? = nil
    ) async throws -> HTML {
        let accounts = try await Account.all(ownedBy: user.id, on: fluent.db())
        let page = AccountsPage(
            accounts: try accounts.map {
                .init(
                    id: try $0.requireID().uuidString,
                    owner: $0.owner,
                    balance: Money.format($0.balanceMinor, currency: $0.currency)
                )
            },
            owner: form?.owner ?? "",
            currency: form?.currency ?? "USD",
            error: error?.body,
            userEmail: user.email
        )
        return try templates.page("accounts", page, status: error?.status ?? .ok)
    }

    // MARK: - One account

    @Sendable func account(_ request: Request, context: AppRequestContext) async throws -> HTML {
        let notice: String? =
            switch request.uri.queryParameters["done"] {
            case "account": "Account created."
            case "deposit": "Deposit complete."
            case "transfer": "Transfer complete."
            case "mock": "Mock transactions added."
            case "metadata": "Category and note saved."
            case "repeat": "This payment was already made, so it was not sent again."
            default: nil
            }
        let before = request.uri.queryParameters["before"].flatMap { Int($0) }
        return try await accountPage(try await findAccount(context), context, before: before, notice: notice)
    }

    /// Keeps an open account page up to date. Sends the same events as the API.
    @Sendable func events(_ request: Request, context: AppRequestContext) async throws -> Response {
        let account = try await findAccount(context)
        guard let token = cookie.token(in: request) else {
            throw HTTPError(.unauthorized, message: "Sign in to continue")
        }
        // Browsers send the header when they reconnect; the page sets the parameter for its first connection.
        let after = request.headers[.lastEventID].flatMap { Int($0) }
            ?? request.uri.queryParameters["after"].flatMap { Int($0) }
        let events = AccountEvents(
            accountID: try account.requireID(),
            fluent: fluent,
            changes: ledger.changes,
            after: after,
            isAuthorized: { [auth] in try await auth.user(forToken: token) != nil }
        )
        return Response(
            status: .ok,
            headers: AccountEvents.headers,
            body: .init(asyncSequence: events.map { ByteBuffer(bytes: $0) })
        )
    }

    @Sendable func deposit(_ request: Request, context: AppRequestContext) async throws -> Response {
        let account = try await findAccount(context)
        let form = try await request.decodeForm(DepositForm.self, context: context)
        do {
            let payment = try await ledger.deposit(
                try amount(form.amount, account),
                to: try account.requireID(),
                key: PaymentKey(form.key, user: context.requireUser())
            )
            let done = payment.isRepeat ? "repeat" : "deposit"
            return .redirect(to: "/accounts/\(try account.requireID())?done=\(done)", type: .normal)
        } catch let error as HTTPError where error.status.code < 500 {
            return try await accountPage(account, context, deposit: form, depositError: error)
                .response(from: request, context: context)
        }
    }

    @Sendable func transfer(_ request: Request, context: AppRequestContext) async throws -> Response {
        let account = try await findAccount(context)
        let form = try await request.decodeForm(TransferForm.self, context: context)
        do {
            guard let recipient = UUID(uuidString: form.to.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw HTTPError(.badRequest, message: "Choose an account or enter a full account ID")
            }
            let payment = try await ledger.transfer(
                try amount(form.amount, account),
                from: try account.requireID(),
                to: recipient,
                key: PaymentKey(form.key, user: context.requireUser())
            )
            let done = payment.isRepeat ? "repeat" : "transfer"
            return .redirect(to: "/accounts/\(try account.requireID())?done=\(done)", type: .normal)
        } catch let error as HTTPError where error.status.code < 500 {
            return try await accountPage(account, context, transfer: form, transferError: error)
                .response(from: request, context: context)
        }
    }

    @Sendable func makeMockTransactions(_ request: Request, context: AppRequestContext) async throws -> Response {
        guard let mockTransactions else { throw HTTPError(.notFound, message: "Mock transactions are turned off.") }
        let account = try await findAccount(context)
        let form = try await request.decodeForm(MockForm.self, context: context)
        do {
            let count = Int(form.count.trimmingCharacters(in: .whitespaces))
            guard let count, (1...MockTransactions.maxCount).contains(count) else {
                throw HTTPError(
                    .badRequest, message: "Enter a whole number from 1 to \(MockTransactions.maxCount)")
            }
            _ = try await mockTransactions.make(count, in: account, of: context.requireUser())
            return .redirect(to: "/accounts/\(try account.requireID())?done=mock", type: .normal)
        } catch let error as HTTPError where error.status.code < 500 {
            // Read again, because payments made before the error have changed the balance.
            return try await accountPage(try await findAccount(context), context, mock: form, mockError: error)
                .response(from: request, context: context)
        }
    }

    private func accountPage(
        _ account: Account,
        _ context: AppRequestContext,
        before: Int? = nil,
        notice: String? = nil,
        deposit: DepositForm? = nil,
        depositError: HTTPError? = nil,
        transfer: TransferForm? = nil,
        transferError: HTTPError? = nil,
        mock: MockForm? = nil,
        mockError: HTTPError? = nil
    ) async throws -> HTML {
        let id = try account.requireID()
        let currency = account.currency
        let user = try context.requireUser()
        // One extra row shows whether there is another page.
        let history = try await ledger.history(of: id, limit: Self.pageSize + 1, before: before)
        let shown = history.prefix(Self.pageSize)

        let ownAccounts = try await Account.query(on: fluent.db())
            .filter(\.$userID == user.id)
            .filter(\.$currency == currency)
            .filter(\.$id != id)
            .sort(\.$owner)
            .all()
        let names = try await counterpartyNames(shown)
        let metadataByID = try await TransactionMetadata.find(for: shown, on: fluent.db())

        let decimals = Money.decimals(for: currency)
        let page = AccountPage(
            id: id.uuidString,
            owner: account.owner,
            currency: currency,
            balance: Money.format(account.balanceMinor, currency: currency),
            amountExample: decimals == 0 ? "10" : "10." + String(repeating: "0", count: decimals),
            notice: notice,
            depositKey: UUID().uuidString,
            transferKey: UUID().uuidString,
            depositAmount: deposit?.amount ?? "",
            depositError: depositError?.body,
            transferTo: transfer?.to ?? "",
            transferAmount: transfer?.amount ?? "",
            transferError: transferError?.body,
            mock: mockTransactions.map { _ in
                .init(count: mock?.count ?? "20", maxCount: String(MockTransactions.maxCount), error: mockError?.body)
            },
            ownAccounts: try ownAccounts.map { .init(id: try $0.requireID().uuidString, owner: $0.owner) },
            transactions: try shown.map { transaction in
                let transactionID = try transaction.requireID()
                let metadata = metadataByID[transactionID]
                return .init(
                    editPath: "/accounts/\(id)/transactions/\(transactionID)" + (before.map { "?before=\($0)" } ?? ""),
                    date: transaction.createdAt.map(Self.format) ?? "",
                    description: Self.describe(transaction, names),
                    category: metadata?.category.nilIfEmpty,
                    note: metadata?.note.nilIfEmpty,
                    amount: Money.format(transaction.amountMinor, currency: currency, showPlus: true),
                    incoming: transaction.amountMinor > 0,
                    balance: Money.format(transaction.balanceAfterMinor, currency: currency)
                )
            },
            newest: before == nil ? String(try history.first?.requireID() ?? 0) : nil,
            older: history.count > Self.pageSize ? try shown.last.map { String(try $0.requireID()) } : nil,
            userEmail: user.email
        )
        return try templates.page("account", page, status: (depositError ?? transferError ?? mockError)?.status ?? .ok)
    }

    // MARK: - Category and note

    @Sendable func metadata(_ request: Request, context: AppRequestContext) async throws -> HTML {
        let account = try await findAccount(context)
        let transaction = try await findTransaction(context, in: account)
        let saved = try await TransactionMetadata.find(transactionID: transaction.requireID(), on: fluent.db())
        let form = MetadataForm(
            category: saved?.category ?? "",
            note: saved?.note ?? "",
            before: request.uri.queryParameters["before"].flatMap { Int($0) }
        )
        return try await metadataPage(account, transaction, context, form: form)
    }

    @Sendable func saveMetadata(_ request: Request, context: AppRequestContext) async throws -> Response {
        let account = try await findAccount(context)
        let transaction = try await findTransaction(context, in: account)
        let form = try await request.decodeForm(MetadataForm.self, context: context)
        do {
            let metadata = try Components.Schemas.SetTransactionMetadata(
                category: form.category,
                // Browsers send line breaks as CRLF.
                note: form.note.replacing("\r\n", with: "\n")
            ).validated(for: transaction)
            try await metadata.save(replacingOn: fluent.db())
            ledger.changes.notify(try account.requireID())
            let page = form.before.map { "before=\($0)&" } ?? ""
            return .redirect(to: "/accounts/\(try account.requireID())?\(page)done=metadata", type: .normal)
        } catch let error as HTTPError where error.status.code < 500 {
            return try await metadataPage(account, transaction, context, form: form, error: error)
                .response(from: request, context: context)
        }
    }

    private func metadataPage(
        _ account: Account,
        _ transaction: AccountTransaction,
        _ context: AppRequestContext,
        form: MetadataForm,
        error: HTTPError? = nil
    ) async throws -> HTML {
        let accountPath = "/accounts/\(try account.requireID())"
        let page = MetadataPage(
            action: "\(accountPath)/transactions/\(try transaction.requireID())",
            back: accountPath + (form.before.map { "?before=\($0)" } ?? ""),
            description: Self.describe(transaction, try await counterpartyNames([transaction])),
            amount: Money.format(transaction.amountMinor, currency: account.currency, showPlus: true),
            date: transaction.createdAt.map(Self.format) ?? "",
            category: form.category,
            note: form.note,
            before: form.before.map { String($0) },
            error: error?.body,
            userEmail: try context.requireUser().email
        )
        return try templates.page("transaction", page, status: error?.status ?? .ok)
    }

    // MARK: - Helpers

    private func findTransaction(_ context: AppRequestContext, in account: Account) async throws -> AccountTransaction {
        guard let id = context.parameters.get("transactionId", as: Int.self),
            let transaction = try await AccountTransaction.find(id, in: account.requireID(), on: fluent.db())
        else {
            throw HTTPError(.notFound, message: "This transaction does not exist.")
        }
        return transaction
    }

    /// Owners of the other accounts in these transactions, by account id.
    private func counterpartyNames(_ transactions: some Sequence<AccountTransaction>) async throws -> [UUID: String] {
        let accounts = try await Account.query(on: fluent.db())
            .filter(\.$id ~~ Set(transactions.compactMap(\.counterpartyID)))
            .all()
        return Dictionary(uniqueKeysWithValues: try accounts.map { (try $0.requireID(), $0.owner) })
    }

    private static func describe(_ transaction: AccountTransaction, _ names: [UUID: String]) -> String {
        let other = transaction.counterpartyID.flatMap { names[$0] } ?? "another account"
        return switch transaction.kind {
        case .deposit: "Deposit"
        case .transferOut: "Transfer to \(other)"
        case .transferIn: "Transfer from \(other)"
        }
    }

    private func findAccount(_ context: AppRequestContext) async throws -> Account {
        let user = try context.requireUser()
        guard let id = context.parameters.get("id", as: UUID.self),
            let account = try await Account.find(id, ownedBy: user, on: fluent.db())
        else {
            throw HTTPError(.notFound, message: "This account does not exist.")
        }
        return account
    }

    private func amount(_ text: String, _ account: Account) throws -> Int64 {
        guard let amount = Money.parse(text, currency: account.currency) else {
            let decimals = Money.decimals(for: account.currency)
            let rule = decimals == 0 ? "a whole number" : "a number with up to \(decimals) decimals"
            throw HTTPError(.badRequest, message: "Enter an amount above zero as \(rule), without commas")
        }
        return amount
    }

    /// For example `2026-12-30 10:07 UTC`.
    private static func format(_ date: Date) -> String {
        date.formatted(.iso8601).prefix(16).replacing("T", with: " ") + " UTC"
    }
}

// MARK: - Forms

struct AccountForm: Decodable {
    let owner: String
    let currency: String
}

struct DepositForm: Decodable {
    let key: String
    let amount: String
}

struct TransferForm: Decodable {
    let key: String
    let to: String
    let amount: String
}

struct MockForm: Decodable {
    let count: String
}

struct MetadataForm: Decodable {
    let category: String
    let note: String
    /// The page of the history to return to.
    let before: Int?
}

// MARK: - Page models

struct AccountsPage {
    struct Row {
        let id: String
        let owner: String
        let balance: String
    }

    let accounts: [Row]
    let owner: String
    let currency: String
    let error: String?
    let userEmail: String?
}

struct AccountPage {
    struct OwnAccount {
        let id: String
        let owner: String
    }

    struct Mock {
        let count: String
        let maxCount: String
        let error: String?
    }

    struct Row {
        let editPath: String
        let date: String
        let description: String
        let category: String?
        let note: String?
        let amount: String
        let incoming: Bool
        let balance: String
    }

    let id: String
    let owner: String
    let currency: String
    let balance: String
    let amountExample: String
    let notice: String?
    /// New for every page, so each form can pay only once however often it is sent.
    let depositKey: String
    let transferKey: String
    let depositAmount: String
    let depositError: String?
    let transferTo: String
    let transferAmount: String
    let transferError: String?
    /// Nil hides the form for mock transactions.
    let mock: Mock?
    /// The user's other accounts in the same currency, offered as suggestions.
    let ownAccounts: [OwnAccount]
    let transactions: [Row]
    /// Id of the latest transaction shown, or nil on older pages. Live updates continue from here.
    let newest: String?
    /// Id to continue from, when there are older transactions.
    let older: String?
    let userEmail: String?
}

struct MetadataPage {
    let action: String
    let back: String
    let description: String
    let amount: String
    let date: String
    let category: String
    let note: String
    let before: String?
    let error: String?
    let userEmail: String?
}

extension HTTPField.Name {
    static let lastEventID = Self("Last-Event-ID")!
}
