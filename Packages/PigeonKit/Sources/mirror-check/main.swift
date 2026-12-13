import Foundation
import CheckSupport
import PigeonReplica

// Follows one tab of the dev Pigeon through the driver's /mirror routes and
// checks that the replica (snapshot, then every frame after it) equals a
// fresh snapshot of the same terminal. Driven over stdin by
// scripts/mirror-e2e.ts, one command per line, one JSON line back each:
//
//   verify   wait until the tab is quiet, then compare the replica with a
//            fresh snapshot: {"ok", "frames", "bytes", "resizes",
//            "snapshots", "plainEqual", "vtEqual", "diff"?}
//   text     the replica's plain text (all of it): {"text"}
//   screen [N]  the viewport as the phone draws it, N rows of overscan (ReplicaScreen, from the
//            render state): {"text", "cols", "rows", "cursor"?, ...}
//   reflow C [N]  the screen rewrapped to C columns (the phone's reading
//            view), N rows of overscan: {"text", "lines", "rows", "cursor"?,
//            "sourceLines", "alternateScreen"}; "lines" are the logical
//            lines, which must equal "sourceLines"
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
let driver = Driver(port: port)

do {
    let follower = try Follower(driver: driver, tab: tabID)
    defer { follower.cancel() }

    // Follow in the background; commands arrive on stdin.
    let lock = NSLock()
    let screen = ReplicaScreen()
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
                let reference = try Follower.freshReplica(driver: driver, tab: tabID)
                // Anything the live follower got meanwhile means the two
                // were cut at different points; retry rather than misjudge.
                if try follower.poll() > 0 {
                    emit(["ok": false, "error": "terminal was not quiet"]); continue
                }
                var result = try compare(replica, reference)
                result["frames"] = follower.frames
                result["bytes"] = follower.bytes
                result["resizes"] = follower.resizes
                result["snapshots"] = follower.snapshots
                emit(result)
            } catch {
                emit(["ok": false, "error": "\(error)"])
            }
        case "text":
            lock.lock()
            let text = (try? follower.replica?.formatted(.plain)) ?? Data()
            lock.unlock()
            emit(["text": String(decoding: text, as: UTF8.self)])
        case let command where command == "screen" || command.hasPrefix("screen "):
            lock.lock()
            screen.overscanAbove = Int(command.dropFirst(6).trimmingCharacters(in: .whitespaces)) ?? 0
            if let replica = follower.replica { screen.update(from: replica) }
            let frame = screen.frame
            lock.unlock()
            var result: [String: Any] = ["text": frame.plainText, "cols": frame.cols, "rows": frame.rows.count - frame.rowsAbove,
                                         "scrollTotal": frame.scrollbar.total, "atBottom": frame.scrollbar.atBottom,
                                         "rowsAbove": frame.rowsAbove, "captured": frame.rows.count]
            if let cursor = frame.cursor { result["cursor"] = [cursor.x, cursor.y] }
            emit(result)
        case let command where command.hasPrefix("reflow "):
            let parts = command.split(separator: " ").compactMap { Int($0) }
            guard let columns = parts.first else {
                emit(["ok": false, "error": "reflow <columns> [overscan]"])
                continue
            }
            lock.lock()
            screen.overscanAbove = parts.count > 1 ? parts[1] : 0
            if let replica = follower.replica { screen.update(from: replica) }
            let source = screen.frame
            lock.unlock()
            let reflowed = source.reflowed(toColumns: columns).frame
            let text = reflowed.rows.map { row -> String in
                var line = ""
                for cell in row where cell.width != 0 { line += cell.text.isEmpty ? " " : cell.text }
                while line.last == " " { line.removeLast() }
                return line
            }.joined(separator: "\n")
            var result: [String: Any] = ["text": text, "lines": reflowed.logicalLines, "sourceLines": source.logicalLines,
                                         "rows": reflowed.rows.count, "alternateScreen": source.alternateScreen]
            if let cursor = reflowed.cursor { result["cursor"] = [cursor.x, cursor.y] }
            emit(result)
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
