// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FOSShowcase",
    platforms: [
        .macOS(.v14)
        // .linux()
    ],
    products: [
        .library(
            name: "ViewModels",
            targets: ["ViewModels"]
        ),
        .executable(
            name: "VaporWebServer",
            targets: ["WebServer"]
        ),
        .executable(
            name: "VaporLeafWebApp",
            targets: ["VaporLeafWebApp"]
        )
    ],
    dependencies: [
        // 🍎 frameworks
        .package(url: "https://github.com/apple/swift-docc-plugin", from: "1.3.0"),

        // FOS frameworks
        .package(url: "https://github.com/foscomputerservices/FOSUtilities.git", .upToNextMinor(from: "0.22.0")),
        // .package(path: "../FOSUtilities"),

        // Third 🥳 frameworks
        .package(url: "https://github.com/vapor/fluent.git", from: "4.12.0"),
        .package(url: "https://github.com/vapor/fluent-postgres-driver.git", from: "2.10.0"),
        .package(url: "https://github.com/vapor/vapor.git", .upToNextMajor(from: "4.102.0")),
        .package(url: "https://github.com/vapor/leaf.git", from: "4.4.0"),
        .package(url: "https://github.com/twostraws/Ignite.git", branch: "main"),
        .package(url: "https://github.com/SimplyDanny/SwiftLintPlugins", from: "0.56.0")
    ],
    targets: [
        .target(
            name: "ViewModels",
            dependencies: [
                .product(name: "FOSFoundation", package: "FOSUtilities"),
                .product(name: "FOSMVVM", package: "FOSUtilities")
            ],
            swiftSettings: swiftSettings,
            plugins: plugins
        ),
        .executableTarget(
            name: "WebServer",
            dependencies: [
                .byName(name: "ViewModels"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "Fluent", package: "fluent"),
                .product(name: "FluentPostgresDriver", package: "fluent-postgres-driver"),
                .product(name: "FOSFoundation", package: "FOSUtilities"),
                .product(name: "FOSMVVM", package: "FOSUtilities"),
                .product(name: "FOSMVVMVapor", package: "FOSUtilities")
            ],
            resources: [
                .copy("../Resources")
            ],
            swiftSettings: swiftSettings,
            plugins: plugins
        ),
        .executableTarget(
            name: "IgniteWebApp",
            dependencies: [
                .byName(name: "ViewModels"),
                .byName(name: "Ignite"),
                .product(name: "FOSFoundation", package: "FOSUtilities"),
                .product(name: "FOSMVVM", package: "FOSUtilities")
            ],
            exclude: [
                "Build", "Includes/Includes.txt", "Content/Content.txt"
            ],
            resources: [
                .copy("../Resources")
            ],
            swiftSettings: swiftSettings,
            plugins: plugins
        ),
        .executableTarget(
            name: "VaporLeafWebApp",
            dependencies: [
                .byName(name: "ViewModels"),
                .product(name: "FOSFoundation", package: "FOSUtilities"),
                .product(name: "FOSMVVM", package: "FOSUtilities"),
                .product(name: "Vapor", package: "Vapor"),
                .product(name: "Leaf", package: "leaf")
            ],
            resources: [
                .copy("Views")
            ],
            swiftSettings: swiftSettings,
            plugins: plugins
        ),
        .testTarget(
            name: "ViewModelTests",
            dependencies: [
                .target(name: "ViewModels"),
                .product(name: "Vapor", package: "Vapor"),
                .product(name: "FOSFoundation", package: "FOSUtilities"),
                .product(name: "FOSMVVM", package: "FOSUtilities"),
                .product(name: "FOSTesting", package: "FOSUtilities")
            ],
            resources: [
                .copy("../../Sources/Resources")
            ],
            swiftSettings: swiftSettings
        ),
        .testTarget(
            name: "WebServerTests",
            dependencies: [
                .target(name: "WebServer"),
                .target(name: "ViewModels"),
                .product(name: "Vapor", package: "vapor"),
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "Fluent", package: "fluent"),
                .product(name: "FOSFoundation", package: "FOSUtilities"),
                .product(name: "FOSMVVM", package: "FOSUtilities"),
                .product(name: "FOSTestingVapor", package: "FOSUtilities")
            ],
            swiftSettings: swiftSettings
        )
    ]
)

var swiftSettings: [SwiftSetting] { [
] }

#if os(macOS)
let plugins: [PackageDescription.Target.PluginUsage]? = [
    .plugin(name: "SwiftLintBuildToolPlugin", package: "SwiftLintPlugins")
]
#else
let plugins: [PackageDescription.Target.PluginUsage]? = nil
#endif
