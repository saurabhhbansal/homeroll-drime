// swift-tools-version: 6.0
import PackageDescription

// The package exercises platform-independent code on Linux. The iOS target uses CryptoKit.
let package = Package(
    name: "CloudRollCore",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [.library(name: "CloudRollCore", targets: ["CloudRollCore"])],
    dependencies: [.package(url: "https://github.com/apple/swift-crypto.git", exact: "4.0.0")],
    targets: [
        .target(name: "CloudRollCore", dependencies: [
            .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))
        ], path: "DrimeApp/Core"),
        .testTarget(name: "CloudRollCoreTests", dependencies: ["CloudRollCore"], path: "DrimeTests")
    ]
)
