// swift-tools-version: 6.2
import PackageDescription

let strictSettings: [SwiftSetting] = [
    .swiftLanguageMode(.v6),
    .treatAllWarnings(as: .error),
]

let package = Package(
    name: "IWezRender",
    platforms: [.iOS("27.0"), .macOS("27.0")],
    products: [
        .library(name: "IWezRender", targets: ["IWezRender"]),
    ],
    targets: [
        .target(
            name: "IWezRender",
            resources: [.copy("Fonts")],
            swiftSettings: strictSettings
        ),
        .testTarget(
            name: "IWezRenderTests",
            dependencies: ["IWezRender"],
            swiftSettings: strictSettings
        ),
    ]
)
