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
//
// PigeonTranscript: the Mac reading coding agents' transcripts (Claude
// Code's JSONL) into the phone's timeline (Link.Agent.Item), following the
// file as the agent appends to it. Only the Mac app links it.
let package = Package(
    name: "PigeonLink",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "PigeonLink", targets: ["PigeonLink"]),
        .library(name: "PigeonText", targets: ["PigeonText"]),
        .library(name: "PigeonTranscript", targets: ["PigeonTranscript"]),
    ],
    targets: [
        .target(name: "PigeonLink"),
        .target(name: "PigeonText"),
        .target(name: "PigeonTranscript", dependencies: ["PigeonLink", "PigeonText"]),
        .testTarget(
            name: "PigeonLinkTests",
            dependencies: ["PigeonLink"],
            resources: [.copy("Resources/noise-vectors.json")]
        ),
        .testTarget(name: "PigeonTextTests", dependencies: ["PigeonText"]),
        .testTarget(name: "PigeonTranscriptTests", dependencies: ["PigeonTranscript", "PigeonLink"]),
    ]
)
