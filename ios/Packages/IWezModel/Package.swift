// swift-tools-version: 6.2
import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "IWezModel",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "IWezModel", targets: ["IWezModel"]),
    ],
    targets: [
        .target(
            name: "IWezModel",
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "IWezModelTests",
            dependencies: ["IWezModel"],
            swiftSettings: strictSettings
        ),
    ]
)
