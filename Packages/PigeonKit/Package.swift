// swift-tools-version: 5.9
import PackageDescription

// The phone's side of mirroring, and the tools that test mirroring on the
// Mac. (The protocol itself is the PigeonLink package, which the Mac app
// links; it must not depend on anything here.)
//
// - PigeonReplica: the phone's copy of a Mac terminal. Runs Ghostty's own
//   VT core (libghostty-vt, built by scripts/build-ghostty-vt.sh into
//   vendor/ghostty-vt-out), the same parser the Mac terminal uses, so a
//   mirrored screen is the same screen rather than an approximation. The
//   Mac app must not link it: it already has the full libghostty.
let package = Package(
    name: "PigeonKit",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "PigeonReplica", targets: ["PigeonReplica"]),
    ],
    dependencies: [
        .package(path: "../PigeonLink"),
    ],
    targets: [
        .binaryTarget(
            name: "GhosttyVt",
            path: "../../vendor/ghostty-vt-out/lib/ghostty-vt.xcframework"
        ),
        .target(
            name: "PigeonReplica",
            dependencies: ["GhosttyVt"]
        ),
        // Test tooling for the Mac side (scripts/mirror-e2e.ts,
        // scripts/mobile-e2e.ts): a reference follower through the dev
        // instance's driver, and a stand-in phone.
        .target(
            name: "CheckSupport",
            dependencies: ["PigeonReplica"]
        ),
        .executableTarget(
            name: "mirror-check",
            dependencies: ["CheckSupport", "PigeonReplica"]
        ),
        .executableTarget(
            name: "link-check",
            dependencies: [
                "CheckSupport", "PigeonReplica",
                .product(name: "PigeonLink", package: "PigeonLink"),
            ]
        ),
    ]
)
