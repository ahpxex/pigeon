import Foundation
import GhosttyKit

extension Ghostty {
    /// The kernel's ordered change feed for one surface
    /// (`patches/ghostty-mirror.patch`): every pty byte the terminal parses,
    /// every resize, a `resync` for changes made without pty bytes (config
    /// colors, clear screen, reset), and complete snapshots cut at an exact
    /// point in that order. A replica that restores a snapshot and then
    /// applies the events after it is identical to the terminal.
    ///
    /// `handler` runs on the kernel's thread with the terminal locked: it
    /// must copy what it needs and return, never wait on anything that
    /// could need the terminal, and never call back into this mirror.
    final class SurfaceMirror: @unchecked Sendable {
        enum Event {
            case output(Data)
            case resize(Resize)
            case resync
            case snapshot(Data)
            /// The surface is gone (tab closed). Sent once, not under the
            /// kernel lock.
            case closed
        }

        struct Resize: Equatable, Codable {
            var cols: UInt16
            var rows: UInt16
            var cellWidth: UInt32
            var cellHeight: UInt32

            init(cols: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) {
                self.cols = cols
                self.rows = rows
                self.cellWidth = cellWidth
                self.cellHeight = cellHeight
            }

            /// The kernel's resize payload: cols u16, rows u16, cell width
            /// u32, cell height u32, little endian.
            init?(littleEndian bytes: Data) {
                guard bytes.count == 12 else { return nil }
                let b = [UInt8](bytes)
                func value(_ offset: Int, _ width: Int) -> UInt32 {
                    (0..<width).reduce(UInt32(0)) { $0 | UInt32(b[offset + $1]) << (8 * $1) }
                }
                self.init(cols: UInt16(value(0, 2)), rows: UInt16(value(2, 2)),
                          cellWidth: value(4, 4), cellHeight: value(8, 4))
            }
        }

        enum SnapshotResult {
            case delivered
            /// The stream is inside an unfinished sequence too long to keep
            /// (a large OSC 52 or image chunk still arriving). Retry soon.
            case retryLater
            case unavailable
        }

        /// Guards `surface`: a snapshot runs off the main thread while the
        /// main thread may be freeing the surface.
        private let lock = NSLock()
        private var surface: ghostty_surface_t?
        private let handler: (Event) -> Void

        init(surface: ghostty_surface_t, handler: @escaping (Event) -> Void) {
            self.surface = surface
            self.handler = handler
            ghostty_surface_mirror_set(
                surface, Self.callback, Unmanaged.passUnretained(self).toOpaque())
        }

        deinit { stop() }

        /// Deliver a complete snapshot through the handler, ordered with
        /// every other event. Must not be called from the handler.
        func snapshot() -> SnapshotResult {
            lock.lock()
            defer { lock.unlock() }
            guard let surface else { return .unavailable }
            switch ghostty_surface_mirror_snapshot(surface) {
            case 0: return .delivered
            case 2: return .retryLater
            default: return .unavailable
            }
        }

        /// Stop the feed because nobody watches any more. After this returns
        /// the kernel holds no pointer to this object and no callback is
        /// running (clearing takes the same lock every callback runs
        /// under). Not from the handler. Safe to call more than once.
        func stop() {
            _ = detach()
        }

        /// The surface is about to be freed: stop the feed and tell the
        /// handler (`closed`). Safe to call more than once.
        func invalidate() {
            if detach() { handler(.closed) }
        }

        private func detach() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard let surface else { return false }
            self.surface = nil
            ghostty_surface_mirror_set(surface, nil, nil)
            return true
        }

        private static let callback: ghostty_mirror_cb = { userdata, event, data, length in
            guard let userdata else { return }
            let mirror = Unmanaged<SurfaceMirror>.fromOpaque(userdata).takeUnretainedValue()
            let bytes = (data != nil && length > 0) ? Data(bytes: data!, count: length) : Data()
            switch event {
            case GHOSTTY_MIRROR_OUTPUT:
                mirror.handler(.output(bytes))
            case GHOSTTY_MIRROR_RESIZE:
                guard let size = Resize(littleEndian: bytes) else { return }
                mirror.handler(.resize(size))
            case GHOSTTY_MIRROR_RESYNC:
                mirror.handler(.resync)
            case GHOSTTY_MIRROR_SNAPSHOT:
                mirror.handler(.snapshot(bytes))
            default:
                // An event this build doesn't know changed the terminal in
                // some way: the only safe answer is a fresh snapshot.
                mirror.handler(.resync)
            }
        }
    }
}

extension Ghostty {
    /// The kernel's version string. A phone's VT core must be built from
    /// the same Ghostty: the snapshot format is still evolving, so equal
    /// format numbers alone don't guarantee the two read it alike.
    static let version: String = {
        let info = ghostty_info()
        guard let pointer = info.version else { return "unknown" }
        let bytes = UnsafeRawBufferPointer(start: pointer, count: Int(info.version_len))
        return String(decoding: bytes, as: UTF8.self)
    }()

    /// The snapshot envelope version this kernel writes
    /// (`src/terminal/snapshot/envelope.zig`, `version`). Not exported
    /// through the C API; bump together with a Ghostty upgrade that
    /// changes it.
    static let snapshotFormat = 1
}
