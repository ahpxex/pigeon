import Foundation

/// Follows a transcript as the agent appends to it and reports the
/// timeline each time it changes — on file-system events, never by
/// polling.
///
/// It reads the last `initialBytes` (8 MiB) of the file (from the first line
/// break in it) — reading further back, up to 8 times as much, while the
/// window isn't full and stops at an entry that wasn't read (a long turn's
/// tool output can fill 8 MiB before reaching the prompt that started
/// it) — then whatever is appended, a complete line at a time. A
/// file that shrinks or is replaced is read again from scratch. A file
/// that doesn't exist yet is waited for by watching its directory.
///
/// A file can go on from part of another (TranscriptBase: a Codex
/// rollout after a rewind). When the whole file fits in what's read, the
/// rest of the span is read from the kept part of the files before it,
/// oldest first, into the same reader; those parts don't change, so they
/// are read when the file is opened and only this file is watched. When
/// the history before it can't be read, the reader is told it starts
/// part-way (TranscriptReader.startsMidFile).
///
/// Everything runs on the file's own queue; `onChange` is called there.
public final class TranscriptFile: @unchecked Sendable {
    /// A line longer than this is skipped rather than buffered.
    static let lineLimit = 32 << 20

    public let url: URL
    private let limit: Int
    private let budget: Int
    private let initialBytes: off_t
    private let makeReader: () -> TranscriptReader
    private let base: (Data, URL) -> TranscriptBase
    private let onChange: (TranscriptWindow) -> Void
    private let queue: DispatchQueue

    private var reader: TranscriptReader
    private var source: DispatchSourceFileSystemObject?
    private var watchingDirectory = false
    private var fd: Int32 = -1
    private var offset: off_t = 0
    /// The last bytes read, ending at `offset`: a file rewritten in place
    /// can be longer than what was read, so its size alone doesn't show it.
    private var readTail = Data()
    private var pending = Data()
    private var skippingLine = false
    /// The file's first line, which says what it goes on from, wasn't
    /// complete when it was opened: open it again once it is.
    private var historyPending = false
    private var last: TranscriptWindow?
    private var cancelled = false

    public init(url: URL, limit: Int = 200, budget: Int = 512 << 10, initialBytes: off_t = 8 << 20,
                reader: @escaping () -> TranscriptReader,
                base: @escaping (_ firstLine: Data, _ file: URL) -> TranscriptBase = { _, _ in .none },
                onChange: @escaping (TranscriptWindow) -> Void) {
        self.url = url; self.limit = limit; self.budget = budget; self.initialBytes = initialBytes
        self.makeReader = reader; self.base = base; self.onChange = onChange
        self.reader = reader()
        queue = DispatchQueue(label: "dev.ahpx.pigeon.transcript")
    }

    public convenience init(source: TranscriptSource, onChange: @escaping (TranscriptWindow) -> Void) {
        self.init(url: source.url, reader: source.format.makeReader, base: source.base(after:of:), onChange: onChange)
    }

    public func start() {
        queue.async { [self] in open() }
    }

    public func cancel() {
        queue.async { [self] in
            cancelled = true
            stopWatching()
        }
    }

    /// Runs `body` on the file's queue after everything queued before it
    /// (tests wait on this).
    func sync(_ body: () -> Void) { queue.sync(execute: body) }

    // MARK: Reading

