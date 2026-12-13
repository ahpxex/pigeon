import Foundation
import PigeonReplica

// Shared by the command-line checkers (mirror-check, link-check): talking
// to the dev Pigeon's driver, following a tab through its /mirror routes,
// and comparing replicas. Test tooling only; never shipped.

public struct DriverError: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// The dev instance's driver on 127.0.0.1.
public struct Driver: Sendable {
    public let port: Int
    public init(port: Int) { self.port = port }

    public func request(_ method: String, _ path: String, _ body: [String: Any]? = nil) throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        req.httpMethod = method
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        req.timeoutInterval = 10
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { data, response, error in
            if let error { box.result = .failure(error) }
            else if let data, let http = response as? HTTPURLResponse {
                box.result = http.statusCode == 200
                    ? .success(data)
                    : .failure(DriverError("\(path): \(http.statusCode) \(String(decoding: data, as: UTF8.self))"))
            }
            done.signal()
        }.resume()
        done.wait()
        let data = try box.result.get()
        return (try JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private final class ResultBox: @unchecked Sendable {
        var result: Result<Data, Error> = .failure(DriverError("no response"))
    }
}

/// Follows one tab through the driver's /mirror routes: a reference copy
/// that took no network path.
public final class Follower {
    public let driver: Driver
    public let subscription: String
    public private(set) var replica: ReplicaTerminal?
    public private(set) var frames = 0, bytes = 0, resizes = 0, snapshots = 0
    public private(set) var closed = false

    public init(driver: Driver, tab: String?) throws {
        self.driver = driver
        let response = try driver.request("POST", "/mirror/subscribe", tab.map { ["id": $0] } ?? [:])
        guard let token = response["subscription"] as? String else {
            throw DriverError("subscribe: \(response)")
        }
        subscription = token
    }

    /// Apply everything queued; returns how many frames there were.
    @discardableResult
    public func poll() throws -> Int {
        let response = try driver.request("GET", "/mirror/frames?subscription=\(subscription)")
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
                guard let replica else { throw DriverError("output before any snapshot") }
                replica.write(data)
                bytes += data.count
            case "resize":
                guard let replica else { throw DriverError("resize before any snapshot") }
                try replica.resize(
                    cols: UInt16(frame["cols"] as? Int ?? 0), rows: UInt16(frame["rows"] as? Int ?? 0),
                    cellWidth: UInt32(frame["cellWidth"] as? Int ?? 0),
                    cellHeight: UInt32(frame["cellHeight"] as? Int ?? 0))
                resizes += 1
            case "closed":
                closed = true
            default:
                throw DriverError("unknown frame \(frame)")
            }
        }
        return list.count
    }

    /// A fresh snapshot of the tab right now, as a replica.
    public static func freshReplica(driver: Driver, tab: String?) throws -> ReplicaTerminal {
        let fresh = try Follower(driver: driver, tab: tab)
        defer { fresh.cancel() }
        for _ in 0..<100 where fresh.replica == nil {
            try fresh.poll()
            if fresh.replica == nil { Thread.sleep(forTimeInterval: 0.03) }
        }
        guard let replica = fresh.replica else { throw DriverError("fresh snapshot never arrived") }
        return replica
    }

    public func cancel() {
        _ = try? driver.request("POST", "/mirror/unsubscribe", ["subscription": subscription])
    }
}

/// Compare a replica with a reference: plain text and full VT rendering.
public func compare(_ replica: ReplicaTerminal, _ reference: ReplicaTerminal) throws -> [String: Any] {
    let plainA = try replica.formatted(.plain), plainB = try reference.formatted(.plain)
    let vtA = try replica.formatted(.vt), vtB = try reference.formatted(.vt)
    var result: [String: Any] = [
        "ok": plainA == plainB && vtA == vtB,
        "plainEqual": plainA == plainB, "vtEqual": vtA == vtB,
    ]
    if plainA != plainB { result["diff"] = firstDifference(plainA, plainB) }
    else if vtA != vtB { result["diff"] = firstDifference(vtA, vtB) }
    return result
}

/// First line where two texts differ, for a readable failure.
public func firstDifference(_ a: Data, _ b: Data) -> String {
    let left = String(decoding: a, as: UTF8.self).components(separatedBy: "\n")
    let right = String(decoding: b, as: UTF8.self).components(separatedBy: "\n")
    for index in 0..<max(left.count, right.count) {
        let l = index < left.count ? left[index] : "<none>"
        let r = index < right.count ? right[index] : "<none>"
        if l != r { return "line \(index + 1): replica \(l.debugDescription) vs fresh \(r.debugDescription)" }
    }
    return "same lines, different bytes"
}

/// One JSON line on stdout.
public func emit(_ object: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}
