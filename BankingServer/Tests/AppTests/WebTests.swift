import Foundation
import Hummingbird
import HummingbirdTesting
import Testing

@testable import App

@Suite struct MoneyTests {
    @Test(arguments: [
        ("12.50", "USD", 1250), ("12.5", "USD", 1250), ("12", "USD", 1200), (" 0.01 ", "USD", 1),
        ("500", "JPY", 500), ("1.234", "KWD", 1234), ("90071992547409.91", "USD", 9_007_199_254_740_991),
    ] as [(String, String, Int64)])
    func parses(text: String, currency: String, expected: Int64) {
        #expect(Money.parse(text, currency: currency) == expected)
    }

    @Test(arguments: [
        ("", "USD"), ("0", "USD"), ("-5", "USD"), ("+5", "USD"), ("1.234", "USD"), ("1,000", "USD"), ("1.", "USD"),
        (".5", "USD"), ("1.2.3", "USD"), ("1e3", "USD"), ("٣", "USD"), ("5.0", "JPY"), ("5.", "JPY"),
        ("99999999999999999999", "USD"),
    ])
    func rejects(text: String, currency: String) {
        #expect(Money.parse(text, currency: currency) == nil)
    }

    @Test func formats() {
        #expect(Money.format(0, currency: "USD") == "0.00 USD")
        #expect(Money.format(5, currency: "USD") == "0.05 USD")
        #expect(Money.format(-123_456_789, currency: "USD") == "-1,234,567.89 USD")
        #expect(Money.format(1000, currency: "JPY", showPlus: true) == "+1,000 JPY")
        #expect(Money.format(1234, currency: "KWD") == "1.234 KWD")
    }
}

@Suite struct WebTests {
    struct Browser {
        let client: SignedInClient

        func get(_ path: String) async throws -> (status: HTTPResponse.Status, html: String) {
            let response = try await client.execute(uri: path, method: .get)
            return (response.status, String(buffer: response.body))
        }

        func post(
            _ path: String,
            _ form: String,
            headers: HTTPFields = [:]
        ) async throws -> (status: HTTPResponse.Status, html: String, location: String?) {
            // A real page has a new key in each form.
            let isPayment = path.hasSuffix("/deposits") || path.hasSuffix("/transfers")
            let form = isPayment && !form.contains("key=") ? "\(form)&key=\(UUID())" : form
            var headers = headers
            headers[.contentType] = "application/x-www-form-urlencoded"
            let response = try await client.execute(
                uri: path, method: .post, headers: headers, body: ByteBuffer(string: form))
            return (response.status, String(buffer: response.body), response.headers[.location])
        }

        /// Creates an account and returns its page path.
        func account(_ owner: String, _ currency: String = "USD") async throws -> String {
            let response = try await post("/accounts", "owner=\(owner)&currency=\(currency)")
            #expect(response.status == .seeOther)
            return String(try #require(response.location).prefix { $0 != "?" })
        }
    }

    private func withBrowser(_ body: @escaping @Sendable (Browser) async throws -> Void) async throws {
        let app = try await testApplication()
        try await app.test(.router) { try await body(Browser(client: SignedInClient($0))) }
    }

    private func id(_ path: String) -> String { String(path.split(separator: "/").last!) }

    @Test func depositAndTransfer() async throws {
        try await withBrowser { browser in
            let anna = try await browser.account("Anna")
            let ben = try await browser.account("Ben")

            let deposit = try await browser.post("\(anna)/deposits", "amount=1000.50")
            #expect(deposit.status == .seeOther)
            #expect(deposit.location == "\(anna)?done=deposit")

            let transfer = try await browser.post("\(anna)/transfers", "to=\(id(ben))&amount=0.50")
            #expect(transfer.status == .seeOther)

            let annaPage = try await browser.get("\(anna)?done=transfer").html
            #expect(annaPage.contains(#"aria-live="polite">1,000.00 USD</p>"#))
            #expect(annaPage.contains("Transfer to Ben"))
            #expect(annaPage.contains("-0.50 USD"))
            #expect(annaPage.contains("Transfer complete."))
            let benPage = try await browser.get(ben).html
            #expect(benPage.contains("Transfer from Anna"))
            #expect(benPage.contains("+0.50 USD"))
            let list = try await browser.get("/accounts").html
            #expect(list.contains("1,000.00 USD"))
        }
    }

    @Test func errorsKeepWhatWasTyped() async throws {
        try await withBrowser { browser in
            let anna = try await browser.account("Anna")
            let ben = try await browser.account("Ben")

            let tooMuch = try await browser.post("\(anna)/transfers", "to=\(id(ben))&amount=5.00")
            #expect(tooMuch.status == .conflict)
            #expect(tooMuch.html.contains("Insufficient funds"))
            #expect(tooMuch.html.contains(#"value="5.00""#))
            #expect(tooMuch.html.contains(#"name="to" value="\#(id(ben))""#))

            let badAmount = try await browser.post("\(anna)/deposits", "amount=1%2C000")
            #expect(badAmount.status == .badRequest)
            #expect(badAmount.html.contains("without commas"))

            let badAccount = try await browser.post("/accounts", "owner=Anna&currency=dollars")
            #expect(badAccount.status == .badRequest)
            #expect(badAccount.html.contains("three-letter code"))

            let incomplete = try await browser.post("\(anna)/deposits", "")
            #expect(incomplete.status == .badRequest)
        }
    }

    @Test func onlySameCurrencyAccountsAreSuggested() async throws {
        try await withBrowser { browser in
            let anna = try await browser.account("Anna")
            let euro = try await browser.account("Eva", "EUR")
            let ben = try await browser.account("Ben")
            let page = try await browser.get(anna).html
            #expect(!page.contains(id(euro)))
            #expect(page.contains(id(ben)))
        }
    }

