import Darwin
import Foundation

/// HTTP/1.1 over a unix domain socket — the transport behind the `pigeon`
/// CLI (RemoteControl). One request per connection: `POST /cli` with
/// `{"argv": [...], "cwd": "..."}`, answered by ControlCommands.
///
/// Trust boundary: the socket file is 0600 and every peer's uid must
/// equal ours (getpeereid). A unix socket is unreachable from browsers,
/// so none of the TCP-side defenses (token, Host, Origin) apply. The
/// peer's pid is resolved too, so commands can refuse callers running
/// inside this Pigeon instance's own terminals (an agent approving its
/// own tool request).
final class ControlServer {
    enum ServerError: LocalizedError {
        case system(String)

        var errorDescription: String? {
            switch self {
            case .system(let message): return "Remote control socket: \(message)"
            }
        }
    }

    private let socketPath: String
    private var acceptSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "pigeon.control-server")

    private static let maxBodyBytes = 1 << 20

    init(socketPath: String) {
        self.socketPath = socketPath
    }

    deinit { stop() }

    func start() throws {
        // Clients connect by this path, so it has to fit sun_path.
        let capacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard socketPath.utf8.count < capacity else {
            throw ServerError.system("path too long: \(socketPath)")
        }

        try FileManager.default.createDirectory(
            atPath: (socketPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true)
        // A socket file left by a previous run of this variant (one app
        // instance per bundle id, so it can't be live).
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ServerError.system("socket(): \(errnoString())") }

        // 0600 before anyone can connect: bind into a private (0700)
        // staging directory, chmod there, then rename into place. A
        // process-wide umask() would do it in one step but races every
        // other thread creating files meanwhile.
        let staging = (socketPath as NSString).deletingLastPathComponent
            + "/.control-\(getpid())-\(UUID().uuidString.prefix(8))"
        guard mkdir(staging, 0o700) == 0 else {
            let message = errnoString()
            close(fd)
            throw ServerError.system("mkdir(\(staging)): \(message)")
        }
        defer { rmdir(staging) }
        let stagedPath = staging + "/s"
        var stagedAddress = sockaddr_un()
        stagedAddress.sun_family = sa_family_t(AF_UNIX)
        let stagedBytes = Array(stagedPath.utf8)
        guard stagedBytes.count < capacity else {
            close(fd)
            throw ServerError.system("path too long: \(stagedPath)")
        }
        withUnsafeMutableBytes(of: &stagedAddress.sun_path) { buffer in
            buffer.copyBytes(from: stagedBytes)
            buffer[stagedBytes.count] = 0
        }
        let bound = withUnsafePointer(to: &stagedAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0,
              chmod(stagedPath, 0o600) == 0,
              rename(stagedPath, socketPath) == 0
        else {
            let message = errnoString()
            close(fd)
            unlink(stagedPath)
            throw ServerError.system("bind(\(socketPath)): \(message)")
        }
        guard listen(fd, 16) == 0 else {
            let message = errnoString()
            close(fd)
            unlink(socketPath)
            throw ServerError.system("listen(): \(message)")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

        // The source owns the descriptor: handlers capture it, the cancel
        // handler closes it, and nothing else reads or writes it.
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptPending(on: fd) }
        source.setCancelHandler { close(fd) }
        source.resume()
        acceptSource = source
        Ghostty.logger.info("remote control listening on \(self.socketPath)")
    }

    func stop() {
        guard let source = acceptSource else { return }
        acceptSource = nil
        source.cancel()
        unlink(socketPath)
    }

    // MARK: Connections

    private func acceptPending(on listenFD: Int32) {
        while true {
            let client = accept(listenFD, nil, nil)
            guard client >= 0 else { return }
            configure(client)
            guard let peer = Self.peer(of: client), peer.uid == getuid() else {
                close(client)
                continue
            }
            // Now, while the caller is certainly still connected: the
            // later the walk, the likelier a link in the chain is gone.
            let origin = ProcessAncestry.origin(of: peer.pid, app: getpid())
            DispatchQueue.global(qos: .userInitiated).async {
                self.serve(client, origin: origin)
            }
        }
    }

    private func configure(_ fd: Int32) {
        // macOS hands accepted sockets the listener's O_NONBLOCK; reads
        // here are blocking with a timeout.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // Neither a client that never finishes its request nor one that
        // never reads the answer may hold a worker thread forever.
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    private static func peer(of fd: Int32) -> (uid: uid_t, pid: pid_t)? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        var pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 else { return nil }
        return (uid, pid)
    }

    private func serve(_ fd: Int32, origin: ProcessAncestry.Origin) {
        let request: LocalHTTP.Request
        switch Self.readRequest(fd) {
        case .success(let parsed):
            request = parsed
        case .failure(let response):
            Self.write(response, to: fd)
            return
        }
        guard request.method == "POST", request.path == "/cli" else {
            Self.write(LocalHTTP.Response(status: 404, text: "pigeon: unknown endpoint\n"), to: fd)
            return
        }
        guard let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let argv = json["argv"] as? [String]
        else {
            Self.write(LocalHTTP.Response(status: 400, text: "pigeon: body must be {\"argv\": [...]}\n"), to: fd)
            return
        }
        let cwd = json["cwd"] as? String
        Task { @MainActor in
            let response = await ControlCommands.run(argv: argv, cwd: cwd, caller: origin)
            DispatchQueue.global(qos: .userInitiated).async {
                Self.write(LocalHTTP.Response(status: response.status, text: response.body), to: fd)
            }
        }
    }

    private enum ReadOutcome {
        case success(LocalHTTP.Request)
        case failure(LocalHTTP.Response)
    }

    private static func readRequest(_ fd: Int32) -> ReadOutcome {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            switch LocalHTTP.parse(data, maxBodyBytes: maxBodyBytes) {
            case .complete(let request):
                return .success(request)
            case .invalid(let status, let reason):
                return .failure(LocalHTTP.Response(status: status, text: "pigeon: \(reason)\n"))
            case .incomplete:
                break
            }
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else {
                return .failure(LocalHTTP.Response(status: 400, text: "pigeon: incomplete request\n"))
            }
            data.append(buffer, count: count)
        }
    }

    /// Write the whole response (blocking, bounded by SO_SNDTIMEO), then
    /// close the connection.
    private static func write(_ response: LocalHTTP.Response, to fd: Int32) {
        response.serialized.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
        close(fd)
    }
}

