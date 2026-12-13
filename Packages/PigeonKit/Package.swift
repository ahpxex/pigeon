// swift-tools-version: 5.9
import PackageDescription

// Code shared by Pigeon's phone app and the tools that test mirroring on
// the Mac. The replica side runs Ghostty's own VT core (libghostty-vt,
// built by scripts/build-ghostty-vt.sh into vendor/ghostty-vt-out), the
// same parser the Mac terminal uses, so a mirrored screen is the same
// screen rather than an approximation of it.
let package = Package(
    name: "PigeonKit",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "PigeonReplica", targets: ["PigeonReplica"]),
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
        .executableTarget(
            name: "mirror-check",
            dependencies: ["PigeonReplica"]
        ),
    ]
)
