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
