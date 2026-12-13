import CryptoKit
import Foundation
import XCTest
@testable import PigeonLink

/// Byte-for-byte against the cacophony vectors for exactly our two suites:
/// every handshake and transport message, and the handshake hash.
final class NoiseTests: XCTestCase {
    struct Vector: Decodable {
        struct Message: Decodable { let payload: String; let ciphertext: String }
        let protocol_name: String
        let init_prologue: String
        let init_psks: [String]?
        let init_static: String
        let init_ephemeral: String
        let init_remote_static: String
        let resp_prologue: String
        let resp_psks: [String]?
        let resp_static: String
        let resp_ephemeral: String
        let handshake_hash: String
        let messages: [Message]
    }

    static func hex(_ string: String) -> Data {
        var data = Data()
        var index = string.startIndex
        while index < string.endIndex {
            let next = string.index(index, offsetBy: 2)
            data.append(UInt8(string[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    func vectors() throws -> [Vector] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "noise-vectors", withExtension: "json"))
        struct File: Decodable { let vectors: [Vector] }
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).vectors
    }

    func testCacophonyVectors() throws {
        let all = try vectors()
        XCTAssertEqual(Set(all.map(\.protocol_name)),
                       ["Noise_IK_25519_ChaChaPoly_SHA256", "Noise_IKpsk2_25519_ChaChaPoly_SHA256"])
        for vector in all {
            let pattern: Noise.Pattern = vector.protocol_name.contains("psk2") ? .ikpsk2 : .ik
            let key = { (hex: String) in try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.hex(hex)) }
            let initiator = Noise.Handshake(
                pattern: pattern, initiator: true, prologue: Self.hex(vector.init_prologue),
                staticKey: try key(vector.init_static),
                remoteStatic: try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Self.hex(vector.init_remote_static)),
                psk: vector.init_psks?.first.map(Self.hex),
                ephemeral: try key(vector.init_ephemeral))
            let responder = Noise.Handshake(
                pattern: pattern, initiator: false, prologue: Self.hex(vector.resp_prologue),
                staticKey: try key(vector.resp_static),
                psk: vector.resp_psks?.first.map(Self.hex),
                ephemeral: try key(vector.resp_ephemeral))

            // Handshake: message 0 initiator → responder, 1 back.
            let m0 = vector.messages[0], m1 = vector.messages[1]
            let c0 = try initiator.writeMessage(Self.hex(m0.payload))
            XCTAssertEqual(c0, Self.hex(m0.ciphertext), "\(vector.protocol_name) message 0")
            XCTAssertEqual(try responder.readMessage(c0), Self.hex(m0.payload))
            XCTAssertEqual(responder.remoteStaticKey?.rawRepresentation,
                           try key(vector.init_static).publicKey.rawRepresentation)
            let c1 = try responder.writeMessage(Self.hex(m1.payload))
            XCTAssertEqual(c1, Self.hex(m1.ciphertext), "\(vector.protocol_name) message 1")
            XCTAssertEqual(try initiator.readMessage(c1), Self.hex(m1.payload))
            XCTAssertEqual(initiator.handshakeHash, Self.hex(vector.handshake_hash))
            XCTAssertEqual(responder.handshakeHash, Self.hex(vector.handshake_hash))

            // Transport: alternating, initiator first.
            var (iSend, iReceive) = try initiator.split()
            var (rSend, rReceive) = try responder.split()
            for (index, message) in vector.messages.enumerated().dropFirst(2) {
                let payload = Self.hex(message.payload)
                if index % 2 == 0 {
                    let sealed = try iSend.seal(payload)
                    XCTAssertEqual(sealed, Self.hex(message.ciphertext), "\(vector.protocol_name) message \(index)")
                    XCTAssertEqual(try rReceive.open(sealed), payload)
                } else {
                    let sealed = try rSend.seal(payload)
                    XCTAssertEqual(sealed, Self.hex(message.ciphertext), "\(vector.protocol_name) message \(index)")
                    XCTAssertEqual(try iReceive.open(sealed), payload)
                }
            }
        }
    }

    /// The properties the protocol relies on, with random keys.
    func testWrongKeysAndTamperingFail() throws {
        let mac = Curve25519.KeyAgreement.PrivateKey()
        let phone = Curve25519.KeyAgreement.PrivateKey()
        let impostor = Curve25519.KeyAgreement.PrivateKey()
        let prologue = Data("pigeon-test".utf8)

        // A phone that has the wrong Mac key can't complete.
        let wrongMac = Noise.Handshake(pattern: .ik, initiator: true, prologue: prologue,
                                       staticKey: phone, remoteStatic: impostor.publicKey)
        let realMac = Noise.Handshake(pattern: .ik, initiator: false, prologue: prologue, staticKey: mac)
        XCTAssertThrowsError(try realMac.readMessage(try wrongMac.writeMessage())) {
            XCTAssertEqual($0 as? Noise.Failure, .decrypt)
        }

        // Pairing with the wrong one-time secret fails on the phone's side
        // of message 2 at the latest (the Mac can't tell before replying).
        let secret = Data(repeating: 7, count: 32)
        let phoneSide = Noise.Handshake(pattern: .ikpsk2, initiator: true, prologue: prologue,
                                        staticKey: phone, remoteStatic: mac.publicKey,
                                        psk: Data(repeating: 8, count: 32))
        let macSide = Noise.Handshake(pattern: .ikpsk2, initiator: false, prologue: prologue,
                                      staticKey: mac, psk: secret)
        do {
            let reply = try macSide.writeMessage(try { _ = try macSide.readMessage(try phoneSide.writeMessage()); return Data() }())
            XCTAssertThrowsError(try phoneSide.readMessage(reply))
        } catch {
            // Failing already on the Mac is fine too.
        }

        // A different prologue (protocol version) can't complete.
        let v1 = Noise.Handshake(pattern: .ik, initiator: true, prologue: Data("v1".utf8),
                                 staticKey: phone, remoteStatic: mac.publicKey)
        let v2 = Noise.Handshake(pattern: .ik, initiator: false, prologue: Data("v2".utf8), staticKey: mac)
        XCTAssertThrowsError(try v2.readMessage(try v1.writeMessage()))

        // Transport: tampering, replay and reordering are all rejected.
        let a = Noise.Handshake(pattern: .ik, initiator: true, prologue: prologue,
                                staticKey: phone, remoteStatic: mac.publicKey)
        let b = Noise.Handshake(pattern: .ik, initiator: false, prologue: prologue, staticKey: mac)
        _ = try b.readMessage(try a.writeMessage())
        _ = try a.readMessage(try b.writeMessage())
        XCTAssertEqual(b.remoteStaticKey?.rawRepresentation, phone.publicKey.rawRepresentation)
        var (send, _) = try a.split()
        var (_, receive) = try b.split()
        let first = try send.seal(Data("one".utf8))
        let second = try send.seal(Data("two".utf8))
        var tampered = first
        tampered[tampered.startIndex] ^= 1
        var probe = receive
        XCTAssertThrowsError(try probe.open(tampered))
        XCTAssertThrowsError(try probe.open(second), "out of order")
        XCTAssertEqual(try receive.open(first), Data("one".utf8))
        XCTAssertThrowsError(try receive.open(first), "replayed")
        XCTAssertEqual(try receive.open(second), Data("two".utf8))
    }
}
