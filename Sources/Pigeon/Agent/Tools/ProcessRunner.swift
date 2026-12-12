import Darwin
import Foundation

/// Executes an argv pipeline directly — no shell is ever involved, so
/// there is no metacharacter interpretation. Stages are chained with
/// pipes the way a shell would, but by us.
///
/// The whole pipeline runs in its own process group. That is what makes
/// stopping it reliable: a timeout, the output cap, or task cancellation
/// (the user pressed Ctrl+C) signals the *group*, which reaches the
/// grandchildren too — `git fetch` → `ssh`, say — instead of leaving one
/// holding the pipe open so EOF never comes. Output is read as it
/// arrives and capped while reading, so `cat /dev/zero` costs at most
/// the cap, not memory until the timeout.
enum ProcessRunner {
    struct Stage {
        var path: String       // absolute, allowlist-resolved
        var arguments: [String]
        /// Added to (overriding) the app's environment for this stage.
        var environment: [String: String] = [:]
    }

    struct Result {
        var exitCode: Int32
        var output: String
        var truncated = false
        var timedOut = false
        var cancelled = false
    }

    static func run(pipeline: [Stage], cwd: String, timeout: TimeInterval, outputLimit: Int) async -> Result {
        let job = Job()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: job.run(
                        pipeline: pipeline, cwd: cwd, timeout: timeout, outputLimit: outputLimit))
                }
            }
        } onCancel: {
            job.cancel()
        }
    }

    /// One pipeline execution. `cancel()` may arrive from any thread, at
    /// any point — before the spawn, during it, or after exit.
    private final class Job: @unchecked Sendable {
        private let lock = NSLock()
        private var processGroup: pid_t = 0
        private var cancelled = false
        private var finished = false
        private var timedOut = false

        func cancel() {
            lock.lock()
            cancelled = true
            let group = processGroup
            lock.unlock()
            if group > 0 { killpg(group, SIGKILL) }
        }

        private func markTimedOut() {
            lock.lock()
            timedOut = true
            lock.unlock()
        }

        private func signalGroup(_ signal: Int32) {
            lock.lock()
            let group = finished ? 0 : processGroup
            lock.unlock()
            if group > 0 { killpg(group, signal) }
        }

        func run(pipeline: [Stage], cwd: String, timeout: TimeInterval, outputLimit: Int) -> Result {
            guard !pipeline.isEmpty else { return Result(exitCode: -1, output: "empty pipeline") }

            var outputFDs: [Int32] = [-1, -1]
            guard pipe(&outputFDs) == 0 else {
                return Result(exitCode: -1, output: "failed to run: pipe: \(String(cString: strerror(errno)))")
            }
            var pids: [pid_t] = []
            var previousRead: Int32 = -1
            var spawnError: String?

            lock.lock()
            let cancelledEarly = cancelled
            lock.unlock()
            if cancelledEarly {
                close(outputFDs[0]); close(outputFDs[1])
                return Result(exitCode: -1, output: "(cancelled)", cancelled: true)
            }

            for (index, stage) in pipeline.enumerated() {
                let isLast = index == pipeline.count - 1
                var stageFDs: [Int32] = [-1, -1]
                if !isLast, pipe(&stageFDs) != 0 {
                    if previousRead >= 0 { close(previousRead) }
                    spawnError = "pipe: \(String(cString: strerror(errno)))"
                    break
                }
                let stdinFD = previousRead >= 0 ? previousRead : open("/dev/null", O_RDONLY)
                let stdoutFD = isLast ? outputFDs[1] : stageFDs[1]
                let stderrFD = isLast ? outputFDs[1] : open("/dev/null", O_WRONLY)

                lock.lock()
                let group = processGroup
                lock.unlock()
                switch spawn(stage, cwd: cwd, stdin: stdinFD, stdout: stdoutFD, stderr: stderrFD, group: group) {
                case .success(let pid):
                    pids.append(pid)
                    if group == 0 {
                        lock.lock()
                        processGroup = pid
                        let lateCancel = cancelled
                        lock.unlock()
                        if lateCancel { killpg(pid, SIGKILL) }
                    }
                case .failure(let message):
                    spawnError = message
                }

                // The parent keeps none of the children's ends.
                close(stdinFD)
                if !isLast { close(stageFDs[1]); close(stderrFD) }
                previousRead = isLast ? -1 : stageFDs[0]
                if spawnError != nil {
                    if previousRead >= 0 { close(previousRead) }
                    break
                }
            }
            close(outputFDs[1])

            if let spawnError {
                signalGroup(SIGKILL)
                close(outputFDs[0])
                for pid in pids { var status: Int32 = 0; waitpid(pid, &status, 0) }
                return Result(exitCode: -1, output: "failed to run: \(spawnError)")
            }

            // Deadline: terminate, then kill whatever ignored it.
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler { [weak self] in
                self?.markTimedOut()
                self?.signalGroup(SIGTERM)
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { self?.signalGroup(SIGKILL) }
            }
            timer.resume()

            // Read until EOF or the cap; past the cap, stop the pipeline
            // instead of buffering everything it would still print.
            var output = Data()
            var truncated = false
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while true {
                let count = read(outputFDs[0], &buffer, buffer.count)
                if count > 0 {
                    output.append(buffer, count: count)
                    if output.count > outputLimit {
                        truncated = true
                        signalGroup(SIGKILL)
                        break
                    }
                } else if count == 0 || errno != EINTR {
                    break
                }
            }
            close(outputFDs[0])

            var lastStatus: Int32 = 0
            for (index, pid) in pids.enumerated() {
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1, errno == EINTR {}
                if index == pids.count - 1 { lastStatus = status }
            }
            timer.cancel()
            lock.lock()
            finished = true
            let wasCancelled = cancelled
            let timedOut = self.timedOut
            lock.unlock()

            var text = String(decoding: output.prefix(outputLimit), as: UTF8.self)
            if truncated { text += "\n… (output truncated)" }
            if timedOut { text += "\n… (timed out after \(Int(timeout))s)" }
            let exitCode: Int32 = (lastStatus & 0x7F) == 0
                ? (lastStatus >> 8) & 0xFF
                : -(lastStatus & 0x7F)  // killed by a signal
            return Result(
                exitCode: exitCode, output: text,
                truncated: truncated, timedOut: timedOut, cancelled: wasCancelled)
        }

        private enum SpawnOutcome {
            case success(pid_t)
            case failure(String)
        }

        private func spawn(
            _ stage: Stage, cwd: String,
            stdin: Int32, stdout: Int32, stderr: Int32, group: pid_t
        ) -> SpawnOutcome {
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, stdin, STDIN_FILENO)
            posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO)
            posix_spawn_file_actions_addchdir_np(&actions, cwd)

            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            // Own group (0 = new group led by the first stage); close every
            // inherited descriptor except the three above; default signal
            // dispositions so SIGPIPE ends an upstream stage normally.
            var flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)
            posix_spawnattr_setflags(&attributes, flags)
            posix_spawnattr_setpgroup(&attributes, group)
            var allSignals = sigset_t()
            sigfillset(&allSignals)
            posix_spawnattr_setsigdefault(&attributes, &allSignals)
            var noSignals = sigset_t()
            sigemptyset(&noSignals)
            posix_spawnattr_setsigmask(&attributes, &noSignals)
            flags |= Int16(POSIX_SPAWN_SETSIGMASK)
            posix_spawnattr_setflags(&attributes, flags)

            var environment = ProcessInfo.processInfo.environment
            environment.merge(stage.environment) { $1 }
            let argv = [stage.path] + stage.arguments
            let envp = environment.map { "\($0.key)=\($0.value)" }

            var pid: pid_t = 0
            let status = withCStringArray(argv) { cArgv in
                withCStringArray(envp) { cEnvp in
                    posix_spawn(&pid, stage.path, &actions, &attributes, cArgv, cEnvp)
                }
            }
            guard status == 0 else {
                return .failure("\((stage.path as NSString).lastPathComponent): \(String(cString: strerror(status)))")
            }
            return .success(pid)
        }
    }
}

/// NULL-terminated C string array valid for the duration of `body`.
private func withCStringArray<R>(
    _ strings: [String], _ body: ([UnsafeMutablePointer<CChar>?]) -> R
) -> R {
    var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    pointers.append(nil)
    defer { pointers.forEach { free($0) } }
    return body(pointers)
}