private func errnoString() -> String {
    String(cString: strerror(errno))
}

/// Parent-process walk via sysctl(KERN_PROC_PID).
enum ProcessAncestry {
    /// sysctl(KERN_PROC_PID) works for every process, including root-owned
    /// ones like /usr/bin/login (proc_name() fails for those).
    private static func info(of pid: pid_t) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        return info
    }

    static func parent(of pid: pid_t) -> pid_t? {
        info(of: pid)?.kp_eproc.e_ppid
    }

    static func name(of pid: pid_t) -> String? {
        guard var info = info(of: pid) else { return nil }
        return withUnsafeBytes(of: &info.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Whether a pty's foreground process group is a program the tab's
    /// shell started, rather than the shell itself. The surface's process
    /// tree is app → [login] → shell → program: count the hops from the
    /// group leader up to the app, not counting login.
    static func isShellJob(foregroundGroup leader: pid_t, app: pid_t) -> Bool {
        var hops = 0
        var current = leader
        for _ in 0..<64 {
            if current == app { return hops >= 2 }
            guard current > 1, let process = info(of: current) else { return false }
            let parent = process.kp_eproc.e_ppid
            guard parent != current else { return false }
            if name(of: current) != "login" { hops += 1 }
            current = parent
        }
        return false
    }

    /// Whether `pid` or one of its ancestors (below the app) is in
    /// process group `group`. A hook's reporter is a child of the agent
    /// (or the agent itself), possibly in a group of its own, so the
    /// agent's group shows up somewhere along its parents.
    static func lineage(of pid: pid_t, app: pid_t, includesGroup group: pid_t) -> Bool {
        var current = pid
        for _ in 0..<64 {
            guard current > 1, current != app, let process = info(of: current) else { return false }
            if process.kp_eproc.e_pgid == group { return true }
            let parent = process.kp_eproc.e_ppid
            guard parent != current else { return false }
            current = parent
        }
        return false
    }

    struct Ancestor: Equatable {
        let pid: pid_t
        let group: pid_t
        let name: String
    }

    /// `pid` and its parents, nearest first, up to the app or launchd
    /// (neither included), or up to a process that has exited.
    /// `insideApp`: the walk ended at the app — `pid` runs in a Pigeon tab.
    static func chain(of pid: pid_t, app: pid_t) -> (ancestors: [Ancestor], insideApp: Bool) {
        var result: [Ancestor] = []
        var current = pid
        for _ in 0..<64 {
            if current == app { return (result, true) }
            guard current > 1, let process = info(of: current) else { break }
            result.append(Ancestor(pid: current, group: process.kp_eproc.e_pgid, name: name(of: current) ?? "?"))
            let parent = process.kp_eproc.e_ppid
            guard parent != current else { break }
            current = parent
        }
        return (result, false)
    }

    /// Where a caller runs relative to this app's process tree.
    enum Origin {
        /// The chain of parents reaches launchd without passing the app.
        case outside
        /// The app is an ancestor: a Pigeon tab (or something it started).
        case insidePigeon
        /// The chain broke (a process in it already exited) or looped;
        /// callers must treat this like `insidePigeon`, not `outside`.
        case unknown
    }

    static func origin(of pid: pid_t, app: pid_t) -> Origin {
        var current = pid
        for _ in 0..<64 {
            if current == app { return .insidePigeon }
            if current == 1 { return .outside }
            guard current > 1, let parent = parent(of: current), parent != current else {
                return .unknown
            }
            current = parent
        }
        return .unknown
    }
}
