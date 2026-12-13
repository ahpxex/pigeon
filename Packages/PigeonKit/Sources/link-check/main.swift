import CheckSupport
import CryptoKit
import Foundation
import Network
import PigeonLink
import PigeonReplica

// A stand-in phone for the dev Pigeon's iPhone link: pairs from a pairing
// URL, connects over real TCP with the real Noise channel, attaches tabs
// into replicas, acknowledges frames, types. Driven over stdin by
// scripts/mobile-e2e.ts, one command per line, one JSON line back each.
//
//   pair <url> [host:port]       pair (host defaults to the code's first
//                                LAN address); stays connected
//   connect [resume]             reconnect with the paired keys; "resume"
//                                asks to continue every attached stream
//   stranger                     connect with a key the Mac never saw
//   otherkernel <version>        connect with the paired keys, claiming a
//                                different VT core (an unpatched build)
//   badsecret <url> [host:port]  pair with the right key but a wrong secret
//   attach <stream> <tab>        mirror a tab
//   detach <stream>
//   resync <stream>
//   verify <stream>              wait until quiet, compare the replica with
//                                a fresh snapshot from the driver
//   type|paste <tab> <json str>  input; key <tab> <name> <mods bits>
//   select <tab>
//   drop                         lose the connection (no goodbye); streams
//                                and their last seqs are kept for resume
//   ack <seconds>                acknowledge every N s (0 = promptly)
//   stats <stream>               frames, snapshots, bytes, lastSeq, closed,
//                                detached, maxUnacked
//   tabs | errors | quit
//
// usage: link-check <driver port>

let arguments = CommandLine.arguments
guard arguments.count >= 2, let driverPort = Int(arguments[1]) else {
    FileHandle.standardError.write(Data("usage: link-check <driver port>\n".utf8))
    exit(2)
}
let driver = Driver(port: driverPort)

final class Phone: @unchecked Sendable {
    let lock = NSLock()
    let phoneKey = Curve25519.KeyAgreement.PrivateKey()
    var macKey: Curve25519.KeyAgreement.PublicKey?
    var host: NWEndpoint?
    var channel: SecureChannel?
    var tabs: [Link.TabInfo] = []
    var errors: [String] = []
    var streams: [UInt32: StreamState] = [:]
    var ackInterval: TimeInterval = 0.05
    var generation = 0

    final class StreamState {
        let tab: String
        var replica: ReplicaTerminal?
        var lastSeq: UInt64 = 0
        var ackedSeq: UInt64 = 0
        var frames = 0, snapshots = 0, bytes = 0
        var closed = false
        var detached: String?
        var lastFrameAt = Date()
        /// Bytes received after the last acknowledgement (snapshots
        /// excluded), and the most that ever was.
        var unacked = 0
        var maxUnacked = 0
        var failure: String?
        init(tab: String) { self.tab = tab }
    }

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var hello: Link.Hello {
        // Its own VT core's version, as a real phone reports it.
        Link.Hello(app: "link-check", device: "link-check", ghostty: ReplicaTerminal.kernelVersion, snapshotFormat: 1)
    }

    // MARK: Connecting

    func open(_ endpoint: NWEndpoint, macKey: Curve25519.KeyAgreement.PublicKey,
              key: Curve25519.KeyAgreement.PrivateKey, secret: Data?, resume: Bool,
              ghostty: String? = nil) async throws -> Link.Welcome {
        let transport = try await FramedTCPTransport.connect(to: endpoint, timeout: 5)
        var hello = self.hello
        if let ghostty { hello.ghostty = ghostty }
        if resume {
            hello.resume = locked {
                streams.map { Link.Hello.Resume(stream: $0.key, tab: $0.value.tab, lastSeq: $0.value.lastSeq) }
            }
        }
        let (channel, welcome) = try await SecureChannel.connect(
            over: transport, macKey: macKey, phoneKey: key, pairingSecret: secret, hello: hello)
        guard key.rawRepresentation == phoneKey.rawRepresentation else {
            // A throwaway identity (stranger, bad secret): never kept.
            channel.close()
            return welcome
        }
        let generation: Int = locked {
            self.channel?.close()
            self.channel = channel
            self.generation += 1
            // Streams the Mac didn't resume are gone on its side.
            for id in streams.keys where !welcome.resumed.contains(id) { streams.removeValue(forKey: id) }
            return self.generation
        }
        try await channel.send(.control(.ready))
        Task { await self.receive(on: channel, generation: generation) }
        Task { await self.acknowledge(on: channel, generation: generation) }
        return welcome
    }

    func receive(on channel: SecureChannel, generation: Int) async {
        while true {
            let message: Link.Message
            do { message = try await channel.receive() } catch { return }
            locked {
                guard generation == self.generation else { return }
                switch message {
                case .control(.tabs(let list)): tabs = list
                case .control(.error(let text)): errors.append(text)
                case .control(.detached(let id, let reason)): streams[id]?.detached = reason
                case .control: errors.append("unexpected control \(message)")
                case .frame(let frame): apply(frame)
                }
            }
        }
    }

