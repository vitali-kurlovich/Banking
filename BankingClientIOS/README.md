# Banking for iOS

SwiftUI app for [BankingServer](../BankingServer). Built with Xcode 27.2 and [XcodeGen](https://github.com/yonaskolb/XcodeGen)
(`brew install xcodegen`). Runs on iOS 18 and later.

```sh
(cd ../BankingServer && swift run App)   # in another terminal
xcodegen                                 # creates BankingClient.xcodeproj, which is not committed
open BankingClient.xcodeproj
```

Run `xcodegen` again after adding files or changing `project.yml`. On the first build Xcode asks whether to trust the
OpenAPIGenerator plugin: choose **Trust & Enable**. On the command line, pass `-skipPackagePluginValidation` to `xcodebuild`.

## Layout

- `App`: the screens.
- `BankingAPI`: talks to the server: requests, live events, the session and its tokens. Saves nothing about accounts.
- `BankingKit`: uses `BankingAPI` and adds what the screens need: the SwiftData copy on the device, the models behind the
  screens, and amounts of money.

Both are Swift packages that are tested without a simulator. `BankingAPI` does not know about `BankingKit`.
`BankingServiceProtocol` combines `BankingServiceQueries`, which only reads, and `BankingServiceCommands`, which makes
changes. Models and screens take the one they need, or `any BankingServiceProtocol` if they need both; only `BankingApp`
creates the real `BankingService`.

Accounts, balances, categories and notes are also saved on the device with SwiftData (`BankingStorage`), so accounts and
balances appear at once and can be read offline. The server's answers replace this copy, and it is erased when the session
ends. Transactions are not saved: `AccountModel` keeps them in memory and loads them again each time.

The API client is generated on every build from the server's `openapi.yaml`, which `BankingAPI` links to. A change there
that the app does not handle is a compile error.

`Docs/banking-api.puml` and `Docs/banking-kit.puml` are [PlantUML](https://plantuml.com) diagrams of the two packages,
and `Docs/client.puml` shows both together. Update them when a package's types change. To see them, run `plantuml -tsvg Docs/*.puml` (`brew install plantuml`).

## Tests

```sh
(cd BankingAPI && swift test)
(cd BankingKit && swift test)

# Also tests against a running server
(cd BankingKit && BANKING_TEST_SERVER=http://127.0.0.1:8080 swift test)
```

The last command creates users and accounts, so start that server with `--database` and a throwaway file.

## Server address

`BANKING_SERVER_URL` in `project.yml`, separately for Debug and Release. Release has a placeholder. To use an iPhone
during development, start the server with `--hostname 0.0.0.0` and set the Debug address to your Mac's, such as
`http://192.168.1.20:8080`. Plain HTTP works only on the local network.

## Rules to keep

- Make payments only through `PaymentModel`, not `BankingService.send`. It keeps the `Idempotency-Key` when no answer
  arrives, so trying again cannot pay twice.
- Refresh tokens only through `SessionManager`. Each refresh token works once, so two refreshes at the same time would
  sign the user out.
- Keep nothing about accounts on disk except through `BankingStorage`, so that signing out erases it. Payments always need
  the server.
- `Money.swift` must agree with the server's `Money.swift` on how many decimals each currency has.
