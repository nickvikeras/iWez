// swift-tools-version: 6.2
import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "IWezUI",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "IWezUI", targets: ["IWezUI"]),
    ],
    dependencies: [
        .package(path: "../IWezModel"),
        .package(path: "../IWezRender"),
        .package(path: "../IWezInput"),
    ],
    targets: [
        .target(
            name: "IWezUI",
            dependencies: [
                .product(name: "IWezModel", package: "IWezModel"),
                .product(name: "IWezRender", package: "IWezRender"),
                .product(name: "IWezInput", package: "IWezInput"),
            ],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "IWezUITests",
            dependencies: ["IWezUI"],
            swiftSettings: strictSettings
        ),
    ]
)
