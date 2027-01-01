// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BankingAPI",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "BankingAPI", targets: ["BankingAPI"]),
        // A fake server, for tests only.
        .library(name: "BankingAPITestSupport", targets: ["BankingAPITestSupport"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-openapi-generator.git", from: "1.14.0"),
        .package(url: "https://github.com/apple/swift-openapi-runtime.git", from: "1.13.0"),
        .package(url: "https://github.com/apple/swift-openapi-urlsession.git", from: "1.1.0"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
    ],
    targets: [
        .target(
            name: "BankingAPI",
            dependencies: [
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
                .product(name: "OpenAPIURLSession", package: "swift-openapi-urlsession"),
            ],
            plugins: [.plugin(name: "OpenAPIGenerator", package: "swift-openapi-generator")]
        ),
        .target(
            name: "BankingAPITestSupport",
            dependencies: [
                "BankingAPI",
                .product(name: "HTTPTypes", package: "swift-http-types"),
                .product(name: "OpenAPIRuntime", package: "swift-openapi-runtime"),
            ]
        ),
        .testTarget(
            name: "BankingAPITests",
            dependencies: [
                "BankingAPI",
                "BankingAPITestSupport",
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ]
        ),
    ]
)
