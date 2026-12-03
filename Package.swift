// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "MessagingBridge",
    defaultLocalization: "ru",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MessagingBridge", targets: ["MessagingBridge"])],
    dependencies: [.package(path: "experiments/telegram-account")],
    targets: [
        .executableTarget(name: "MessagingBridge", dependencies: [.product(name: "TelegramAccountCore", package: "telegram-account")], resources: [.process("Resources")]),
        .testTarget(name: "MessagingBridgeTests", dependencies: ["MessagingBridge", .product(name: "TelegramAccountCore", package: "telegram-account")])
    ],
    swiftLanguageModes: [.v5]
)