    /// Lock held.
    private func apply(_ frame: Link.StreamFrame) {
        guard let stream = streams[frame.stream] else { return }
        guard frame.seq == stream.lastSeq + 1 else {
            stream.failure = "seq \(frame.seq) after \(stream.lastSeq)"
            return
        }
        stream.lastSeq = frame.seq
        stream.frames += 1
        stream.lastFrameAt = Date()
        do {
            switch frame.frame {
            case .snapshot(let data):
                stream.replica = try ReplicaTerminal(snapshot: data)
                stream.snapshots += 1
            case .output(let data):
                guard let replica = stream.replica else { throw DriverError("output before snapshot") }
                replica.write(data)
                stream.bytes += data.count
                stream.unacked += data.count + 16
            case .resize(let cols, let rows, let width, let height):
                guard let replica = stream.replica else { throw DriverError("resize before snapshot") }
                try replica.resize(cols: cols, rows: rows, cellWidth: width, cellHeight: height)
                stream.unacked += 28
            case .closed:
                stream.closed = true
            }
            stream.maxUnacked = max(stream.maxUnacked, stream.unacked)
        } catch {
            stream.failure = "\(error)"
        }
    }

    func acknowledge(on channel: SecureChannel, generation: Int) async {
        while true {
            let interval = locked { ackInterval }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            let acks: [(UInt32, UInt64)]? = locked {
                guard generation == self.generation else { return nil }
                var acks: [(UInt32, UInt64)] = []
                for (id, stream) in streams where stream.lastSeq > stream.ackedSeq {
                    acks.append((id, stream.lastSeq))
                    stream.ackedSeq = stream.lastSeq
                    stream.unacked = 0
                }
                return acks
            }
            guard let acks else { return }
            for (id, seq) in acks {
                do { try await channel.send(.control(.ack(stream: id, seq: seq))) } catch { return }
            }
        }
    }

    func send(_ control: Link.Control) async throws {
        guard let channel = locked({ channel }) else { throw DriverError("not connected") }
        try await channel.send(.control(control))
    }

    func drop() {
        locked {
            channel?.close()
            channel = nil
            generation += 1
        }
    }
}

func endpoint(_ hostPort: String) -> NWEndpoint? {
    var host = hostPort
    guard let colon = host.lastIndex(of: ":"), let port = NWEndpoint.Port(String(host[host.index(after: colon)...]))
    else { return nil }
    host = String(host[..<colon])
    if host.hasPrefix("[") { host = String(host.dropFirst().dropLast()) }
    return .hostPort(host: NWEndpoint.Host(host), port: port)
}

func pairingTarget(_ words: [Substring]) throws -> (PairingCode, NWEndpoint) {
    guard words.count >= 2, let url = URL(string: String(words[1])) else { throw DriverError("pair <url> [host:port]") }
    let code = try PairingCode(url: url)
    let target = words.count >= 3 ? String(words[2]) : code.lan.first
    guard let target, let endpoint = endpoint(target) else { throw DriverError("no address to connect to") }
    return (code, endpoint)
}

func describe(_ error: Error) -> String {
    if let failure = error as? SecureChannel.Failure { return failure.description }
    return "\(error)"
}

/// Wait until a stream has had no frames for `quiet` seconds.
func waitQuiet(_ phone: Phone, stream id: UInt32, quiet: TimeInterval = 0.4) async {
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
        let idle = phone.locked { phone.streams[id].map { Date().timeIntervalSince($0.lastFrameAt) } ?? quiet }
        if idle >= quiet { return }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
}

let phone = Phone()

let lines = AsyncStream<String> { continuation in
    Thread {
        while let line = readLine() { continuation.yield(line) }
        continuation.finish()
    }.start()
}

