import UIKit

/// The terminal as a text input, so the system's input methods work in it:
/// pinyin, kana, Korean, handwriting and dictation compose text in place
/// (`setMarkedText`) and commit it (`insertText` or `unmarkText`).
///
/// The text being edited lives on the Mac, so the document UIKit sees is
/// only the composition: empty while nothing is being composed. That
/// keeps keyboards from "correcting" what they would read before the
/// caret (two spaces into ". ", capitals after a full stop): there is
/// nothing to read. Composed text is drawn over the cursor on the phone
/// and reaches the Mac once, committed.
///
/// Offsets are UTF-16 units, as UIKit counts.
extension TerminalView {
    // MARK: Typing

    var hasText: Bool {
        // Always: Backspace must reach the Mac with nothing composed.
        true
    }

    func insertText(_ text: String) {
        guard !composition.text.isEmpty else {
            type(text)
            return
        }
        // An input method's commit replaces what it composed.
        composition = TerminalComposition()
        commit(text)
    }

    func deleteBackward() {
        guard !composition.text.isEmpty else {
            sendKey("backspace", mods: takeLatchedModifiers())
            return
        }
        // Input methods edit their composition themselves; a keyboard
        // that deletes in it anyway takes the character before the caret.
        let text = composition.text as NSString
        var removed = composition.selection
        if removed.length == 0 {
            guard removed.location > 0 else { return }
            removed = text.rangeOfComposedCharacterSequence(at: removed.location - 1)
        }
        composition = TerminalComposition(text: text.replacingCharacters(in: removed, with: ""),
                                          selection: NSRange(location: removed.location, length: 0))
    }

