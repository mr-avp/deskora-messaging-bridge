// swift-tools-version: 6.0
// Изолированный спайк: только этот файл манифеста, корневой Package.swift не трогается.
import PackageDescription

let package = Package(
    name: "TelegramAccountSpike",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TelegramAccountCore", targets: ["TelegramAccountCore"])
    ],
    targets: [
        .target(name: "TelegramAccountCore"),
        .testTarget(name: "TelegramAccountCoreTests", dependencies: ["TelegramAccountCore"])
    ],
    swiftLanguageModes: [.v5]
)
