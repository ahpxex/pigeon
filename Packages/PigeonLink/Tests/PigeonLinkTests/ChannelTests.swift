import CryptoKit
import Foundation
import XCTest
@testable import PigeonLink

final class ChannelTests: XCTestCase {
    func testCodecRoundTripsEveryMessage() throws {
        let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 7) })
        let text = Data(String(repeating: "\u{1B}[32mok\u{1B}[0m line of output\r\n", count: 20_000).utf8)
        let messages: [Link.Message] = [
            .control(.ready),
            .control(.attach(stream: 7, tab: "T")),
            .control(.detach(stream: 7)),
            .control(.ack(stream: 7, seq: 1 << 40)),
            .control(.resync(stream: 7)),
            .control(.text(tab: "T", text: "héllo 中文 👩‍👩‍👧")),
            .control(.paste(tab: "T", text: "line1\nline2")),
            .control(.key(tab: "T", key: Link.Key("c", mods: [.ctrl, .shift]))),
            .control(.select(tab: "T")),
            .control(.tabs([Link.TabInfo(id: "T", title: "~/src", pwd: "/tmp", busy: true, agent: "claude-code")])),
            .control(.detached(stream: 7, reason: "tab closed")),
            .control(.error("nope")),
            .frame(.init(stream: 1, seq: 1, frame: .snapshot(big))),
            .frame(.init(stream: 1, seq: 2, frame: .output(text))),
            .frame(.init(stream: 1, seq: 3, frame: .output(Data("x".utf8)))),
            .frame(.init(stream: 1, seq: 4, frame: .resize(cols: 120, rows: 40, cellWidth: 10, cellHeight: 21))),
            .frame(.init(stream: 1, seq: 5, frame: .closed)),
        ]
        var decoder = LinkCodec.Decoder()
        for message in messages {
            let records = try LinkCodec.encode(message)
            XCTAssertTrue(records.allSatisfy { $0.count <= LinkCodec.maxRecordPayload + 1 })
            var decoded: Link.Message?
            for (index, record) in records.enumerated() {
                let result = try decoder.feed(record)
                XCTAssertEqual(result == nil, index < records.count - 1)
                decoded = result ?? decoded
            }
            XCTAssertEqual(decoded, message)
        }
        // Terminal text compresses; the 790 KB of output above travels in a
        // fraction of that.
        let outputRecords = try LinkCodec.encode(.frame(.init(stream: 1, seq: 2, frame: .output(text))))
        XCTAssertLessThan(outputRecords.reduce(0) { $0 + $1.count }, text.count / 10)
    }

    func testRejectsGarbage() {
        var decoder = LinkCodec.Decoder()
        XCTAssertThrowsError(try decoder.feed(Data()))
        XCTAssertThrowsError(try decoder.feed(Data([1, 9])))          // unknown kind
        XCTAssertThrowsError(try decoder.feed(Data([1, 2, 0, 0])))    // truncated frame
        XCTAssertThrowsError(try decoder.feed(Data([3, 2, 0])))       // bad compression
        XCTAssertThrowsError(try decoder.feed(Data([1, 1] + Array("{\"t\":\"warp\"}".utf8))))
    }

    /// 64 MB of zeros packs into a few kilobytes; decoding must stop at
    /// the limit instead of producing it all first.
    func testDecompressionStopsAtTheLimit() throws {
        let zeros = Data(count: 64 << 20)
        let packed = try XCTUnwrap((zeros as NSData).compressed(using: .lzfse) as Data)
        XCTAssertLessThan(packed.count, 64 << 10)
        XCTAssertThrowsError(try LinkCodec.decompress(packed, limit: 1 << 20)) {
            XCTAssertEqual($0 as? LinkCodec.Failure, .tooLarge)
        }
        XCTAssertEqual(try LinkCodec.decompress(packed, limit: 64 << 20).count, 64 << 20)
        // A compressed control message is refused.
        var control = Data([1]); control.append(Data(repeating: 0x20, count: 4096))
        let packedControl = try XCTUnwrap((control as NSData).compressed(using: .lzfse) as Data)
        var decoder = LinkCodec.Decoder()
        XCTAssertThrowsError(try decoder.feed(Data([3]) + packedControl))
    }

    /// Every truncation and a sweep of single-byte corruptions of a real
    /// stream end in a result or an error, never a spin. Each case runs
    /// with a deadline so a regression fails instead of hanging the run.
    func testCorruptCompressionNeverSpins() throws {
        var text = Data()
        for i in 0..<20_000 { text.append(contentsOf: Array("line \(i) \u{1b}[32mok\u{1b}[0m\n".utf8)) }
        let packed = try XCTUnwrap((text as NSData).compressed(using: .lzfse) as Data)
        var inputs: [Data] = []
        for cut in stride(from: 0, to: packed.count, by: max(1, packed.count / 200)) { inputs.append(packed.prefix(cut)) }
        for index in stride(from: 0, to: packed.count, by: max(1, packed.count / 200)) {
            for flip: UInt8 in [0x01, 0x80, 0xFF] {
                var bad = packed; bad[index] ^= flip; inputs.append(bad)
            }
        }
        let finished = expectation(description: "all inputs decoded or rejected")
        DispatchQueue.global().async {
            for input in inputs { _ = try? LinkCodec.decompress(input, limit: 64 << 20) }
            finished.fulfill()
        }
        wait(for: [finished], timeout: 20)
    }

    let mac = Curve25519.KeyAgreement.PrivateKey()
    let phone = Curve25519.KeyAgreement.PrivateKey()
    let hello = Link.Hello(app: "test", device: "Test iPhone", ghostty: "1.4.0", snapshotFormat: 1)
    let welcome = Link.Welcome(mac: "Test Mac", ghostty: "1.4.0", snapshotFormat: 1)

    func testPairThenConnectThenTalk() async throws {
        let secret = Data(repeating: 42, count: 32)
        var paired: Set<Data> = []

        // Pairing.
        do {
            let (a, b) = MemoryTransport.pair()
            async let macSide = SecureChannel.accept(over: b, macKey: mac, pairingSecret: secret) { key, pairing, hello in
                XCTAssertTrue(pairing)
                XCTAssertEqual(hello.device, "Test iPhone")
                return .accept(self.welcome)
            }
            let (phoneChannel, gotWelcome) = try await SecureChannel.connect(
                over: a, macKey: mac.publicKey, phoneKey: phone, pairingSecret: secret, hello: hello)
            XCTAssertEqual(gotWelcome.mac, "Test Mac")
            let (macChannel, _) = try await macSide
            // The phone proves the secret with its first message.
            try await phoneChannel.send(.control(.select(tab: "x")))
            let first = try await macChannel.receive()
            XCTAssertEqual(first, .control(.select(tab: "x")))
            paired.insert(macChannel.remoteKey)
            XCTAssertEqual(macChannel.remoteKey, phone.publicKey.rawRepresentation)
        }

        // A paired connection, then a big frame both ways.
        let (a, b) = MemoryTransport.pair()
        async let macSide = SecureChannel.accept(over: b, macKey: mac, pairingSecret: nil) { key, pairing, _ in
            paired.contains(key) && !pairing ? .accept(self.welcome) : .drop
        }
        let (phoneChannel, _) = try await SecureChannel.connect(
            over: a, macKey: mac.publicKey, phoneKey: phone, hello: hello)
        let (macChannel, _) = try await macSide
        let snapshot = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        try await macChannel.send(.frame(.init(stream: 3, seq: 1, frame: .snapshot(snapshot))))
        let got = try await phoneChannel.receive()
        XCTAssertEqual(got, .frame(.init(stream: 3, seq: 1, frame: .snapshot(snapshot))))
        try await phoneChannel.send(.control(.ack(stream: 3, seq: 1)))
        let ack = try await macChannel.receive()
        XCTAssertEqual(ack, .control(.ack(stream: 3, seq: 1)))
    }

    func testStrangersAndWrongSecretsGetNothing() async throws {
        // An unpaired phone is dropped without a reply.
        do {
            let (a, b) = MemoryTransport.pair()
            async let macSide: Void = {
                _ = try? await SecureChannel.accept(over: b, macKey: self.mac, pairingSecret: nil) { _, _, _ in .drop }
            }()
            await XCTAssertThrowsErrorAsync(try await SecureChannel.connect(
                over: a, macKey: self.mac.publicKey, phoneKey: self.phone, hello: self.hello)) {
                XCTAssertEqual($0 as? SecureChannel.Failure, .notAuthorized)
            }
            await macSide
        }
        // Pairing when no code is shown.
        do {
            let (a, b) = MemoryTransport.pair()
            async let macSide: Void = {
                _ = try? await SecureChannel.accept(over: b, macKey: self.mac, pairingSecret: nil) { _, _, _ in .accept(self.welcome) }
            }()
            await XCTAssertThrowsErrorAsync(try await SecureChannel.connect(
                over: a, macKey: self.mac.publicKey, phoneKey: self.phone,
                pairingSecret: Data(repeating: 1, count: 32), hello: self.hello))
            await macSide
        }
        // Pairing with the wrong secret: the phone can't read the reply,
        // and the Mac can't read anything the phone sends.
        do {
            let (a, b) = MemoryTransport.pair()
            async let macSide = SecureChannel.accept(
                over: b, macKey: mac, pairingSecret: Data(repeating: 2, count: 32)) { _, _, _ in .accept(self.welcome) }
            await XCTAssertThrowsErrorAsync(try await SecureChannel.connect(
                over: a, macKey: self.mac.publicKey, phoneKey: self.phone,
                pairingSecret: Data(repeating: 3, count: 32), hello: self.hello)) {
                XCTAssertEqual($0 as? SecureChannel.Failure, .notAuthorized)
            }
            if let (macChannel, _) = try? await macSide {
                await XCTAssertThrowsErrorAsync(try await macChannel.receive())
            }
        }
        // A refusal is readable.
        do {
            let (a, b) = MemoryTransport.pair()
            var refusal = welcome
            refusal.refusal = "Update Pigeon on your iPhone"
            async let macSide: Void = {
                _ = try? await SecureChannel.accept(over: b, macKey: self.mac, pairingSecret: nil) { _, _, _ in .refuse(refusal) }
            }()
            await XCTAssertThrowsErrorAsync(try await SecureChannel.connect(
                over: a, macKey: self.mac.publicKey, phoneKey: self.phone, hello: self.hello)) {
                XCTAssertEqual($0 as? SecureChannel.Failure, .refused("Update Pigeon on your iPhone"))
            }
            await macSide
        }
    }
}

func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line,
    _ handler: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {
        handler(error)
    }
}
