// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Nexo",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Nexo", targets: ["Nexo"]),
        .executable(name: "nexo-service", targets: ["nexo-service"]),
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
        .target(name: "NexoProtocol", dependencies: ["CNexoPosix"]),
        .target(name: "NexoTerminal", dependencies: [.product(name: "SwiftTerm", package: "SwiftTerm")]),
        .target(
            name: "NexoService",
            dependencies: [
                "CNexoPosix", "NexoStorage", "NexoProtocol", "NexoTerminal", .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]
        ),
        .target(name: "NexoCanvas", dependencies: ["NexoStorage"]),
        .target(
            name: "NexoUI",
            dependencies: ["NexoProtocol", "NexoCanvas", "NexoTerminal", .product(name: "SwiftTerm", package: "SwiftTerm")],
            resources: [.copy("Resources/Fonts")]
        ),
        .executableTarget(name: "Nexo", dependencies: ["NexoUI"]),
        .executableTarget(name: "nexo-service", dependencies: ["NexoService"]),
        .testTarget(name: "NexoStorageTests", dependencies: ["NexoStorage"]),
        // Stands for the real agents in the tests, and never goes into the app.
        .executableTarget(name: "fake-agent"),
        .testTarget(name: "NexoProtocolTests", dependencies: ["NexoProtocol"]),
        .testTarget(
            name: "NexoServiceTests",
            dependencies: ["NexoService", "NexoProtocol", "CNexoPosix", "nexo-service", "fake-agent"]
        ),
        .testTarget(name: "NexoCanvasTests", dependencies: ["NexoCanvas"]),
        .testTarget(
            name: "NexoUITests",
            dependencies: ["NexoUI", "NexoService", "NexoTerminal", .product(name: "SwiftTerm", package: "SwiftTerm")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
