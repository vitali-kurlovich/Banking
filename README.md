# Banking

A banking server and an iOS app for it: accounts, deposits, transfers and transaction history.

- [BankingServer](BankingServer/README.md): HTTP API and web pages, built with Hummingbird 2.
- [BankingClientIOS](BankingClientIOS/README.md): SwiftUI app.

## API documentation

- [Documentation site](https://vitali-kurlovich.github.io/Banking/): Swagger UI, published from `main`. For reading only; it
  cannot send requests.
- [openapi.yaml](BankingServer/Sources/App/openapi.yaml): the OpenAPI document. The server's API interface and the app's API
  client are generated from it.

A running server has the same documentation at <http://127.0.0.1:8080/docs>, where you can also try requests, and the
document at <http://127.0.0.1:8080/openapi.yaml>. To start it:

```sh
cd BankingServer && swift run App
```