    // MARK: Composition

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        let text = markedText ?? ""
        composition = TerminalComposition(text: text, selection: Self.clamp(selectedRange, to: text) ?? Self.end(of: text))
        if !text.isEmpty { jumpToBottom() }
    }

    func unmarkText() {
        let text = composition.text
        composition = TerminalComposition()
        if !text.isEmpty { commit(text) }
    }

    /// Commits what is being composed, as shown, when something outside
    /// the input method needs the terminal (a key on the bar, paste,
    /// leaving): the input method is told its composition is gone.
    func finishComposition() {
        guard !composition.text.isEmpty else { return }
        let text = composition.text
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        composition = TerminalComposition()
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
        commit(text)
    }

    /// Composed text, committed: text, never a chord — Control or Option
    /// latched on the bar stays for the next key.
    private func commit(_ text: String) {
        session.send(.text(tab: tabID, text: text))
        jumpToBottom()
    }

    var markedTextRange: UITextRange? {
        composition.text.isEmpty ? nil : TerminalTextRange(NSRange(location: 0, length: length))
    }

    var selectedTextRange: UITextRange? {
        get { TerminalTextRange(composition.selection) }
        set {
            guard let range = (newValue as? TerminalTextRange)?.range,
                  let clamped = Self.clamp(range, to: composition.text) else { return }
            composition.selection = clamped
        }
    }

    // MARK: The document (the composition)

    private var length: Int { (composition.text as NSString).length }

    func text(in range: UITextRange) -> String? {
        guard let range = (range as? TerminalTextRange)?.range,
              let clamped = Self.clamp(range, to: composition.text) else { return nil }
        return (composition.text as NSString).substring(with: clamped)
    }

    func replace(_ range: UITextRange, withText text: String) {
        guard !composition.text.isEmpty else {
            // Nothing composed: the document is empty, any replacement is
            // typing.
            insertText(text)
            return
        }
        guard let range = (range as? TerminalTextRange)?.range,
              let clamped = Self.clamp(range, to: composition.text) else { return }
        let replaced = (composition.text as NSString).replacingCharacters(in: clamped, with: text)
        composition = TerminalComposition(
            text: replaced, selection: NSRange(location: clamped.location + (text as NSString).length, length: 0))
    }

    var beginningOfDocument: UITextPosition { TerminalTextPosition(0) }
    var endOfDocument: UITextPosition { TerminalTextPosition(length) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = offset(of: fromPosition), let to = offset(of: toPosition) else { return nil }
        return TerminalTextRange(NSRange(location: min(from, to), length: abs(to - from)))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let start = self.offset(of: position) else { return nil }
        let moved = start + offset
        return (0...length).contains(moved) ? TerminalTextPosition(moved) : nil
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .left: return self.position(from: position, offset: -offset)
        case .right: return self.position(from: position, offset: offset)
        default: return nil  // One line: nothing above or below.
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        let a = offset(of: position) ?? 0, b = offset(of: other) ?? 0
        return a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        (offset(of: toPosition) ?? 0) - (offset(of: from) ?? 0)
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        switch direction {
        case .left, .up: return range.start
        default: return range.end
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let at = offset(of: position) else { return nil }
        switch direction {
        case .left, .up: return TerminalTextRange(NSRange(location: 0, length: at))
        default: return TerminalTextRange(NSRange(location: at, length: length - at))
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .leftToRight
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    // MARK: Geometry (where input methods put their candidates)

    var textInputView: UIView { self }

    func firstRect(for range: UITextRange) -> CGRect {
        guard let range = (range as? TerminalTextRange)?.range else { return cursorRect }
        let start = caretX(at: range.location), end = caretX(at: NSMaxRange(range))
        let caret = cursorRect
        return CGRect(x: caret.minX + start, y: caret.minY, width: max(end - start, 1), height: caret.height)
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        let caret = cursorRect
        return CGRect(x: caret.minX + caretX(at: offset(of: position) ?? 0), y: caret.minY, width: 2, height: caret.height)
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }

    func closestPosition(to point: CGPoint) -> UITextPosition? { endOfDocument }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? { range.end }

    func characterRange(at point: CGPoint) -> UITextRange? { nil }

    /// The cursor's cell (or the composition drawn over it), in the view.
    private var cursorRect: CGRect {
        if let frame = canvas.compositionFrame { return canvas.convert(frame, to: self) }
        if let cursor = canvas.screen.cursor {
            let metrics = canvas.metrics
            let cell = CGRect(x: CGFloat(cursor.x) * metrics.width, y: CGFloat(cursor.y) * metrics.height,
                              width: metrics.width, height: metrics.height)
            return canvas.convert(cell, to: self)
        }
        return CGRect(x: bounds.minX, y: bounds.maxY - contentInset.bottom - 20, width: 2, height: 20)
    }

    /// How far into the drawn composition the caret at `offset` is.
    private func caretX(at offset: Int) -> CGFloat {
        let text = composition.text as NSString
        let prefix = text.substring(to: max(0, min(offset, text.length)))
        return (prefix as NSString).size(withAttributes: [.font: canvas.metrics.regular]).width
    }

    // MARK: Helpers

    private func offset(of position: UITextPosition) -> Int? {
        (position as? TerminalTextPosition)?.offset
    }

    private static func clamp(_ range: NSRange, to text: String) -> NSRange? {
        let length = (text as NSString).length
        guard range.location != NSNotFound, range.location <= length else { return nil }
        return NSRange(location: range.location, length: min(range.length, length - range.location))
    }

    private static func end(of text: String) -> NSRange {
        NSRange(location: (text as NSString).length, length: 0)
    }
}

/// A place in the composition (UTF-16 offset).
final class TerminalTextPosition: UITextPosition {
    let offset: Int
    init(_ offset: Int) { self.offset = offset }
}

/// A part of the composition.
final class TerminalTextRange: UITextRange {
    let range: NSRange
    init(_ range: NSRange) { self.range = range }
    override var start: UITextPosition { TerminalTextPosition(range.location) }
    override var end: UITextPosition { TerminalTextPosition(NSMaxRange(range)) }
    override var isEmpty: Bool { range.length == 0 }
}
