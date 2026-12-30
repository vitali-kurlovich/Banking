import FluentKit
import Foundation
import Hummingbird
import HummingbirdFluent
import Mustache

/// HTML pages for viewing accounts and moving money. All balance changes go through `Ledger`.
struct WebController: Sendable {
    private static let pageSize = 25

    let templates: MustacheLibrary
    let fluent: Fluent
    let ledger: Ledger

    func addRoutes(to router: Router<AppRequestContext>) {
        router.group("accounts")
            .add(middleware: ErrorPageMiddleware(templates: templates))
            .add(middleware: SameOriginMiddleware())
            .get(use: accounts)
            .post(use: createAccount)
            .get(":id", use: account)
            .post(":id/deposits", use: deposit)
            .post(":id/transfers", use: transfer)
    }

    // MARK: - Accounts list

    @Sendable func accounts(_ request: Request, context: AppRequestContext) async throws -> HTML {
        try await accountsPage()
    }

    @Sendable func createAccount(_ request: Request, context: AppRequestContext) async throws -> Response {
        let form = try await decode(AccountForm.self, request, context)
        do {
            let account = try Components.Schemas.CreateAccount(
                owner: form.owner,
                currency: form.currency.trimmingCharacters(in: .whitespaces).uppercased()
            ).validated()
            try await account.create(on: fluent.db())
            return .redirect(to: "/accounts/\(try account.requireID())?done=account", type: .normal)
        } catch let error as HTTPError where error.status.code < 500 {
            return try await accountsPage(form: form, error: error).response(from: request, context: context)
        }
    }

    private func accountsPage(form: AccountForm? = nil, error: HTTPError? = nil) async throws -> HTML {
        let accounts = try await Account.query(on: fluent.db()).sort(\.$createdAt).all()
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
            error: error?.body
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
            default: nil
            }
        let before = request.uri.queryParameters["before"].flatMap { Int($0) }
        return try await accountPage(try await findAccount(context), before: before, notice: notice)
    }

    @Sendable func deposit(_ request: Request, context: AppRequestContext) async throws -> Response {
        let account = try await findAccount(context)
        let form = try await decode(DepositForm.self, request, context)
        do {
            _ = try await ledger.deposit(try amount(form.amount, account), to: try account.requireID())
            return .redirect(to: "/accounts/\(try account.requireID())?done=deposit", type: .normal)
        } catch let error as HTTPError where error.status.code < 500 {
            return try await accountPage(account, deposit: form, depositError: error)
                .response(from: request, context: context)
        }
    }

    @Sendable func transfer(_ request: Request, context: AppRequestContext) async throws -> Response {
        let account = try await findAccount(context)
        let form = try await decode(TransferForm.self, request, context)
        do {
            guard let recipient = UUID(uuidString: form.to) else {
                throw HTTPError(.badRequest, message: "Choose an account to transfer to")
            }
            _ = try await ledger.transfer(try amount(form.amount, account), from: try account.requireID(), to: recipient)
            return .redirect(to: "/accounts/\(try account.requireID())?done=transfer", type: .normal)
        } catch let error as HTTPError where error.status.code < 500 {
            return try await accountPage(account, transfer: form, transferError: error)
                .response(from: request, context: context)
        }
    }

    private func accountPage(
        _ account: Account,
        before: Int? = nil,
        notice: String? = nil,
        deposit: DepositForm? = nil,
        depositError: HTTPError? = nil,
        transfer: TransferForm? = nil,
        transferError: HTTPError? = nil
    ) async throws -> HTML {
        let id = try account.requireID()
        let currency = account.currency
        let others = try await Account.query(on: fluent.db()).filter(\.$id != id).sort(\.$owner).all()
        let names = Dictionary(uniqueKeysWithValues: try others.map { (try $0.requireID(), $0.owner) })
        // One extra row shows whether there is another page.
        let history = try await ledger.history(of: id, limit: Self.pageSize + 1, before: before)
        let shown = history.prefix(Self.pageSize)

        let decimals = Money.decimals(for: currency)
        let page = AccountPage(
            id: id.uuidString,
            owner: account.owner,
            currency: currency,
            balance: Money.format(account.balanceMinor, currency: currency),
            amountExample: decimals == 0 ? "10" : "10." + String(repeating: "0", count: decimals),
            notice: notice,
            depositAmount: deposit?.amount ?? "",
            depositError: depositError?.body,
            transferAmount: transfer?.amount ?? "",
            transferError: transferError?.body,
            recipients: try others.filter { $0.currency == currency }.map {
                let recipientID = try $0.requireID().uuidString
                return .init(
                    id: recipientID,
                    // Owners can share a name, so part of the id tells them apart.
                    label: "\($0.owner) (\(recipientID.prefix(8)))",
                    selected: recipientID == transfer?.to
                )
            },
            transactions: shown.map { transaction in
                let other = transaction.counterpartyID.flatMap { names[$0] } ?? "another account"
                let description = switch transaction.kind {
                    case .deposit: "Deposit"
                    case .transferOut: "Transfer to \(other)"
                    case .transferIn: "Transfer from \(other)"
                    }
                return .init(
                    date: transaction.createdAt.map(Self.format) ?? "",
                    description: description,
                    amount: Money.format(transaction.amountMinor, currency: currency, showPlus: true),
                    incoming: transaction.amountMinor > 0,
                    balance: Money.format(transaction.balanceAfterMinor, currency: currency)
                )
            },
            older: history.count > Self.pageSize ? try shown.last.map { String(try $0.requireID()) } : nil
        )
        return try templates.page("account", page, status: (depositError ?? transferError)?.status ?? .ok)
    }

    // MARK: - Helpers

    private func findAccount(_ context: AppRequestContext) async throws -> Account {
        guard let id = context.parameters.get("id", as: UUID.self),
            let account = try await Account.find(id, on: fluent.db())
        else {
            throw HTTPError(.notFound, message: "This account does not exist.")
        }
        return account
    }

    private func decode<Form: Decodable>(
        _ type: Form.Type,
        _ request: Request,
        _ context: AppRequestContext
    ) async throws -> Form {
        do {
            return try await URLEncodedFormDecoder().decode(type, from: request, context: context)
        } catch is DecodingError {
            throw HTTPError(.badRequest, message: "The form is incomplete.")
        }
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
    let amount: String
}

struct TransferForm: Decodable {
    let to: String
    let amount: String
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
}

struct AccountPage {
    struct Recipient {
        let id: String
        let label: String
        let selected: Bool
    }

    struct Row {
        let date: String
        let description: String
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
    let depositAmount: String
    let depositError: String?
    let transferAmount: String
    let transferError: String?
    let recipients: [Recipient]
    let transactions: [Row]
    /// Id to continue from, when there are older transactions.
    let older: String?
}