for await line in lines {
    let words = line.split(separator: " ", omittingEmptySubsequences: true)
    guard let command = words.first else { continue }
    do {
        switch command {
        case "pair":
            let (code, target) = try pairingTarget(words)
            let macKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: code.macKey)
            let welcome = try await phone.open(target, macKey: macKey, key: phone.phoneKey, secret: code.secret, resume: false)
            phone.locked { phone.macKey = macKey; phone.host = target }
            emit(["ok": true, "mac": welcome.mac, "ghostty": welcome.ghostty,
                  "phone": phone.phoneKey.publicKey.rawRepresentation.base64EncodedString()])

        case "badsecret":
            let (code, target) = try pairingTarget(words)
            let macKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: code.macKey)
            var wrong = code.secret
            wrong[0] ^= 1
            _ = try await phone.open(target, macKey: macKey, key: Curve25519.KeyAgreement.PrivateKey(),
                                     secret: wrong, resume: false)
            emit(["ok": true])

        case "otherkernel":
            guard words.count == 2 else { throw DriverError("otherkernel <version>") }
            guard let (macKey, host) = phone.locked({ phone.macKey.flatMap { key in phone.host.map { (key, $0) } } })
            else { throw DriverError("pair first") }
            _ = try await phone.open(host, macKey: macKey, key: phone.phoneKey, secret: nil, resume: false,
                                     ghostty: String(words[1]))
            emit(["ok": true])

        case "connect", "stranger":
            guard let (macKey, host) = phone.locked({ phone.macKey.flatMap { key in phone.host.map { (key, $0) } } })
            else { throw DriverError("pair first") }
            if command == "stranger" {
                _ = try await phone.open(host, macKey: macKey, key: Curve25519.KeyAgreement.PrivateKey(),
                                         secret: nil, resume: false)
                emit(["ok": true])
            } else {
                let welcome = try await phone.open(host, macKey: macKey, key: phone.phoneKey, secret: nil,
                                                   resume: words.count >= 2 && words[1] == "resume")
                emit(["ok": true, "resumed": welcome.resumed.map(Int.init)])
            }

        case "attach":
            guard words.count == 3, let id = UInt32(words[1]) else { throw DriverError("attach <stream> <tab>") }
            phone.locked { phone.streams[id] = Phone.StreamState(tab: String(words[2])) }
            try await phone.send(.attach(stream: id, tab: String(words[2])))
            emit(["ok": true])

        case "detach", "resync":
            guard words.count == 2, let id = UInt32(words[1]) else { throw DriverError("\(command) <stream>") }
            if command == "detach" {
                phone.locked { _ = phone.streams.removeValue(forKey: id) }
                try await phone.send(.detach(stream: id))
            } else {
                try await phone.send(.resync(stream: id))
            }
            emit(["ok": true])

        case "verify":
            guard words.count == 2, let id = UInt32(words[1]) else { throw DriverError("verify <stream>") }
            await waitQuiet(phone, stream: id)
            let (tab, seqBefore) = try phone.locked { () throws -> (String, UInt64) in
                guard let stream = phone.streams[id] else { throw DriverError("no stream \(id)") }
                if let failure = stream.failure { throw DriverError(failure) }
                return (stream.tab, stream.lastSeq)
            }
            let reference = try Follower.freshReplica(driver: driver, tab: tab)
            try await Task.sleep(nanoseconds: 200_000_000)
            var result: [String: Any] = try phone.locked {
                guard let stream = phone.streams[id], let replica = stream.replica else {
                    throw DriverError("no snapshot arrived")
                }
                // Frames meanwhile: the two copies were cut at different
                // points; the caller retries.
                if stream.lastSeq != seqBefore { throw DriverError("terminal was not quiet") }
                var result = try compare(replica, reference)
                result["frames"] = stream.frames
                result["snapshots"] = stream.snapshots
                return result
            }
            result["stream"] = Int(id)
            emit(result)

        case "type", "paste":
            guard words.count >= 3 else { throw DriverError("\(command) <tab> <json string>") }
            let json = line.split(separator: " ", maxSplits: 2)[2]
            guard let text = try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed) as? String
            else { throw DriverError("text must be a JSON string") }
            let tab = String(words[1])
            try await phone.send(command == "type" ? .text(tab: tab, text: text) : .paste(tab: tab, text: text))
            emit(["ok": true])

        case "key":
            guard words.count >= 3 else { throw DriverError("key <tab> <name> [mods]") }
            let mods = Link.Key.Mods(rawValue: words.count >= 4 ? UInt8(words[3]) ?? 0 : 0)
            try await phone.send(.key(tab: String(words[1]), key: Link.Key(String(words[2]), mods: mods)))
            emit(["ok": true])

        case "select":
            guard words.count == 2 else { throw DriverError("select <tab>") }
            try await phone.send(.select(tab: String(words[1])))
            emit(["ok": true])

        case "drop":
            phone.drop()
            emit(["ok": true])

        case "ack":
            let seconds = words.count >= 2 ? Double(words[1]) ?? 0 : 0
            phone.locked { phone.ackInterval = seconds > 0 ? seconds : 0.05 }
            emit(["ok": true])

        case "stats":
            guard words.count == 2, let id = UInt32(words[1]) else { throw DriverError("stats <stream>") }
            let stats: [String: Any] = try phone.locked {
                guard let s = phone.streams[id] else { throw DriverError("no stream \(id)") }
                return ["ok": true, "frames": s.frames, "snapshots": s.snapshots, "bytes": s.bytes,
                        "lastSeq": Int(s.lastSeq), "closed": s.closed, "detached": s.detached ?? NSNull(),
                        "maxUnacked": s.maxUnacked, "failure": s.failure ?? NSNull()]
            }
            emit(stats)

        case "tabs":
            let tabs = phone.locked { phone.tabs }
            let data = try JSONEncoder().encode(tabs)
            emit(["ok": true, "tabs": try JSONSerialization.jsonObject(with: data)])

        case "errors":
            let errors = phone.locked { () -> [String] in
                defer { phone.errors.removeAll() }
                return phone.errors
            }
            emit(["ok": true, "errors": errors])

        case "quit":
            phone.drop()
            exit(0)

        default:
            throw DriverError("unknown command \(command)")
        }
    } catch {
        emit(["ok": false, "error": describe(error)])
    }
}
