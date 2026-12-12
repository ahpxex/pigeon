import os

/// The app's logger lives in Ghostty.swift, which pulls in GhosttyKit.
/// The units under test only need something with the same shape.
enum Ghostty {
    static let logger = Logger(subsystem: "dev.ahpx.pigeon.unit-tests", category: "tests")
}
