// swift-tools-version:6.2

// Reduced for Nexo: only the library, on the Mac, with nothing to download. See UPSTREAM.txt.
import PackageDescription

let package = Package(
    name: "SwiftTerm",
    platforms: [.macOS(.v11)],
    products: [
        .library(name: "SwiftTerm", targets: ["SwiftTerm"]),
    ],
    targets: [
        .target(
            name: "SwiftTerm",
            path: "Sources/SwiftTerm",
            exclude: ["Apple/Metal/Shaders.metal"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
