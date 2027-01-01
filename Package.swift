// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Nexo",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Nexo", targets: ["Nexo"]),
        .executable(name: "nexo-service", targets: ["nexo-service"]),
        .executable(name: "nexo-mcp", targets: ["nexo-mcp"]),
        // The terminals know it as `nexo`. In the app that name is the one of the window: most disks do not tell the two apart.
        .executable(name: "nexo-cli", targets: ["nexo-cli"]),
    ],
    dependencies: [
        // The 1.99.6 with a fix. `Vendor/SwiftTerm/UPSTREAM.txt` tells why, and how to go back to the official one.
        .package(path: "Vendor/SwiftTerm"),
    ],
    targets: [
        .target(
            name: "CNexoPosix",
            // SwiftPM runs clang in the folder above the package. Without read permission there, as in a sandbox,
            // clang fails to write the index.
            cSettings: [.unsafeFlags(["-working-directory", Context.packageDirectory])]
        ),
        .target(name: "NexoStorage"),
        .target(name: "NexoHandoff"),
        .target(name: "NexoChat"),
        .target(name: "NexoChatStorage", dependencies: ["NexoChat", "NexoStorage"]),
        .target(name: "NexoFeedback"),
        .target(name: "NexoUpdate", dependencies: ["CNexoPosix", "NexoProtocol"]),
        .target(name: "NexoProtocol", dependencies: ["CNexoPosix"]),
        .target(name: "NexoProcess", dependencies: ["CNexoPosix", "NexoProtocol"]),
        .target(name: "NexoMCP", dependencies: ["NexoProtocol"]),
        .target(name: "NexoCodex", dependencies: ["CNexoPosix", "NexoProtocol", "NexoProcess"]),
        .target(name: "NexoTerminal", dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")]),
        .target(
            name: "NexoService",
            dependencies: [
                "CNexoPosix", "NexoStorage", "NexoProtocol", "NexoProcess", "NexoHandoff", "NexoTerminal", "NexoChat", "NexoChatStorage",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]
        ),
        .target(name: "NexoCanvas", dependencies: ["NexoStorage"]),
        .target(
            name: "NexoUI",
            dependencies: ["NexoStorage", "NexoUpdate", "NexoFeedback", "NexoProtocol", "NexoProcess", "NexoCanvas", "NexoTerminal", .product(name: "SwiftTerm", package: "SwiftTerm")],
            resources: [.copy("Resources/Fonts"), .copy("Resources/Icons")]
        ),
        .executableTarget(name: "Nexo", dependencies: ["NexoUI"]),
        .executableTarget(name: "nexo-service", dependencies: ["NexoService"]),
        .executableTarget(name: "nexo-mcp", dependencies: ["NexoMCP"]),
        .executableTarget(name: "nexo-cli", dependencies: ["NexoCodex"]),
        .testTarget(name: "NexoStorageTests", dependencies: ["NexoStorage", "NexoTestSupport"]),
        .testTarget(name: "NexoHandoffTests", dependencies: ["NexoHandoff"]),
        .testTarget(name: "NexoChatTests", dependencies: ["NexoChat"]),
        .testTarget(name: "NexoChatStorageTests", dependencies: ["NexoChatStorage", "NexoChat", "NexoStorage", "NexoTestSupport"]),
        .testTarget(name: "NexoFeedbackTests", dependencies: ["NexoFeedback"]),
        .testTarget(name: "NexoUpdateTests", dependencies: ["NexoUpdate", "NexoProtocol", "NexoTestSupport"]),
        // Stands for the real agents in the tests, and never goes into the app.
        .executableTarget(name: "fake-agent"),
        // Stands for Codex, with its server.
        .executableTarget(name: "fake-codex"),
        // Stands for the window or the service in the tests of the check between them, and never goes into the app either.
        .executableTarget(name: "fake-peer", dependencies: ["NexoProtocol"]),
        .target(name: "NexoTestSupport", dependencies: ["CNexoPosix", "NexoProtocol", "NexoService"], path: "Tests/NexoTestSupport"),
        .testTarget(name: "NexoProtocolTests", dependencies: ["NexoProtocol", "NexoTestSupport", "fake-peer"]),
        .testTarget(name: "NexoMCPTests", dependencies: ["NexoMCP", "NexoProtocol", "NexoTestSupport", "nexo-mcp"]),
        .testTarget(name: "NexoCodexTests", dependencies: ["NexoCodex", "NexoProtocol", "NexoProcess", "NexoTestSupport"]),
        .testTarget(
            name: "NexoServiceTests",
            dependencies: [
                "NexoService", "NexoStorage", "NexoCanvas", "NexoProtocol", "NexoProcess", "NexoTestSupport", "CNexoPosix", "nexo-service",
                "nexo-mcp", "nexo-cli", "fake-agent", "fake-codex", "fake-peer", "NexoChat", "NexoChatStorage",
            ],
            resources: [.copy("V1")]
        ),
        .testTarget(name: "NexoCanvasTests", dependencies: ["NexoCanvas", "NexoTestSupport"]),
        .testTarget(
            name: "NexoUITests",
            dependencies: [
                "NexoUI", "NexoStorage", "NexoUpdate", "NexoFeedback", "NexoService", "NexoProcess", "NexoTerminal", "NexoTestSupport", "Nexo", "nexo-service",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
