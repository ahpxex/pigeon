import Foundation
import PigeonReplica

// Follows one tab of the dev Pigeon through the driver's /mirror routes and
// checks that the replica (snapshot, then every frame after it) equals a
// fresh snapshot of the same terminal. Driven over stdin by
// scripts/mirror-e2e.ts, one command per line, one JSON line back each:
//
//   verify   wait until the tab is quiet, then compare the replica with a
//            fresh snapshot: {"ok", "frames", "bytes", "resizes",
//            "snapshots", "plainEqual", "vtEqual", "diff"?}
//   text     the replica's plain text: {"text"}
//   slow N   poll only every N seconds (a phone on a slow link), 0 = normal
//   quit
//
// usage: mirror-check <driver port> [tab id]

let arguments = CommandLine.arguments
let port: Int = {
    guard arguments.count >= 2, let port = Int(arguments[1]) else {
        FileHandle.standardError.write(Data("usage: mirror-check <driver port> [tab id]\n".utf8))
        exit(2)
    }
    return port
}()
let tabID = arguments.count >= 3 ? arguments[2] : nil

struct DriverError: Error { let message: String }

func request(_ method: String, _ path: String, _ body: [String: Any]? = nil) throws -> [String: Any] {
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
    req.httpMethod = method
    if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
    req.timeoutInterval = 10
    var result: Result<Data, Error> = .failure(DriverError(message: "no response"))
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.dataTask(with: req) { data, response, error in
        if let error { result = .failure(error) }
        else if let data, let http = response as? HTTPURLResponse {
            result = http.statusCode == 200
                ? .success(data)
                : .failure(DriverError(message: "\(path): \(http.statusCode) \(String(decoding: data, as: UTF8.self))"))
        }
        done.signal()
    }.resume()
    done.wait()
    let data = try result.get()
    return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

final class Follower {
    let subscription: String
    var replica: ReplicaTerminal?
    var frames = 0, bytes = 0, resizes = 0, snapshots = 0
    var closed = false

    init(tab: String?) throws {
        let response = try request("POST", "/mirror/subscribe", tab.map { ["id": $0] } ?? [:])
        guard let token = response["subscription"] as? String else {
            throw DriverError(message: "subscribe: \(response)")
        }
        subscription = token
    }

    /// Apply everything queued; returns how many frames there were.
    @discardableResult
    func poll() throws -> Int {
        let response = try request("GET", "/mirror/frames?subscription=\(subscription)")
        let list = response["frames"] as? [[String: Any]] ?? []
        for frame in list {
            frames += 1
            switch frame["kind"] as? String {
            case "snapshot":
                let data = Data(base64Encoded: frame["data"] as? String ?? "") ?? Data()
                replica = try ReplicaTerminal(snapshot: data)
                snapshots += 1
            case "output":
                let data = Data(base64Encoded: frame["data"] as? String ?? "") ?? Data()
                guard let replica else { throw DriverError(message: "output before any snapshot") }
                replica.write(data)
                bytes += data.count
            case "resize":
                guard let replica else { throw DriverError(message: "resize before any snapshot") }
                try replica.resize(
                    cols: UInt16(frame["cols"] as? Int ?? 0), rows: UInt16(frame["rows"] as? Int ?? 0),
                    cellWidth: UInt32(frame["cellWidth"] as? Int ?? 0),
                    cellHeight: UInt32(frame["cellHeight"] as? Int ?? 0))
                resizes += 1
            case "closed":
                closed = true
            default:
                throw DriverError(message: "unknown frame \(frame)")
            }
        }
        return list.count
    }

    func cancel() {
        _ = try? request("POST", "/mirror/unsubscribe", ["subscription": subscription])
    }
}

func emit(_ object: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

/// First line where two texts differ, for a readable failure.
func firstDifference(_ a: Data, _ b: Data) -> String {
    let left = String(decoding: a, as: UTF8.self).components(separatedBy: "\n")
    let right = String(decoding: b, as: UTF8.self).components(separatedBy: "\n")
    for index in 0..<max(left.count, right.count) {
        let l = index < left.count ? left[index] : "<none>"
        let r = index < right.count ? right[index] : "<none>"
        if l != r { return "line \(index + 1): replica \(l.debugDescription) vs fresh \(r.debugDescription)" }
    }
    return "same lines, different bytes"
}

do {
    let follower = try Follower(tab: tabID)
    defer { follower.cancel() }

    // Follow in the background; commands arrive on stdin.
    let lock = NSLock()
    var failure: String?
    var pollInterval: TimeInterval = 0.03
    let pollThread = Thread {
        while true {
            lock.lock()
            do { try follower.poll() } catch { failure = "\(error)" }
            let stop = follower.closed || failure != nil
            lock.unlock()
            if stop { return }
            lock.lock()
            let interval = pollInterval
            lock.unlock()
            Thread.sleep(forTimeInterval: interval)
        }
    }
    pollThread.start()

    while let line = readLine() {
        switch line.trimmingCharacters(in: .whitespaces) {
        case "verify":
            lock.lock()
            defer { lock.unlock() }
            if let failure { emit(["ok": false, "error": failure]); continue }
            if follower.closed { emit(["ok": false, "closed": true]); continue }
            // Quiet: nothing for 400 ms. Then any fresh snapshot is cut at
            // the same point as the replica.
            var quietSince = Date()
            let deadline = Date().addingTimeInterval(20)
            while Date().timeIntervalSince(quietSince) < 0.4, Date() < deadline {
                if (try? follower.poll()) ?? 0 > 0 { quietSince = Date() }
                Thread.sleep(forTimeInterval: 0.05)
            }
            guard let replica = follower.replica else {
                emit(["ok": false, "error": "no snapshot arrived"]); continue
            }
            do {
                let fresh = try Follower(tab: tabID)
                defer { fresh.cancel() }
                var waited = 0
                while fresh.replica == nil, waited < 100 {
                    try fresh.poll(); Thread.sleep(forTimeInterval: 0.03); waited += 1
                }
                guard let reference = fresh.replica else {
                    emit(["ok": false, "error": "fresh snapshot never arrived"]); continue
                }
                // Anything the live follower got meanwhile means the two
                // were cut at different points; retry rather than misjudge.
                if try follower.poll() > 0 {
                    emit(["ok": false, "error": "terminal was not quiet"]); continue
                }
                let plainA = try replica.formatted(.plain), plainB = try reference.formatted(.plain)
                let vtA = try replica.formatted(.vt), vtB = try reference.formatted(.vt)
                var result: [String: Any] = [
                    "ok": plainA == plainB && vtA == vtB,
                    "frames": follower.frames, "bytes": follower.bytes,
                    "resizes": follower.resizes, "snapshots": follower.snapshots,
                    "plainEqual": plainA == plainB, "vtEqual": vtA == vtB,
                ]
                if plainA != plainB { result["diff"] = firstDifference(plainA, plainB) }
                else if vtA != vtB { result["diff"] = firstDifference(vtA, vtB) }
                emit(result)
            } catch {
                emit(["ok": false, "error": "\(error)"])
            }
        case "text":
            lock.lock()
            let text = (try? follower.replica?.formatted(.plain)) ?? Data()
            lock.unlock()
            emit(["text": String(decoding: text, as: UTF8.self)])
        case let command where command.hasPrefix("slow "):
            let seconds = Double(command.dropFirst(5)) ?? 0
            lock.lock()
            pollInterval = seconds > 0 ? seconds : 0.03
            lock.unlock()
            emit(["ok": true])
        case "quit":
            exit(0)
        default:
            emit(["ok": false, "error": "unknown command \(line)"])
        }
    }
} catch {
    emit(["ok": false, "error": "\(error)"])
    exit(1)
}
