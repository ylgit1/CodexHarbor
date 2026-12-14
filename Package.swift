// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CodexHarbor",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CodexHarborCore", targets: ["CodexHarborCore"]),
        .library(name: "ChatGPTBridgeCore", targets: ["ChatGPTBridgeCore"]),
        .executable(name: "CodexHarbor", targets: ["CodexHarbor"]),
        .executable(name: "HarborChatGPTAgent", targets: ["HarborChatGPTAgent"]),
        .executable(name: "HarborUsageCardAgent", targets: ["HarborUsageCardAgent"]),
        .executable(name: "HarborProxyAgent", targets: ["HarborProxyAgent"]),
        .executable(name: "HarborProxySelfTest", targets: ["HarborProxySelfTest"]),
        .executable(name: "HarborProxyIPCFixture", targets: ["HarborProxyIPCFixture"])
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.2.2")
    ],
    targets: [
        .target(
            name: "CodexHarborCore",
            dependencies: [.product(name: "Yams", package: "Yams")],
            linkerSettings: [
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .target(
            name: "ChatGPTBridgeCore",
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("SystemConfiguration")
            ]
        ),
        .executableTarget(
            name: "CodexHarbor",
            dependencies: ["CodexHarborCore", "ChatGPTBridgeCore", "HarborProxyRuntime"],
            resources: [.process("Resources/ProxyFlags"), .process("Resources/LiquidGlass")]
        ),
        .executableTarget(
            name: "HarborChatGPTAgent",
            dependencies: ["ChatGPTBridgeCore"]
        ),
        .executableTarget(
            name: "HarborUsageCardAgent",
            dependencies: ["CodexHarborCore"]
        ),
        .target(
            name: "HarborProxyRuntime",
            dependencies: ["CodexHarborCore"],
            linkerSettings: [.linkedFramework("Network"), .linkedFramework("SystemConfiguration")]
        ),
        .executableTarget(
            name: "HarborProxyAgent",
            dependencies: ["CodexHarborCore", "HarborProxyRuntime"]
        ),
        .executableTarget(name: "HarborProxyIPCFixture", dependencies: ["HarborProxyRuntime", "CodexHarborCore"], path: "Tests/ProxyIPCFixture"),
        .target(name: "HarborProxyTestSupport", dependencies: ["CodexHarborCore"], path: "Tests/ProxyTestSupport"),
        .executableTarget(name: "HarborProxySelfTest", dependencies: ["HarborProxyTestSupport"], path: "Tests/ProxySelfTest"),
        .testTarget(
            name: "CodexHarborCoreTests",
            dependencies: ["CodexHarborCore", "HarborProxyTestSupport", "HarborProxyRuntime"]
        ),
        .testTarget(
            name: "ChatGPTBridgeCoreTests",
            dependencies: ["ChatGPTBridgeCore"]
        )
    ]
)