    @Test func ownerIsEscaped() async throws {
        try await withBrowser { browser in
            let path = try await browser.account("%22%3E%3Cimg%20src%3Dx%3E")
            for page in [path, "/accounts"] {
                let html = try await browser.get(page).html
                #expect(!html.contains("<img"))
                #expect(html.contains("&lt;img"))
            }
            let invalid = try await browser.post("/accounts", "owner=%22%3E%3Cimg%3E&currency=x")
            #expect(!invalid.html.contains("<img"))
            #expect(!invalid.html.contains(#"value="">"#))
        }
    }

    @Test func otherSitesCannotSubmitForms() async throws {
        try await withBrowser { browser in
            let anna = try await browser.account("Anna")
            func fetchSite(_ value: String) -> HTTPFields {
                var headers = HTTPFields()
                headers[.init("Sec-Fetch-Site")!] = value
                return headers
            }
            for headers: HTTPFields in [fetchSite("cross-site"), [.origin: "https://evil.example"], [.origin: "null"]] {
                let response = try await browser.post("\(anna)/deposits", "amount=5", headers: headers)
                #expect(response.status == .forbidden)
            }
            let own = try await browser.post("\(anna)/deposits", "amount=5", headers: fetchSite("same-origin"))
            #expect(own.status == .seeOther)
        }
    }

    @Test func historyIsPaged() async throws {
        try await withBrowser { browser in
            let anna = try await browser.account("Anna")
            for _ in 0..<26 { _ = try await browser.post("\(anna)/deposits", "amount=1") }
            let first = try await browser.get(anna).html
            let link = try #require(first.firstMatch(of: /\?before=\d+/)).output
            #expect(first.contains("26.00 USD</td>"))
            let second = try await browser.get("\(anna)\(link)").html
            #expect(second.contains(#"<td class="number">1.00 USD</td>"#))
            #expect(!second.contains("Older transactions"))
        }
    }

    /// The edit page of the newest transaction shown.
    private func editPath(_ html: String) throws -> String {
        String(try #require(html.firstMatch(of: /href="(\/accounts\/[^"]+\/transactions\/[^"]+)"/)).output.1)
    }

    @Test func categoryAndNoteAreEdited() async throws {
        try await withBrowser { browser in
            let anna = try await browser.account("Anna")
            _ = try await browser.post("\(anna)/deposits", "amount=5")
            let path = try editPath(try await browser.get(anna).html)
            #expect(try await browser.get(path).html.contains("Deposit, +5.00 USD"))

            let saved = try await browser.post(path, "category=Food&note=one%0D%0A%3Cb%3Etwo")
            #expect(saved.status == .seeOther)
            #expect(saved.location == "\(anna)?done=metadata")
            let page = try await browser.get(try #require(saved.location)).html
            #expect(page.contains("Category and note saved."))
            #expect(page.contains("<strong>Food</strong>"))
            #expect(page.contains("one\n&lt;b&gt;two</div>"))
            let form = try await browser.get(path).html
            #expect(form.contains(#"value="Food""#))
            #expect(form.contains(">one\n&lt;b&gt;two</textarea>"))

            #expect(try await browser.post(path, "category=&note=").status == .seeOther)
            #expect(try await !browser.get(anna).html.contains("Food"))
        }
    }

    @Test func invalidCategoryKeepsWhatWasTyped() async throws {
        try await withBrowser { browser in
            let anna = try await browser.account("Anna")
            _ = try await browser.post("\(anna)/deposits", "amount=5")
            let path = try editPath(try await browser.get(anna).html)
            let long = String(repeating: "a", count: 51)
            let page = try await browser.post(path, "category=\(long)&note=Lunch")
            #expect(page.status == .badRequest)
            #expect(page.html.contains("category must be at most 50 characters"))
            #expect(page.html.contains(long))
            #expect(page.html.contains(">Lunch</textarea>"))
        }
    }

    @Test func editingReturnsToTheSamePageOfHistory() async throws {
        try await withBrowser { browser in
            let anna = try await browser.account("Anna")
            for _ in 0..<26 { _ = try await browser.post("\(anna)/deposits", "amount=1") }
            let link = try #require(try await browser.get(anna).html.firstMatch(of: /\?before=(\d+)/)).output
            let path = try editPath(try await browser.get("\(anna)\(link.0)").html)
            #expect(path.hasSuffix(link.0))
            #expect(try await browser.get(path).html.contains(#"name="before" value="\#(link.1)""#))
            let saved = try await browser.post(path, "category=Food&note=&before=\(link.1)")
            #expect(saved.location == "\(anna)\(link.0)&done=metadata")
        }
    }

    @Test func othersTransactionsCannotBeEdited() async throws {
        try await testApplication().test(.router) { client in
            let anna = Browser(client: try await SignedInClient(client))
            let eve = Browser(client: try await SignedInClient(client, email: "eve@example.com"))
            let annas = try await anna.account("Anna")
            let eves = try await eve.account("Eve")
            _ = try await anna.post("\(annas)/deposits", "amount=5")
            let path = try editPath(try await anna.get(annas).html)
            for path in [path, "\(eves)/transactions/\(id(path))", "\(eves)/transactions/nope"] {
                #expect(try await eve.get(path).status == .notFound)
                #expect(try await eve.post(path, "category=Stolen&note=").status == .notFound)
            }
            #expect(try await !anna.get(annas).html.contains("Stolen"))
        }
    }

    @Test func unknownAccountShowsErrorPage() async throws {
        try await withBrowser { browser in
            for path in ["/accounts/\(UUID())", "/accounts/nope"] {
                let page = try await browser.get(path)
                #expect(page.status == .notFound)
                #expect(page.html.contains("This account does not exist."))
            }
        }
    }
}
