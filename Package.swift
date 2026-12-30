// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Nexo",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Nexo", targets: ["Nexo"]),
        .executable(name: "nexo-service", targets: ["nexo-service"]),
        .executable(name: "nexo-mcp", targets: ["nexo-mcp"]),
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
        .target(name: "NexoUpdate"),
        .target(name: "NexoProtocol", dependencies: ["CNexoPosix"]),
        .target(name: "NexoProcess", dependencies: ["CNexoPosix", "NexoProtocol"]),
        .target(name: "NexoMCP", dependencies: ["NexoProtocol"]),
        .target(name: "NexoTerminal", dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")]),
        .target(
            name: "NexoService",
            dependencies: [
                "CNexoPosix", "NexoStorage", "NexoProtocol", "NexoProcess", "NexoHandoff", "NexoTerminal",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]
        ),
        .target(name: "NexoCanvas", dependencies: ["NexoStorage"]),
        .target(
            name: "NexoUI",
            dependencies: ["NexoStorage", "NexoUpdate", "NexoProtocol", "NexoProcess", "NexoCanvas", "NexoTerminal", .product(name: "SwiftTerm", package: "SwiftTerm")],
            resources: [.copy("Resources/Fonts"), .copy("Resources/Icons")]
        ),
        .executableTarget(name: "Nexo", dependencies: ["NexoUI"]),
        .executableTarget(name: "nexo-service", dependencies: ["NexoService"]),
        .executableTarget(name: "nexo-mcp", dependencies: ["NexoMCP"]),
        .testTarget(name: "NexoStorageTests", dependencies: ["NexoStorage", "NexoTestSupport"]),
        .testTarget(name: "NexoHandoffTests", dependencies: ["NexoHandoff"]),
        // Stands for the real agents in the tests, and never goes into the app.
        .executableTarget(name: "fake-agent"),
        // Stands for the window or the service in the tests of the check between them, and never goes into the app either.
        .executableTarget(name: "fake-peer", dependencies: ["NexoProtocol"]),
        .target(name: "NexoTestSupport", dependencies: ["CNexoPosix", "NexoProtocol", "NexoService"], path: "Tests/NexoTestSupport"),
        .testTarget(name: "NexoProtocolTests", dependencies: ["NexoProtocol", "NexoTestSupport", "fake-peer"]),
        .testTarget(name: "NexoMCPTests", dependencies: ["NexoMCP", "NexoProtocol", "NexoTestSupport", "nexo-mcp"]),
        .testTarget(
            name: "NexoServiceTests",
            dependencies: [
                "NexoService", "NexoStorage", "NexoCanvas", "NexoProtocol", "NexoProcess", "NexoTestSupport", "CNexoPosix", "nexo-service",
                "nexo-mcp", "fake-agent", "fake-peer",
            ],
            resources: [.copy("V1")]
        ),
        .testTarget(name: "NexoCanvasTests", dependencies: ["NexoCanvas", "NexoTestSupport"]),
        .testTarget(
            name: "NexoUITests",
            dependencies: [
                "NexoUI", "NexoStorage", "NexoUpdate", "NexoService", "NexoProcess", "NexoTerminal", "NexoTestSupport", "Nexo", "nexo-service",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
