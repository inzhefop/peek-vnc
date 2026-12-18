// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PeekVNC",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "PeekVNC", targets: ["PeekVNC"]),
    ],
    targets: [
        // System zlib (used by the ZRLE decoder's persistent inflate stream).
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        // UI-free core: RFB protocol, decoders, auth, persistence, keychain.
        // TLS for VeNCrypt via SecureTransport, isolated in C to contain its deprecation warnings.
        .target(name: "CTLS", linkerSettings: [.linkedFramework("Security")]),
        .target(name: "PeekCore", dependencies: ["CZlib", "CTLS"]),
        // SwiftUI/AppKit app shell.
        .executableTarget(name: "PeekVNC", dependencies: ["PeekCore"]),
        .testTarget(name: "PeekCoreTests", dependencies: ["PeekCore", "CZlib"]),
    ]
)
