// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "XcodeRunnerKit",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "XcodeHomeCloudKit", targets: ["XcodeHomeCloudKit"]),
        .library(name: "XcodeRunnerKit", targets: ["XcodeRunnerKit"]),
        .executable(name: "xcode-runner", targets: ["XcodeRunnerTool"]),
        // The CLI's implementation, linked by the xcode-runner tool that XcodeHomeRunner embeds. Not a supported library API.
        .library(name: "XcodeRunnerCLI", targets: ["XcodeRunnerCLI"]),
        // The app's implementation, linked by App/XcodeHomeRunner.xcodeproj. Not a supported library API.
        .library(name: "XcodeRunnerVM", targets: ["XcodeRunnerVM"]),
        .library(name: "XcodeRunnerHostApp", targets: ["XcodeRunnerHostApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.44.0"),
        .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.4.4"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", from: "2.13.3"),
        .package(url: "https://github.com/lynnswap/ABIBridge.git", exact: "0.23.0"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.2.0"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.22.0"),
        .package(url: "https://github.com/lynnswap/NavigationStackController.git", from: "0.2.1"),
        .package(url: "https://github.com/lynnswap/ObservationBridge.git", exact: "0.17.3"),
        .package(url: "https://github.com/loomhand/swift-rfb.git", exact: "0.1.0"),
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", from: "1.0.1"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.1"),
        .package(url: "https://github.com/pointfreeco/sqlite-data.git", from: "1.13.0"),
    ],
    targets: [
        .target(
            name: "XcodeRunnerKit",
            dependencies: [.product(name: "Subprocess", package: "swift-subprocess")],
            exclude: ["README.md"],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(nil)]
        ),
        .target(name: "ComputeKit", dependencies: ["XcodeRunnerKit"]),
        .target(name: "RunnerBuildKit", dependencies: [
            .product(name: "Subprocess", package: "swift-subprocess"),
        ]),
        .target(name: "XcodeHomeCloudKit", dependencies: [
            "ComputeKit", "RunnerBuildKit", .product(name: "Subprocess", package: "swift-subprocess"),
        ]),
        .target(name: "XcodeRunnerHostProtocol", dependencies: [
            "XcodeRunnerKit", .product(name: "Subprocess", package: "swift-subprocess"),
        ]),
        .target(name: "ParameterStoreKit", dependencies: ["XcodeRunnerKit", "XcodeRunnerHostProtocol"]),
        .target(name: "SecretsManagerKit", dependencies: [
            "XcodeRunnerHostProtocol", .product(name: "Subprocess", package: "swift-subprocess"),
        ]),
        .target(name: "ArtifactStoreKit"),
        .target(name: "DistributionKit", dependencies: [
            "ArtifactStoreKit", "SecretsManagerKit", "XcodeRunnerHostProtocol", "XcodeRunnerHostSupport", "XcodeRunnerKit",
            .product(name: "X509", package: "swift-certificates"),
            .product(name: "Subprocess", package: "swift-subprocess"),
        ]),
        .target(name: "XcodeRunnerGitHub", dependencies: ["XcodeRunnerHostProtocol"]),
        .target(name: "CompilerCacheKit", dependencies: [
            .product(name: "GRPCCore", package: "grpc-swift-2"),
            .product(name: "GRPCNIOTransportHTTP2Posix", package: "grpc-swift-nio-transport"),
            .product(name: "SwiftProtobuf", package: "swift-protobuf"),
        ], exclude: ["Compiler.proto"]),
        .target(name: "XcodeRunnerVM", dependencies: [
            "CompilerCacheKit", "XcodeRunnerKit",
            .product(name: "CryptoExtras", package: "swift-crypto"),
            "XcodeRunnerHostProtocol", .product(name: "Subprocess", package: "swift-subprocess"),
        ]),
        .target(name: "XcodeRunnerHostService", dependencies: [
            "XcodeRunnerHostProtocol", "XcodeRunnerGitHub", "XcodeRunnerVM", "XcodeRunnerHostSupport",
        ]),
        // Installation layout and storage, shared by the CLI and XcodeHomeRunner but not the library product.
        .target(
            name: "XcodeRunnerHostSupport",
            dependencies: [
                "ParameterStoreKit", "XcodeRunnerKit", "XcodeRunnerHostProtocol",
                .product(name: "Subprocess", package: "swift-subprocess"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(nil)]
        ),
        .target(
            name: "XcodeRunnerSkill",
            dependencies: [.product(name: "ArgumentParser", package: "swift-argument-parser")],
            path: "skills", resources: [.embedInCode("xcode-runner/SKILL.md")]
        ),
        .target(
            name: "XcodeRunnerCLI",
            dependencies: [
                "RunnerBuildKit", "CompilerCacheKit",
                "ParameterStoreKit",
                .product(name: "Subprocess", package: "swift-subprocess"),
                "XcodeRunnerSkill",
                "XcodeRunnerKit", "XcodeRunnerHostSupport", "XcodeRunnerHostProtocol",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "MCP", package: "swift-sdk"),
            ],
            resources: [.embedInCode("install-xcode.py"), .embedInCode("update-host.py")],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(nil)]
        ),
        .executableTarget(
            name: "XcodeRunnerTool",
            dependencies: ["XcodeRunnerCLI"],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(nil)]
        ),
        .target(name: "NeoSimulatorNative"),
        .target(name: "NeoSimulatorDeviceIO", dependencies: [
            "NeoSimulatorNative",
            .product(name: "ABIBridge", package: "ABIBridge"),
        ]),
        .target(
            name: "XcodeRunnerHostApp",
            dependencies: [
                "ComputeKit", "RunnerBuildKit",
                "ArtifactStoreKit", "DistributionKit",
                "ParameterStoreKit", "SecretsManagerKit",
                "NeoSimulatorDeviceIO",
                .product(name: "ABIBridge", package: "ABIBridge"),
                .product(name: "RFB", package: "swift-rfb"),
                .product(name: "X509", package: "swift-certificates"),
                "CompilerCacheKit", "XcodeRunnerGitHub", "XcodeRunnerVM", "XcodeRunnerHostService",
                "XcodeRunnerKit", "XcodeRunnerHostSupport", "XcodeRunnerHostProtocol",
                .product(name: "NavigationStackController", package: "NavigationStackController"),
                .product(name: "ObservationBridge", package: "ObservationBridge"),
                .product(name: "SQLiteData", package: "sqlite-data"),
                .product(name: "Subprocess", package: "swift-subprocess"),
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            resources: [.process("Resources")],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(nil)]
        ),
        .executableTarget(
            name: "RunnerHostProbe",
            dependencies: ["XcodeRunnerHostApp"],
            path: "Tests/Fixtures",
            exclude: ["BuildProbe", "ExecutionPoolProbe.swift"],
            sources: ["RunnerHostProbe.swift"]
        ),
        .testTarget(
            name: "XcodeRunnerKitTests",
            dependencies: ["XcodeRunnerKit", "XcodeRunnerHostProtocol"],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(nil)]
        ),
        .testTarget(
            name: "XcodeRunnerHostTests",
            dependencies: [
                .product(name: "CryptoExtras", package: "swift-crypto"),
                .product(name: "Subprocess", package: "swift-subprocess"),
                "CompilerCacheKit", "ComputeKit", "RunnerBuildKit", "XcodeHomeCloudKit", "ArtifactStoreKit", "DistributionKit",
                "ParameterStoreKit", "SecretsManagerKit", "XcodeRunnerCLI", "XcodeRunnerHostApp", "XcodeRunnerHostSupport",
                "XcodeRunnerHostProtocol", "XcodeRunnerGitHub", "XcodeRunnerVM", "XcodeRunnerHostService",
            ],
            swiftSettings: [.swiftLanguageMode(.v6), .defaultIsolation(nil)]
        ),
    ]
)
