import CryptoKit
import Foundation
import XCTest
@testable import PigeonLink

final class RelayTests: XCTestCase {
    // Computed with node:crypto, the way relay/test/relay-e2e.ts does: the
    // Mac's key 01…20, the relay's 21…40, nonce aa×32.
    private let macKey = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(1...32))
    private let relayKey = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(33...64))

    func testRoomMatchesTheRelay() {
        XCTAssertEqual(macKey.publicKey.rawRepresentation.base64EncodedString(),
                       "B6N8vBQgk8i3VdwbEOhstCY3StFqqFPtC9/AsrhtHHw=")
        XCTAssertEqual(Relay.room(for: macKey.publicKey.rawRepresentation), "1c4cec5520f1da4b601522f662ec7417")
        XCTAssertNotEqual(Relay.room(for: macKey.publicKey.rawRepresentation),
                          PairingCode.macID(for: macKey.publicKey.rawRepresentation))
    }

    func testSeatProofMatchesTheRelay() throws {
        XCTAssertEqual(relayKey.publicKey.rawRepresentation.base64EncodedString(),
                       "WGmv9FBUlzLLqu1eXfmzCm2jHLDldCutWtShp2jxpns=")
        let proof = try Relay.seatProof(macKey: macKey, relayKey: relayKey.publicKey.rawRepresentation,
                                        nonce: Data(repeating: 0xaa, count: 32))
        XCTAssertEqual(proof.base64EncodedString(), "W1Rf8PmyxaZe/HRn2hNYUdW9506LpdswmLrHQ1rei3s=")
    }

    func testNoProofForALowOrderKey() {
        XCTAssertThrowsError(try Relay.seatProof(macKey: macKey, relayKey: Data(count: 32),
                                                 nonce: Data(repeating: 0, count: 32)))
    }

    func testAcceptedAddresses() {
        for good in ["wss://pigeon-relay.ahpx.me", "wss://relay.example/base/", "ws://127.0.0.1:8787",
                     "ws://localhost:8787", "ws://[::1]:8787"] {
            XCTAssertTrue(Relay.accepts(URL(string: good)!), good)
        }
        for bad in ["ws://pigeon-relay.ahpx.me", "https://pigeon-relay.ahpx.me", "wss://user:pw@relay.example",
                    "wss://relay.example/?room=1", "wss://relay.example/#x", "ws://192.168.1.2:8787", "wss:///path"] {
            XCTAssertFalse(Relay.accepts(URL(string: bad)!), bad)
        }
    }

    func testRoomURLs() {
        let key = macKey.publicKey.rawRepresentation
        XCTAssertEqual(Relay.url(base: URL(string: "wss://pigeon-relay.ahpx.me")!, macKey: key, side: .mac)?.absoluteString,
                       "wss://pigeon-relay.ahpx.me/v1/1c4cec5520f1da4b601522f662ec7417/mac")
        XCTAssertEqual(Relay.url(base: URL(string: "ws://127.0.0.1:8787/")!, macKey: key, side: .phone)?.absoluteString,
                       "ws://127.0.0.1:8787/v1/1c4cec5520f1da4b601522f662ec7417/phone")
        XCTAssertEqual(Relay.url(base: URL(string: "wss://relay.example/pigeon")!, macKey: key, side: .phone)?.absoluteString,
                       "wss://relay.example/pigeon/v1/1c4cec5520f1da4b601522f662ec7417/phone")
        XCTAssertNil(Relay.url(base: URL(string: "ws://10.0.0.1")!, macKey: key, side: .phone))
    }

    func testWelcomeCarriesTheRelay() throws {
        let welcome = Link.Welcome(mac: "Mac", ghostty: "1.4.0", snapshotFormat: 1,
                                   relay: URL(string: "wss://pigeon-relay.ahpx.me"))
        XCTAssertEqual(try JSONDecoder().decode(Link.Welcome.self, from: JSONEncoder().encode(welcome)), welcome)
        // From a Mac that predates the relay.
        let old = #"{"version":1,"mac":"Mac","ghostty":"1.4.0","snapshotFormat":1,"resumed":[]}"#
        XCTAssertNil(try JSONDecoder().decode(Link.Welcome.self, from: Data(old.utf8)).relay)
    }

    func testPairingCodesCarryRelaysPigeonUses() throws {
        let key = macKey.publicKey.rawRepresentation
        for relay in ["wss://pigeon-relay.ahpx.me", "ws://127.0.0.1:8787"] {
            let code = PairingCode(macKey: key, secret: Data(count: 32), name: "Mac", lan: [], relay: URL(string: relay))
            XCTAssertEqual(try PairingCode(url: code.url).relay?.absoluteString, relay)
        }
        let remote = PairingCode(macKey: key, secret: Data(count: 32), name: "Mac", lan: [],
                                 relay: URL(string: "ws://relay.example"))
        XCTAssertThrowsError(try PairingCode(url: remote.url))
    }

    func testReadyMessage() {
        XCTAssertTrue(RelayTransport.isReady(#"{"t":"ready"}"#))
        XCTAssertFalse(RelayTransport.isReady(#"{"t":"open","s":1}"#))
        XCTAssertFalse(RelayTransport.isReady("ready"))
    }
}
