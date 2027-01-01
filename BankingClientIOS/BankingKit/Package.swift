// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BankingKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [.library(name: "BankingKit", targets: ["BankingKit"])],
    dependencies: [
        .package(path: "../BankingAPI"),
        .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
    ],
    targets: [
        .target(name: "BankingKit", dependencies: [.product(name: "BankingAPI", package: "BankingAPI")]),
        .testTarget(
            name: "BankingKitTests",
            dependencies: [
                "BankingKit",
                .product(name: "BankingAPITestSupport", package: "BankingAPI"),
                .product(name: "HTTPTypes", package: "swift-http-types"),
            ]
        ),
    ]
)
