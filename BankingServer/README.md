# Banking

Run all commands from this folder (`BankingServer`).

HTTP server built with [Hummingbird 2](https://github.com/hummingbird-project/hummingbird).

```sh
swift run App                                  # http://127.0.0.1:8080
swift run App --hostname 0.0.0.0 --port 9000 --log-level debug
swift test
```

| Method | Path                             | Response                          |
| ------ | -------------------------------- | --------------------------------- |
| GET    | `/`                              | HTML home page                    |
| GET    | `/login`, `/register`            | Sign in or create a user          |
| GET    | `/accounts`                      | Accounts page                     |
| GET    | `/accounts/:id`                  | Deposit, transfer and history     |
| GET    | `/accounts/:id/transactions/:transactionId` | Edit a transaction's category and note |
| GET    | `/docs`                          | API documentation (Swagger UI)    |
| GET    | `/openapi.yaml`                  | This API as an OpenAPI document   |
| GET    | `/health`                        | `{"status":"ok"}`                 |
| POST   | `/api/register`, `/api/login`    | Returns a JWT and refresh token   |
| POST   | `/api/refresh`                   | Swaps a refresh token for new ones |
| POST   | `/api/logout`                    | Cancels both tokens               |
| GET    | `/api/accounts`                  | Your accounts                     |
| POST   | `/api/accounts`                  | Creates an account                |
| GET    | `/api/accounts/balances`         | Balances of your accounts         |
| GET    | `/api/accounts/events`           | Live list of accounts and balances |
| GET    | `/api/accounts/:id`              | One account                       |
| GET    | `/api/accounts/:id/balance`      | Balance of one account            |
| POST   | `/api/accounts/:id/deposits`     | Adds money to an account          |
| POST   | `/api/transfers`                 | Moves money between two accounts  |
| POST   | `/api/accounts/:id/mock-transactions` | Adds random transactions, for testing |
| GET    | `/api/accounts/:id/transactions` | Account history, newest first     |
| GET    | `/api/accounts/:id/metadata?lastUpdate=` | All categories and notes, or those saved since a time |
| GET    | `/api/accounts/:id/transactions/:transactionId/metadata` | A transaction's category and note |
| PUT    | `/api/accounts/:id/transactions/:transactionId/metadata` | Sets the category and note |
| GET    | `/api/accounts/:id/events`       | Live balance and transactions     |

Everything under `/api` except register, login and refresh needs a token:

```sh
curl -X POST localhost:8080/api/register -H 'Content-Type: application/json' -d '{"email":"anna@example.com","password":"a long password"}'
TOKEN=...   # "token" from the response
```

```sh
curl -X POST localhost:8080/api/accounts -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{"owner":"Anna","currency":"USD"}'
curl -X POST localhost:8080/api/accounts/$ID/deposits -H "Authorization: Bearer $TOKEN" -H "Idempotency-Key: $(uuidgen)" -H 'Content-Type: application/json' -d '{"amountMinor":1000}'
curl -X POST localhost:8080/api/transfers -H "Authorization: Bearer $TOKEN" -H "Idempotency-Key: $(uuidgen)" -H 'Content-Type: application/json' -d "{\"fromAccountId\":\"$ID\",\"toAccountId\":\"$OTHER\",\"amountMinor\":300}"
curl "localhost:8080/api/accounts/$ID/transactions?limit=20" -H "Authorization: Bearer $TOKEN"
```

Amounts are whole numbers in the smallest currency unit (cents for USD). Transfers need enough money and
matching currencies, otherwise they return 409 and change nothing. History returns 50 rows by default
(`limit` up to 100); pass the last `id` you received as `before` to get the next page.

Deposits and transfers need an `Idempotency-Key` header: a new unique value for each payment, such as a UUID. If a
request fails without a response, repeat it with the **same** key. The server then returns the original result with
`Idempotency-Replayed: true` and moves no money. Create the key before the first attempt, not for each attempt.
A refused payment does not use up its key. Reusing a key for a different payment returns 422.

Change balances only through `Sources/App/Transactions/Ledger.swift`, which keeps them in step with the history.

HTML pages are added in `Sources/App/Web/WebController.swift`; API routes start in the OpenAPI document.

## Mock transactions

To fill an account with random deposits and transfers, start the server with `--mock-transactions`. The account page then
has a form for it, and the API this request. Without the option, the form is hidden and the request returns 404.

```sh
swift run App --mock-transactions --database test.sqlite
curl -X POST localhost:8080/api/accounts/$ID/mock-transactions -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{"count":20}'
```

Each request makes up to 100. Transfers go only between your own accounts with the same currency, so with one account
there are only deposits. They are ordinary transactions and cannot be removed, so use a separate database.

## Slow responses

To see how a client behaves on a slow connection, hold back every response by up to 60 seconds:

```sh
swift run App --response-delay 1.5
```

Requests are still handled at once, so a payment is made even if the client stops waiting for the answer. Live streams
start late, but their events are not delayed.

## Live updates

`/api/accounts/:id/events` sends server-sent events: `balance` on connecting, then `transaction` and `balance` after
every deposit or transfer, and `metadata` after a category or note is saved. The account page uses the same events to
update itself.

```sh
curl -N localhost:8080/api/accounts/$ID/events -H "Authorization: Bearer $TOKEN"
```

`/api/accounts/events` covers all your accounts. On connecting it sends an `account` and a `balance` event for each one.
After that it sends both for a new account, and only `balance` when it changes. Its events have no ids, because each
connection starts with everything.

```sh
curl -N localhost:8080/api/accounts/events -H "Authorization: Bearer $TOKEN"
```

In the stream of one account, event ids are transaction ids. After a lost connection, send the last one as `Last-Event-ID` or `?after=` to receive
the transactions that were missed. Missed `metadata` events are not sent again, so after the first event of each
connection get what was saved since your latest `updateDate` from `/api/accounts/:id/metadata?lastUpdate=`. Streams end when the token expires or the user signs out. If you put a proxy in front of the
server, turn off response buffering for these paths.

Updates are instant for changes made by the same server process. Changes made by another process using the same
database appear within 15 seconds.

## Login

Users register with an email and password. The web pages use a session cookie that lasts 7 days.
Passwords are stored as bcrypt hashes, and cookies and refresh tokens as SHA-256 hashes. People can only see and
spend from their own accounts; other people's accounts look as if they do not exist.

API clients get two tokens. `token` is a JWT (HS256) sent with every request; it lasts 15 minutes. `refreshToken`
lasts 7 days and works once: post it to `/api/refresh` to get a new pair. Signing out cancels both at once,
because every request also checks that the JWT's session still exists.

```sh
curl -X POST localhost:8080/api/refresh -H 'Content-Type: application/json' -d "{\"refreshToken\":\"$REFRESH\"}"
```

Set `JWT_SECRET` (at least 32 bytes, for example from `openssl rand -hex 32`) to keep JWTs valid across restarts.
Without it the app uses a random secret, and clients have to refresh after each restart. Never commit the secret.

New API operations need a token unless listed in `APIAuthMiddleware.publicOperations`. Start any operation on
an account with `ownAccount(_:)`, which checks who it belongs to.

Accounts created before login existed belong to nobody. Register, then start the server once with
`swift run App --claim-accounts you@example.com` to take them over.

Use `--secure-cookies` when the site is served over HTTPS.

## OpenAPI

`Sources/App/openapi.yaml` describes the API and is served at `/openapi.yaml`. The server interface is
generated from it on every build by [swift-openapi-generator](https://github.com/apple/swift-openapi-generator).

Documentation is generated from the same file at `/docs`, so it needs no separate step: edit `openapi.yaml`
and restart. To try requests there, run `login`, copy `token` from the response, and paste it under **Authorize**.
Swagger UI 5.36.0 is bundled in `Sources/App/Resources/Docs`, so the page loads nothing from other sites. To
update it, replace `swagger-ui.css` and `swagger-ui-bundle.js` with the ones from the `swagger-ui-dist` package.

`.github/workflows/docs.yml` publishes the same page to [GitHub Pages](https://vitali-kurlovich.github.io/Banking/) when the document changes on `main`. That site is
public, even while the repository is private, and cannot send requests. `Scripts/build-docs.sh <folder>` builds it locally.

To add an endpoint, describe it in `openapi.yaml`, build, then implement the missing method in
`Sources/App/API/APIHandler.swift`. Limits such as `maxLength` are documentation only; check them in code.

## Database

SQLite through [Fluent](https://github.com/hummingbird-project/hummingbird-fluent). Data is stored in
`banking.sqlite` in the current directory; use `--database path/to/file.sqlite` to change it.

Migrations run at startup. To change the schema, add a new migration to the end of the list in
`Sources/App/Database/Database.swift` rather than editing one that has already run.
`balanceMinor` is in the smallest currency unit (cents for USD).

`Docs/models.puml` is a [PlantUML](https://plantuml.com) diagram of the models. Update it when a migration changes a table.
`Docs/api.puml` shows every API operation and schema. Do not edit it; after changing `openapi.yaml`, run
`Scripts/build-api-diagram.rb` to generate it again.
`Docs/server.puml` shows the whole server and includes the models.
`Docs/requests.puml` shows the types that handle web pages and the API, and `Docs/services.puml` the services behind them.
Update them when those types change. To see the diagrams, run `plantuml -tsvg Docs/*.puml` (`brew install plantuml`).

## HTML pages

Pages are rendered with [swift-mustache](https://github.com/hummingbird-project/swift-mustache).
Templates live in `Sources/App/Resources/Templates`, and pages inherit from `layout.mustache`.
Render `name.mustache` from a route with `try templates.page("name", model)`.
Templates are loaded at startup, so restart with `swift run App` after editing them.

## Troubleshooting

If tests don't see a change to a template or `openapi.yaml`, the test bundle has a stale copy of the
resources. Delete it and run the tests again:

```sh
rm -rf .build/out/Products/Debug/AppTests.xctest
```
