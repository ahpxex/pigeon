import Foundation
import GhosttyVt

/// A terminal that mirrors one on the Mac: restored from the Mac's snapshot,
/// then fed exactly the pty bytes and resizes the Mac's terminal saw after
/// that snapshot's cut. Runs Ghostty's VT core, the same one the Mac uses,
/// so the two stay identical.
///
/// It is a passive copy: it never answers the programs' queries (device
/// attributes, cursor position, colors). The Mac terminal already answered
/// them; a second answer would reach the program as typed input.
///
/// Not thread-safe; use from one thread (or actor).
public final class ReplicaTerminal {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    /// Largest unfinished VT sequence a snapshot may carry; matches the
    /// Mac's `Termio.mirror_continuation_max_bytes`.
    public static let maxContinuationBytes = 256 * 1024

    let handle: GhosttyTerminal

    /// This VT core's version, as `Link.Hello.ghostty`: the Ghostty tag
    /// plus a fingerprint of Pigeon's kernel patches
    /// (`ghostty_kernel_version` in scripts/toolchain.env), the same string
    /// the Mac's kernel reports. The Mac refuses a phone whose core
    /// differs, since the two would read snapshots differently.
    public static let kernelVersion: String = {
        var version = GhosttyString()
        guard ghostty_build_info(GHOSTTY_BUILD_INFO_VERSION_STRING, &version) == GHOSTTY_SUCCESS,
              let pointer = version.ptr
        else { return "unknown" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: version.len), as: UTF8.self)
    }()

    /// Restore a complete snapshot (Ghostty snapshot format, as the Mac's
    /// `snapshot` frame carries it).
    public init(snapshot: Data) throws {
        var decoder: GhosttySnapshotDecoder?
        let created = snapshot.withUnsafeBytes { raw in
            ghostty_snapshot_decoder_new_buf(
                nil, &decoder, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
        guard created == GHOSTTY_SUCCESS, let decoder else {
            throw Failure(description: "snapshot decoder: \(created)")
        }
        defer { ghostty_snapshot_decoder_free(decoder) }
        var limit = Self.maxContinuationBytes
        _ = ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_MAX_CONTINUATION_BYTES, &limit)
        var compress = true
        _ = ghostty_snapshot_decoder_set(decoder, GHOSTTY_SNAPSHOT_DECODER_OPT_COMPRESS_HISTORY, &compress)
        var terminal: GhosttyTerminal?
        let decoded = ghostty_snapshot_decoder_decode(decoder, &terminal)
        guard decoded == GHOSTTY_SUCCESS, let terminal else {
            throw Failure(description: "snapshot is not valid: \(decoded)")
        }
        handle = terminal
        followHolds()
    }

    /// A blank terminal of the given size (tests and tools: a phone's
    /// replica always starts from the Mac's snapshot).
    public init(cols: UInt16, rows: UInt16) throws {
        var terminal: GhosttyTerminal?
        let created = ghostty_terminal_new(nil, &terminal, cols, rows)
        guard created == GHOSTTY_SUCCESS, let terminal else {
            throw Failure(description: "terminal \(cols)x\(rows): \(created)")
        }
        handle = terminal
        followHolds()
    }

    private func followHolds() {
        _ = ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_USERDATA,
                                 UnsafeRawPointer(Unmanaged.passUnretained(self).toOpaque()))
        let onHold: GhosttyTerminalRenderHoldFn = { _, userdata, held in
            guard let userdata else { return }
            let replica = Unmanaged<ReplicaTerminal>.fromOpaque(userdata).takeUnretainedValue()
            replica.holdHandler?(held)
        }
        _ = ghostty_terminal_set(handle, GHOSTTY_TERMINAL_OPT_RENDER_HOLD,
                                 unsafeBitCast(onHold, to: UnsafeRawPointer.self))
    }

    deinit { ghostty_terminal_free(handle) }

    /// Called from `write` when a program starts (`true`) or ends (`false`)
    /// a hold on the screen (synchronized output, mode 2026). When it
    /// starts, the terminal holds exactly the frame the program wants left
    /// on screen: capture it then (`ReplicaScreen` does). Runs inside
    /// `write`; must not write to this terminal.
    public var holdHandler: ((Bool) -> Void)?

    /// Whether a program is holding the screen right now. A snapshot can be
    /// cut in the middle of a hold, whose start was then never seen here.
    public var isHolding: Bool {
        var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2026, false), value: false)
        guard ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_MODE, &mode) == GHOSTTY_SUCCESS else { return false }
        return mode.value
    }

    /// Whether the alternate screen (full-screen programs: vim, htop, less)
    /// is showing. It has no scrollback, and its lines aren't reflowed.
    public var isAlternateScreen: Bool {
        var screen = GHOSTTY_TERMINAL_SCREEN_PRIMARY
        guard ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen) == GHOSTTY_SUCCESS else { return false }
        return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE
    }

    /// Where the viewport is in the scrollable area, in rows: `total` rows
    /// (scrollback plus screen), `offset` of the viewport's first row,
    /// `length` rows visible. Without scrollback (the alternate screen)
    /// total equals length.
    public struct Scrollbar: Equatable, Sendable {
        public var total: Int
        public var offset: Int
        public var length: Int
        public var atBottom: Bool { offset + length >= total }

        public init(total: Int, offset: Int, length: Int) {
            self.total = total; self.offset = offset; self.length = length
        }
    }

    public var scrollbar: Scrollbar {
        var value = GhosttyTerminalScrollbar()
        guard ghostty_terminal_get(handle, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &value) == GHOSTTY_SUCCESS else {
            return Scrollbar(total: 0, offset: 0, length: 0)
        }
        return Scrollbar(total: Int(value.total), offset: Int(value.offset), length: Int(value.len))
    }

    /// Show the scrollable area from `row` (the `scrollbar.offset` space,
    /// clamped). Local to this replica: the Mac's viewport doesn't move.
    /// Output keeps arriving underneath; a viewport above the bottom stays
    /// where it is, one at the bottom follows new output.
    public func scroll(toRow row: Int) {
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_SCROLL_VIEWPORT_ROW
        behavior.value.row = max(0, row)
        ghostty_terminal_scroll_viewport(handle, behavior)
    }

    public func scrollToBottom() {
        var behavior = GhosttyTerminalScrollViewport()
        behavior.tag = GHOSTTY_SCROLL_VIEWPORT_BOTTOM
        ghostty_terminal_scroll_viewport(handle, behavior)
    }

    /// Bytes the Mac terminal parsed, in order.
    public func write(_ bytes: Data) {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            ghostty_terminal_vt_write(handle, base, raw.count)
        }
    }

    /// The Mac terminal's grid changed size.
    public func resize(cols: UInt16, rows: UInt16, cellWidth: UInt32, cellHeight: UInt32) throws {
        let result = ghostty_terminal_resize(handle, cols, rows, cellWidth, cellHeight)
        guard result == GHOSTTY_SUCCESS else {
            throw Failure(description: "resize \(cols)x\(rows): \(result)")
        }
    }

    public enum TextFormat {
        /// Characters only, soft wraps kept as separate lines, trailing
        /// whitespace trimmed.
        case plain
        /// Characters plus every style, color, mode and position as VT
        /// sequences: two terminals in the same state format the same.
        /// Leaves out the working directory (OSC 7): the Mac's kernel
        /// stores it as a parsed path, the VT core as the URL it got; the
        /// phone takes a tab's directory from the Mac anyway.
        case vt
    }

    /// The whole screen (scrollback included) as text.
    public func formatted(_ format: TextFormat) throws -> Data {
        var options = GhosttyFormatterTerminalOptions()
        options.size = MemoryLayout<GhosttyFormatterTerminalOptions>.size
        options.trim = format == .plain
        options.unwrap = false
        options.extra.size = MemoryLayout<GhosttyFormatterTerminalExtra>.size
        options.extra.screen.size = MemoryLayout<GhosttyFormatterScreenExtra>.size
        switch format {
        case .plain:
            options.emit = GHOSTTY_FORMATTER_FORMAT_PLAIN
        case .vt:
            options.emit = GHOSTTY_FORMATTER_FORMAT_VT
            options.extra.palette = true
            options.extra.modes = true
            options.extra.scrolling_region = true
            options.extra.tabstops = true
            options.extra.keyboard = true
            options.extra.screen.cursor = true
            options.extra.screen.style = true
            options.extra.screen.hyperlink = true
            options.extra.screen.protection = true
            options.extra.screen.kitty_keyboard = true
            options.extra.screen.charsets = true
        }
        var formatter: GhosttyFormatter?
        let created = ghostty_formatter_terminal_new(nil, &formatter, handle, options)
        guard created == GHOSTTY_SUCCESS, let formatter else {
            throw Failure(description: "formatter: \(created)")
        }
        defer { ghostty_formatter_free(formatter) }
        var pointer: UnsafeMutablePointer<UInt8>?
        var length = 0
        let formatted = ghostty_formatter_format_alloc(formatter, nil, &pointer, &length)
        guard formatted == GHOSTTY_SUCCESS else {
            throw Failure(description: "format: \(formatted)")
        }
        guard let pointer else { return Data() }
        defer { ghostty_free(nil, pointer, length) }
        return Data(bytes: pointer, count: length)
    }
}