    private func open() {
        guard !cancelled else { return }
        stopWatching()
        reader = makeReader()
        offset = 0
        readTail = Data()
        pending = Data()
        skippingLine = false
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            publish()
            if errno == ENOENT { watchDirectory() }
            return
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            publish()
            return
        }
        fd = descriptor
        watch(descriptor, events: [.write, .extend, .attrib, .delete, .rename, .revoke])
        var span = initialBytes
        var history: History?
        defer { history?.close() }
        historyPending = false
        while true {
            reader = makeReader()
            readTail = Data()
            pending = Data()
            let moreBefore: Bool
            if info.st_size > span {
                offset = info.st_size - span
                skippingLine = true
                reader.startsMidFile()
                moreBefore = true
            } else {
                offset = 0
                skippingLine = false
                if history == nil { history = History(head: descriptor, url: url, base: base) }
                historyPending = history!.pending
                moreBefore = readHistory(history!, span: span - info.st_size)
            }
            guard readToEnd() else { return open() }
            // Read further back only while there is more before, within
            // the limit, and the window wants it.
            guard moreBefore, span < initialBytes * 8,
                  reader.window(limit: limit, budget: budget).cutShort
            else { break }
            span *= 2
            guard fstat(descriptor, &info) == 0 else { break }
        }
        publish()
    }

    // MARK: History before the file

    /// The kept parts of the files this one goes on from, nearest first.
    private struct History {
        static let depthLimit = 16
        var parts: [(fd: Int32, end: off_t)] = []
        /// There's history before `parts` that can't be read.
        var unreadable = false
        /// The file's own first line isn't all there yet.
        var pending = false

        init(head: Int32, url: URL, base: (Data, URL) -> TranscriptBase) {
            var current = (fd: head, url: url)
            var seen: Set<String> = [url.path]
            for _ in 0..<Self.depthLimit {
                let line: Data
                switch TranscriptFile.firstLine(of: current.fd) {
                case .line(let data):
                    line = data
                case .incomplete where current.fd == head:
                    pending = true
                    return
                case .incomplete, .tooLong:
                    // A file whose first line can't be read may go on
                    // from anything.
                    unreadable = true
                    return
                }
                switch base(line, current.url) {
                case .none:
                    return
                case .unreadable:
                    unreadable = true
                    return
                case .file(let next, let end):
                    let fd = Darwin.open(next.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                    var info = stat()
                    guard seen.insert(next.path).inserted, fd >= 0, fstat(fd, &info) == 0,
                          info.st_mode & S_IFMT == S_IFREG, info.st_size >= end
                    else {
                        if fd >= 0 { Darwin.close(fd) }
                        unreadable = true
                        return
                    }
                    parts.append((fd, end))
                    current = (fd, next)
                }
            }
            unreadable = true
        }

        func close() { for part in parts { Darwin.close(part.fd) } }
    }

    /// Reads the last `span` bytes of the history into the reader, oldest
    /// first; true when there's more of it before that.
    private func readHistory(_ history: History, span: off_t) -> Bool {
        var remaining = span
        var ranges: [(fd: Int32, from: off_t, to: off_t)] = []
        var cut = false
        for part in history.parts {
            guard remaining > 0 else { cut = true; break }
            let take = min(part.end, remaining)
            ranges.append((part.fd, part.end - take, part.end))
            remaining -= take
            if take < part.end { cut = true; break }
        }
        if cut || history.unreadable { reader.startsMidFile() }
        for range in ranges.reversed() { read(range.fd, from: range.from, to: range.to) }
        return cut
    }

    /// Feeds bytes `from..<to` of `fd` to the reader, a whole line at a
    /// time (a line cut at either end is dropped).
    private func read(_ fd: Int32, from: off_t, to: off_t) {
        pending = Data()
        skippingLine = from > 0
        var position = from
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while position < to {
            let wanted = Int(min(off_t(buffer.count), to - position))
            let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, wanted, position) }
            guard count > 0 else { break }
            position += off_t(count)
            consume(buffer[0..<count])
        }
        pending = Data()
        skippingLine = false
    }

    enum FirstLine: Equatable {
        case line(Data)
        /// The file ends before the first line does (or is empty).
        case incomplete
        /// No line break in the first megabyte (Codex's are under 30 KB).
        case tooLong
    }

    static func firstLine(of fd: Int32) -> FirstLine {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        var line = Data()
        var position: off_t = 0
        while line.count < 1 << 20 {
            let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, position) }
            guard count > 0 else { return .incomplete }
            if let newline = buffer[0..<count].firstIndex(of: UInt8(ascii: "\n")) {
                return .line(line + buffer[0..<newline])
            }
            line.append(contentsOf: buffer[0..<count])
            position += off_t(count)
        }
        return .tooLong
    }

    private func readAppended() {
        guard readToEnd() else { return open() }
        if historyPending, case .line = Self.firstLine(of: fd) { return open() }
        publish()
    }

    /// Reads what's past `offset`; false when the file was truncated or
    /// rewritten (read it again from scratch).
    private func readToEnd() -> Bool {
        var info = stat()
        guard fd >= 0, fstat(fd, &info) == 0 else { return true }
        if info.st_size < offset || !stillHolds() { return false }
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset) }
            guard count > 0 else { break }
            offset += off_t(count)
            readTail = Data(readTail.suffix(max(0, Self.tailLength - count)) + buffer[max(0, count - Self.tailLength)..<count])
            consume(buffer[0..<count])
        }
        return true
    }

    private static let tailLength = 64

    private func stillHolds() -> Bool {
        guard !readTail.isEmpty else { return true }
        var bytes = [UInt8](repeating: 0, count: readTail.count)
        let count = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset - off_t(readTail.count)) }
        return count == readTail.count && Data(bytes) == readTail
    }

    private func consume(_ bytes: ArraySlice<UInt8>) {
        var start = bytes.startIndex
        while let newline = bytes[start...].firstIndex(of: UInt8(ascii: "\n")) {
            let piece = bytes[start..<newline]
            if skippingLine {
                skippingLine = false
                pending.removeAll()
            } else if pending.isEmpty {
                if !piece.isEmpty { reader.ingest(Data(piece)) }
            } else {
                pending.append(contentsOf: piece)
                reader.ingest(pending)
                pending.removeAll()
            }
            start = newline + 1
        }
        guard !skippingLine, start < bytes.endIndex else { return }
        pending.append(contentsOf: bytes[start...])
        if pending.count > Self.lineLimit {
            pending.removeAll()
            skippingLine = true
        }
    }

    private func publish() {
        let window = fd >= 0 ? reader.window(limit: limit, budget: budget) : .empty
        guard window != last else { return }
        last = window
        onChange(window)
    }

    // MARK: Watching

    private func watch(_ descriptor: Int32, events: DispatchSource.FileSystemEvent) {
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events, queue: queue)
        source.setEventHandler { [weak self, unowned source] in
            guard let self, !self.cancelled else { return }
            if self.watchingDirectory {
                self.open()
            } else if !source.data.isDisjoint(with: [.delete, .rename, .revoke]) {
                self.open()
            } else {
                self.readAppended()
            }
        }
        source.setCancelHandler { close(descriptor) }
        self.source = source
        source.resume()
    }

    /// The file isn't there yet: open it when its directory changes.
    private func watchDirectory() {
        let directory = Darwin.open(url.deletingLastPathComponent().path, O_EVTONLY | O_CLOEXEC)
        guard directory >= 0 else { return }
        watchingDirectory = true
        watch(directory, events: [.write, .delete, .rename, .revoke])
    }

    private func stopWatching() {
        source?.cancel()  // closes the descriptor it watches
        source = nil
        fd = -1
        watchingDirectory = false
    }
}
