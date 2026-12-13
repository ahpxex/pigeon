// swift-tools-version: 5.9
import PackageDescription

// The phone ↔ Mac protocol: Noise handshakes, framing, messages, pairing
// codes. Foundation + CryptoKit only. The Mac app and the iPhone app both
// link it; it is its own package so the Mac app depends on nothing built
// for iOS (PigeonKit's replica needs the libghostty-vt xcframework).
//
// PigeonText: showing agent and model text safely, on both sides —
// control and format characters made visible (VisibleText), and Markdown
// as blocks (MarkdownBlock, MarkdownDocument) with nothing hidden behind a
// link. The Mac's approval cards and the phone's chat use the same rules.
let package = Package(
    name: "PigeonLink",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "PigeonLink", targets: ["PigeonLink"]),
        .library(name: "PigeonText", targets: ["PigeonText"]),
    ],
    targets: [
        .target(name: "PigeonLink"),
        .target(name: "PigeonText"),
        .testTarget(
            name: "PigeonLinkTests",
            dependencies: ["PigeonLink"],
            resources: [.copy("Resources/noise-vectors.json")]
        ),
        .testTarget(name: "PigeonTextTests", dependencies: ["PigeonText"]),
    ]
)
