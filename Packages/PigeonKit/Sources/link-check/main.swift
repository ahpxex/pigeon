import CheckSupport
import CryptoKit
import Foundation
import Network
import PigeonLink
import PigeonPhone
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
//   find <url>                   where MacFinder finds the code's Mac
//                                (Bonjour by id, then the code's addresses)
//   findconnect <url> [nobrowse] reconnect through MacFinder, as the app does
//                                (with the relay the Mac last reported);
//                                nobrowse: the code's addresses only, as
//                                across a VPN with no Bonjour
//   relaypair <url>              pair through the code's relay only
//   relayconnect [resume]        reconnect through the relay the Mac
//                                last reported (Welcome.relay) only
//   relaystranger                connect through the relay with a key the
//                                Mac never saw
//   silent <host:port>           handshake with something that never answers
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
//   watch|unwatch <tab>          follow a tab's agent session
//   agent <tab>                  the session as assembled from updates
//                                (status, exchanges, timeline), and how
//                                many came
//   act <json Link.Agent.Action> act on a session; the Mac's answer
//                                ({"ok": true, "refusal": …|null})
//
// usage: link-check <driver port>

let arguments = CommandLine.arguments
guard arguments.count >= 2, let driverPort = Int(arguments[1]) else {
    FileHandle.standardError.write(Data("usage: link-check <driver port>\n".utf8))
    exit(2)
}
let driver = Driver(port: driverPort)

/// The phone's side is PigeonPhone's MacConnection, the same code the
/// iPhone app runs; this file only adds the command loop and the checks.
final class StandIn: @unchecked Sendable {
    let lock = NSLock()
    let phoneKey = Curve25519.KeyAgreement.PrivateKey()
    // Its own VT core's version, as a real phone reports it.
    let hello = Link.Hello(app: "link-check", device: "link-check",
                           ghostty: ReplicaTerminal.kernelVersion, snapshotFormat: 1)
    var connection: MacConnection?
    /// The Mac's address on this network, when paired over one.
    var host: NWEndpoint?
    /// The relay the Mac last said it's reachable through.
    var relay: URL?
    var errors: [String] = []
    /// Agent updates received, per tab.
    var agentUpdates: [String: Int] = [:]

    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    func paired() throws -> (MacConnection, NWEndpoint) {
        guard let pair = locked({ connection.flatMap { c in host.map { (c, $0) } } }) else {
            throw DriverError("pair over the network first")
        }
        return pair
    }

    func current() throws -> MacConnection {
        guard let connection = locked({ connection }) else { throw DriverError("pair first") }
        return connection
    }

    func learned(_ welcome: Link.Welcome) {
        locked { relay = welcome.relay }
    }

    func adopt(_ connection: MacConnection, host: NWEndpoint?) {
        // The checks look at streams the Mac didn't resume: they must be
        // gone, not quietly attached again.
        connection.reattachLostStreams = false
        connection.onEvent = { [weak self] event in
            guard let self else { return }
            switch event {
            case .error(let text): self.locked { self.errors.append(text) }
            case .agent(let tab): self.locked { self.agentUpdates[tab, default: 0] += 1 }
            default: break
            }
        }
        locked {
            self.connection?.disconnect()
            self.connection = connection
            self.host = host
        }
    }
}

func pairingTarget(_ words: [Substring]) throws -> (PairingCode, NWEndpoint) {
    guard words.count >= 2, let url = URL(string: String(words[1])) else { throw DriverError("pair <url> [host:port]") }
    let code = try PairingCode(url: url)
    let target = words.count >= 3 ? String(words[2]) : code.lan.first
    guard let target, let endpoint = MacFinder.endpoint(hostPort: target) else {
        throw DriverError("no address to connect to")
    }
    return (code, endpoint)
}

