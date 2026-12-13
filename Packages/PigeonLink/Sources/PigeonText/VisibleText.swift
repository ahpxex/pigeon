import Foundation

/// Text from an agent or a terminal program, made safe to show to the
/// person deciding about it: nothing in it can move the cursor, overwrite
/// or reorder what is shown, or add lines of its own.
public enum VisibleText {
    /// Newlines and tabs stay; every other control, format or line/
    /// paragraph-separator character (ESC, CR, backspace, bidi overrides,
    /// U+2028, ...) is shown as \u{XXXX} so it can't move the cursor,
    /// overwrite text, add lines or reorder what the approver sees.
    public static func visible(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            let category = scalar.properties.generalCategory
            // Zl/Zp (U+2028/U+2029) aren't control characters but render
            // as line breaks in SwiftUI.
            let hidden = category == .control || category == .format
                || category == .lineSeparator || category == .paragraphSeparator
            if hidden, scalar != "\n", scalar != "\t" {
                out += String(format: "\\u{%04X}", scalar.value)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// `visible`, with line breaks shown as ⏎ — for fields that must stay
    /// on one line.
    public static func oneLine(_ text: String) -> String {
        visible(text.trimmingCharacters(in: .whitespacesAndNewlines))
            .replacingOccurrences(of: "\n", with: " ⏎ ")
            .replacingOccurrences(of: "\t", with: " ")
    }
}
