// swift-tools-version: 6.2
import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "IWezInput",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "IWezInput", targets: ["IWezInput"]),
    ],
    dependencies: [
        .package(path: "../IWezModel"),
    ],
    targets: [
        .target(
            name: "IWezInput",
            dependencies: [
                .product(name: "IWezModel", package: "IWezModel"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "IWezInputTests",
            dependencies: ["IWezInput"],
            swiftSettings: strictSettings
        ),
    ]
)