/// Wait until a stream has had no frames for `quiet` seconds.
func waitQuiet(_ connection: MacConnection, stream id: UInt32, quiet: TimeInterval = 0.4) async {
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
        let idle = connection.withStream(id) { Date().timeIntervalSince($0.lastFrameAt) } ?? quiet
        if idle >= quiet { return }
        try? await Task.sleep(nanoseconds: 50_000_000)
    }
}

let phone = StandIn()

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
            let connection = MacConnection(phoneKey: phone.phoneKey, macKey: macKey, hello: phone.hello)
            let welcome = try await connection.connect(to: target, pairingSecret: code.secret, resume: false)
            phone.adopt(connection, host: target)
            phone.learned(welcome)
            emit(["ok": true, "mac": welcome.mac, "ghostty": welcome.ghostty,
                  "relay": welcome.relay?.absoluteString ?? NSNull(),
                  "phone": phone.phoneKey.publicKey.rawRepresentation.base64EncodedString()])

        case "relaypair":
            guard words.count == 2, let url = URL(string: String(words[1])) else { throw DriverError("relaypair <url>") }
            let code = try PairingCode(url: url)
            guard let relay = code.relay else { throw DriverError("the code names no relay") }
            let macKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: code.macKey)
            let connection = MacConnection(phoneKey: phone.phoneKey, macKey: macKey, hello: phone.hello)
            let welcome = try await MacFinder.connect(connection, macID: code.macID, hints: [], relay: relay,
                                                      pairingSecret: code.secret, resume: false, browse: false)
            phone.adopt(connection, host: nil)
            phone.learned(welcome)
            emit(["ok": true, "mac": welcome.mac, "route": connection.route?.rawValue ?? NSNull(),
                  "relay": welcome.relay?.absoluteString ?? NSNull(),
                  "phone": phone.phoneKey.publicKey.rawRepresentation.base64EncodedString()])

        case "relayconnect":
            let connection = try phone.current()
            guard let relay = phone.locked({ phone.relay }) else { throw DriverError("the Mac reported no relay") }
            let welcome = try await MacFinder.connect(connection, macID: PairingCode.macID(for: connection.macKey.rawRepresentation),
                                                      hints: [], relay: relay,
                                                      resume: words.count >= 2 && words[1] == "resume", browse: false)
            phone.learned(welcome)
            emit(["ok": true, "route": connection.route?.rawValue ?? NSNull(), "resumed": welcome.resumed.map(Int.init)])

        case "relaystranger":
            let connection = try phone.current()
            guard let relay = phone.locked({ phone.relay }) else { throw DriverError("the Mac reported no relay") }
            let transport = try await RelayTransport.connect(relay: relay, macKey: connection.macKey.rawRepresentation)
            _ = try await MacConnection.probe(over: transport, macKey: connection.macKey,
                                              phoneKey: Curve25519.KeyAgreement.PrivateKey(),
                                              pairingSecret: nil, hello: phone.hello)
            emit(["ok": true])

        case "find":
            guard words.count == 2, let url = URL(string: String(words[1])) else { throw DriverError("find <url>") }
            let code = try PairingCode(url: url)
            let endpoints = await MacFinder.endpoints(macID: code.macID, hints: code.lan)
            let bonjour = endpoints.contains { if case .service = $0 { return true } else { return false } }
            emit(["ok": true, "bonjour": bonjour, "endpoints": endpoints.map { "\($0)" }])

        case "findconnect":
            // Reconnect the paired phone the way the app does: through
            // MacFinder (Bonjour by id, then the code's addresses).
            guard words.count >= 2, let url = URL(string: String(words[1])) else { throw DriverError("findconnect <url> [nobrowse]") }
            let code = try PairingCode(url: url)
            let connection = try phone.current()
            let started = Date()
            let welcome = try await MacFinder.connect(connection, macID: code.macID, hints: code.lan,
                                                      relay: phone.locked({ phone.relay }), resume: true,
                                                      browse: !(words.count >= 3 && words[2] == "nobrowse"))
            phone.learned(welcome)
            emit(["ok": true, "mac": welcome.mac, "seconds": Date().timeIntervalSince(started),
                  "route": connection.route?.rawValue ?? NSNull()])

        case "silent":
            // A handshake with something that accepts the connection and
            // never answers must give up.
            guard words.count == 2, let endpoint = MacFinder.endpoint(hostPort: String(words[1])) else {
                throw DriverError("silent <host:port>")
            }
            let connection = try phone.current()
            let started = Date()
            do {
                _ = try await MacConnection.probe(endpoint, macKey: connection.macKey, phoneKey: phone.phoneKey,
                                                  pairingSecret: nil, hello: phone.hello, timeout: 2)
                emit(["ok": true])
            } catch {
                emit(["ok": false, "error": MacConnection.describe(error), "seconds": Date().timeIntervalSince(started)])
            }

        case "badsecret":
            let (code, target) = try pairingTarget(words)
            let macKey = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: code.macKey)
            var wrong = code.secret
            wrong[0] ^= 1
            _ = try await MacConnection.probe(target, macKey: macKey, phoneKey: Curve25519.KeyAgreement.PrivateKey(),
                                              pairingSecret: wrong, hello: phone.hello)
            emit(["ok": true])

        case "otherkernel":
            guard words.count == 2 else { throw DriverError("otherkernel <version>") }
            let (connection, host) = try phone.paired()
            var hello = phone.hello
            hello.ghostty = String(words[1])
            _ = try await MacConnection.probe(host, macKey: connection.macKey, phoneKey: phone.phoneKey,
                                              pairingSecret: nil, hello: hello)
            emit(["ok": true])

        case "stranger":
            let (connection, host) = try phone.paired()
            _ = try await MacConnection.probe(host, macKey: connection.macKey,
                                              phoneKey: Curve25519.KeyAgreement.PrivateKey(),
                                              pairingSecret: nil, hello: phone.hello)
            emit(["ok": true])

        case "connect":
            let (connection, host) = try phone.paired()
            let welcome = try await connection.connect(to: host, resume: words.count >= 2 && words[1] == "resume")
            phone.learned(welcome)
            emit(["ok": true, "resumed": welcome.resumed.map(Int.init), "relay": welcome.relay?.absoluteString ?? NSNull()])

        case "attach":
            guard words.count == 3, let id = UInt32(words[1]) else { throw DriverError("attach <stream> <tab>") }
            try await phone.current().attach(tab: String(words[2]), as: id)
            emit(["ok": true])

        case "detach", "resync":
            guard words.count == 2, let id = UInt32(words[1]) else { throw DriverError("\(command) <stream>") }
            let connection = try phone.current()
            if command == "detach" {
                try await connection.detach(stream: id)
            } else {
                try await connection.resync(stream: id)
            }
            emit(["ok": true])

        case "verify":
            guard words.count == 2, let id = UInt32(words[1]) else { throw DriverError("verify <stream>") }
            let connection = try phone.current()
            await waitQuiet(connection, stream: id)
            guard let (tab, seqBefore) = try connection.withStream(id, { stream -> (String, UInt64) in
                if let failure = stream.failure { throw DriverError(failure) }
                return (stream.tab, stream.lastSeq)
            }) else { throw DriverError("no stream \(id)") }
            let reference = try Follower.freshReplica(driver: driver, tab: tab)
            try await Task.sleep(nanoseconds: 200_000_000)
            guard var result: [String: Any] = try connection.withStream(id, { stream in
                guard let replica = stream.replica else { throw DriverError("no snapshot arrived") }
                // Frames meanwhile: the two copies were cut at different
                // points; the caller retries.
                if stream.lastSeq != seqBefore { throw DriverError("terminal was not quiet") }
                var result = try compare(replica, reference)
                result["frames"] = stream.frames
                result["snapshots"] = stream.snapshots
                return result
            }) else { throw DriverError("no stream \(id)") }
            result["stream"] = Int(id)
            emit(result)

        case "type", "paste":
            guard words.count >= 3 else { throw DriverError("\(command) <tab> <json string>") }
            let json = line.split(separator: " ", maxSplits: 2)[2]
            guard let text = try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed) as? String
            else { throw DriverError("text must be a JSON string") }
            let tab = String(words[1])
            try await phone.current().send(command == "type" ? .text(tab: tab, text: text) : .paste(tab: tab, text: text))
            emit(["ok": true])

        case "key":
            guard words.count >= 3 else { throw DriverError("key <tab> <name> [mods]") }
            let mods = Link.Key.Mods(rawValue: words.count >= 4 ? UInt8(words[3]) ?? 0 : 0)
            try await phone.current().send(.key(tab: String(words[1]), key: Link.Key(String(words[2]), mods: mods)))
            emit(["ok": true])

        case "select":
            guard words.count == 2 else { throw DriverError("select <tab>") }
            try await phone.current().send(.select(tab: String(words[1])))
            emit(["ok": true])

        case "drop":
            phone.locked { phone.connection }?.disconnect()
            emit(["ok": true])

        case "ack":
            let seconds = words.count >= 2 ? Double(words[1]) ?? 0 : 0
            try phone.current().ackInterval = seconds > 0 ? seconds : 0.05
            emit(["ok": true])

        case "stats":
            guard words.count == 2, let id = UInt32(words[1]) else { throw DriverError("stats <stream>") }
            guard let stats: [String: Any] = try phone.current().withStream(id, { s in
                ["ok": true, "frames": s.frames, "snapshots": s.snapshots, "bytes": s.bytes,
                 "lastSeq": Int(s.lastSeq), "closed": s.closed, "detached": s.detached ?? NSNull(),
                 "maxUnacked": s.maxUnacked, "failure": s.failure ?? NSNull()]
            }) else { throw DriverError("no stream \(id)") }
            emit(stats)

        case "tabs":
            let tabs = phone.locked { phone.connection }?.tabs ?? []
            let data = try JSONEncoder().encode(tabs)
            emit(["ok": true, "tabs": try JSONSerialization.jsonObject(with: data)])

        case "errors":
            let errors = phone.locked { () -> [String] in
                defer { phone.errors.removeAll() }
                return phone.errors
            }
            emit(["ok": true, "errors": errors])

        case "watch", "unwatch":
            guard words.count == 2 else { throw DriverError("\(command) <tab>") }
            let connection = try phone.current()
            if command == "watch" {
                try await connection.watch(tab: String(words[1]))
            } else {
                try await connection.unwatch(tab: String(words[1]))
            }
            emit(["ok": true])

        case "agent":
            guard words.count == 2 else { throw DriverError("agent <tab>") }
            let tab = String(words[1])
            let connection = try phone.current()
            let view = connection.agentView(tab: tab)
            var result: [String: Any] = ["ok": true, "updates": phone.locked { phone.agentUpdates[tab] ?? 0 }]
            if let view {
                let status = try JSONSerialization.jsonObject(with: JSONEncoder().encode(view.status))
                let exchanges = try JSONSerialization.jsonObject(with: JSONEncoder().encode(view.exchanges))
                result["status"] = status
                result["exchanges"] = exchanges
                result["workingFor"] = view.workingFor() ?? NSNull()
                result["timeline"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(view.timeline))
                result["timelineHasOlder"] = view.timelineHasOlder
            }
            emit(result)

        case "act":
            guard let json = line.split(separator: " ", maxSplits: 1).dropFirst().first else {
                throw DriverError("act <json action>")
            }
            let action = try JSONDecoder().decode(Link.Agent.Action.self, from: Data(json.utf8))
            let refusal = try await phone.current().perform(action)
            emit(["ok": true, "refusal": refusal ?? NSNull()])

        case "quit":
            phone.locked { phone.connection }?.disconnect()
            exit(0)

        default:
            throw DriverError("unknown command \(command)")
        }
    } catch {
        emit(["ok": false, "error": MacConnection.describe(error)])
    }
}
