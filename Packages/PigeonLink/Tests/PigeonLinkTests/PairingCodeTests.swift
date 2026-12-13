import CryptoKit
import Foundation
import XCTest
@testable import PigeonLink

final class PairingCodeTests: XCTestCase {
    func testRoundTrip() throws {
        let code = PairingCode(
            macKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
            secret: Data((0..<32).map { UInt8($0) }), name: "破晓的 MacBook Pro & co",
            lan: ["192.168.1.20:50123", "[fe80::1%en0]:50123"],
            relay: URL(string: "wss://relay.example.com/v1"))
        let parsed = try PairingCode(url: code.url)
        XCTAssertEqual(parsed, code)
        XCTAssertEqual(parsed.macID.count, 32)
    }

    func testCleanName() {
        XCTAssertEqual(PairingCode.cleanName("破晓的 MacBook Pro"), "破晓的 MacBook Pro")
        // Line breaks can't fake a second line; whitespace runs collapse.
        XCTAssertEqual(PairingCode.cleanName("Mac\nA43C-C200\r\n\t x"), "Mac A43C-C200 x")
        // Bidi overrides, zero-width and other invisible characters go.
        XCTAssertEqual(PairingCode.cleanName("a\u{202E}b\u{200B}c\u{2028}d\u{E000}e\u{1B}f"), "abc def")
        XCTAssertEqual(PairingCode.cleanName(nil), "Mac")
        XCTAssertEqual(PairingCode.cleanName(" \u{200B}\n "), "Mac")
        let long = PairingCode.cleanName(String(repeating: "x", count: 200))
        XCTAssertEqual(long.count, PairingCode.maxNameLength)
        XCTAssertTrue(long.hasSuffix("…"))
        // Parsing cleans the name a link carries.
        let code = PairingCode(macKey: Data(repeating: 1, count: 32), secret: Data(repeating: 2, count: 32),
                               name: "Evil\nA43C-C200-5C7A-4F87-0A2F", lan: [])
        XCTAssertEqual(try PairingCode(url: code.url).name, "Evil A43C-C200-5C7A-4F87-0A2F")
    }

    func testFingerprint() {
        // The id is SHA-256 of the key; the fingerprint is its first 20 hex
        // digits, uppercased, in groups of four.
        let key = Data(repeating: 7, count: 32)
        let id = PairingCode.macID(for: key).uppercased()
        let fingerprint = PairingCode.fingerprint(for: key)
        XCTAssertEqual(fingerprint.split(separator: "-").map(String.init),
                       stride(from: 0, to: 20, by: 4).map { start in
                           String(id.dropFirst(start).prefix(4))
                       })
        XCTAssertEqual(fingerprint.count, 24)
        XCTAssertNotEqual(fingerprint, PairingCode.fingerprint(for: Data(repeating: 8, count: 32)))
    }

    func testRejects() {
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64URL
        let secret = Data(repeating: 1, count: 32).base64URL
        XCTAssertThrowsError(try PairingCode(url: URL(string: "https://example.com")!)) {
            XCTAssertEqual($0 as? PairingCode.Problem, .notAPigeonCode)
        }
        XCTAssertThrowsError(try PairingCode(url: URL(string: "pigeon://pair?v=99&k=\(key)&s=\(secret)")!)) {
            XCTAssertEqual($0 as? PairingCode.Problem, .newerVersion(99))
        }
        XCTAssertThrowsError(try PairingCode(url: URL(string: "pigeon://pair?v=1&k=AAAA&s=\(secret)")!))
        XCTAssertThrowsError(try PairingCode(url: URL(string: "pigeon://pair?v=1&k=\(key)&s=AAAA")!))
        XCTAssertThrowsError(try PairingCode(url: URL(string: "pigeon://pair?v=1&k=\(key)&s=\(secret)&relay=ws://x")!))
    }
}
