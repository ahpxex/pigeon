import Foundation

/// Text from the model or from tools, made safe to write into the pty.
///
/// The agent's answer is streamed straight into the user's terminal, and
/// the model's words are not trusted: a file or web page it read can
/// steer what it writes. Raw control characters there would let that
/// text drive the terminal — OSC 52 to write the clipboard, OSC 0/2 to
/// retitle the tab, cursor movement or `\r` to redraw earlier lines into
/// a fake prompt, 8-bit C1 controls (U+009B is CSI) to do the same
/// without an ESC, and SOH to forge the confirmation sentinel the shell
/// hook listens for. Only the renderer's own SGR/OSC 8 output may carry
/// escapes; everything that reaches it is passed through here first.
enum TerminalSafeText {
    /// Multi-line text: keeps `\n` and `\t`; drops every other C0
    /// control (including ESC and `\r`), DEL and C1.
    static func text(_ raw: String) -> String {
        filtered(raw) { scalar in
            scalar == "\n" || scalar == "\t" ? scalar : nil
        }
    }

    /// One line (tool status lines, the confirmation prompt and its argv
    /// audit line, error messages): line breaks and tabs become spaces,
    /// other controls are dropped, and — since these lines state what
    /// runs — bidi controls, zero-width and other format characters and
    /// line/paragraph separators are shown as \u{XXXX}, so nothing in
    /// them is invisible or reordered.
    static func line(_ raw: String) -> String {
        let flat = filtered(raw) { scalar in
            scalar == "\n" || scalar == "\t" || scalar == "\r" ? " " : nil
        }
        guard flat.unicodeScalars.contains(where: isInvisibleFormat) else { return flat }
        var out = ""
        for scalar in flat.unicodeScalars {
            if isInvisibleFormat(scalar) {
                out += String(format: "\\u{%04X}", scalar.value)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func isInvisibleFormat(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    /// Schemes a model-written link may carry as an OSC 8 target. ⌘-click
    /// hands the target to the system, and other schemes open apps with
    /// arguments (`x-man-page:`, `vscode:`, `ssh:`); those stay plain text.
    private static let linkSchemes: Set<String> = ["http", "https", "mailto"]

    /// `raw` as an OSC 8 target, or nil when it must not become one.
    static func linkTarget(_ raw: String) -> String? {
        guard !raw.isEmpty,
              raw.unicodeScalars.allSatisfy({ isPrintable($0) && $0 != " " }),
              let scheme = URL(string: raw)?.scheme?.lowercased(),
              linkSchemes.contains(scheme)
        else { return nil }
        return raw
    }

    private static func isPrintable(_ scalar: Unicode.Scalar) -> Bool {
        let value = scalar.value
        return !(value < 0x20 || value == 0x7F || (0x80...0x9F).contains(value))
    }

    /// Unicode scalars, not Characters: "\r\n" is a single Character in
    /// Swift and would slip past a per-Character check.
    private static func filtered(
        _ raw: String, control: (Unicode.Scalar) -> Unicode.Scalar?
    ) -> String {
        guard !raw.unicodeScalars.allSatisfy(isPrintable) else { return raw }
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if isPrintable(scalar) {
                scalars.append(scalar)
            } else if let replacement = control(scalar) {
                scalars.append(replacement)
            }
        }
        return String(scalars)
    }
}
