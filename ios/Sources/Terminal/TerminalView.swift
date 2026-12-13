import PigeonLink
import PigeonPhone
import PigeonReplica
import UIKit

/// One mirrored Mac tab: draws its replica, scrolls its scrollback, and
/// types into it.
///
/// The Mac's grid is the truth: the phone never resizes the Mac's
/// terminal. The grid is drawn at a font size that fits its width (pinch
/// to zoom in, then pan). Vertically the scroll view spans the whole
/// scrollback; the replica's own viewport (local, the Mac's doesn't move)
/// follows the visible part, and rows above it come from overscan when the
/// phone has room for more rows than the Mac. At the bottom it follows new
/// output.
final class TerminalView: UIScrollView, UIScrollViewDelegate, UIKeyInput, UITextInputTraits {
    let session: MacSession
    let tabID: String
    private(set) var stream: UInt32?

    private let canvas = TerminalCanvas()
    private let keyboardBar = KeyboardBar()
    private var metrics = CellMetrics(size: 10)
    private var zoom: CGFloat = 1
    private var screen = ScreenFrame.empty
    private var screenVersion = -1
    private var follow = true
    private var holding = false
    /// Something besides new frames needs a fresh frame: a scroll, a
    /// relayout, a zoom.
    private var refresh = true
    private var wantedRow: Int?
    private var settingOffset = false
    private var displayLink: CADisplayLink?
    private var pinchStart: (zoom: CGFloat, point: CGPoint, anchor: CGPoint)?

    static let maxFontSize: CGFloat = 30

    init(session: MacSession, tabID: String) {
        self.session = session
        self.tabID = tabID
        super.init(frame: .zero)
        delegate = self
        addSubview(canvas)
        alwaysBounceVertical = true
        showsHorizontalScrollIndicator = false
        keyboardDismissMode = .interactive
        contentInsetAdjustmentBehavior = .never
        keyboardBar.view = self
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Lifecycle

    func attach() {
        Task { @MainActor in
            stream = await session.stream(for: tabID)
            refresh = true
        }
        let link = CADisplayLink(target: DisplayTarget(self), selector: #selector(DisplayTarget.tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func detach() {
        displayLink?.invalidate()
        displayLink = nil
        session.release(tab: tabID)
        stream = nil
    }

    /// CADisplayLink retains its target; this breaks the cycle.
    private final class DisplayTarget {
        weak var view: TerminalView?
        init(_ view: TerminalView) { self.view = view }
        @objc func tick() { view?.tick() }
    }

    // MARK: Frames

    private var visibleRows: Int {
        guard metrics.height > 0 else { return 0 }
        return Int(ceil(bounds.height / metrics.height))
    }

    private func tick() {
        guard let stream else { return }
        let arrived = session.frames.take(stream)
        guard arrived || refresh || holding else { return }
        let forced = refresh
        refresh = false
        let visible = visibleRows
        let wanted = wantedRow
        let follow = follow
        var next: (ScreenFrame, Int)?
        session.connection.withStream(stream) { stream in
            guard let replica = stream.replica else { return }
            let viewport = replica.scrollbar.length
            stream.screen.overscanAbove = max(0, visible - viewport) + 1
            if follow {
                replica.scrollToBottom()
            } else if let wanted {
                replica.scroll(toRow: wanted)
            }
            stream.screen.update(from: replica)
            next = (stream.screen.frame, stream.screen.version)
            holding = stream.screen.isHolding
        }
        wantedRow = nil
        guard let (frame, version) = next, version != screenVersion || forced else { return }
        screenVersion = version
        show(frame)
        Automation.terminalDrew(self, frame: frame)
    }

    private func show(_ frame: ScreenFrame) {
        let reshaped = frame.cols != screen.cols
        screen = frame
        if reshaped || metrics.size == 0 { fitFont() }
        layoutGrid()
        canvas.show(frame, metrics: metrics)
    }

    /// The font size that fits the grid's width, times the zoom.
    private func fitFont() {
        guard screen.cols > 0, bounds.width > 0 else { return }
        let fit = bounds.width / (CGFloat(screen.cols) * CellMetrics.widthPerPoint)
        let size = min(Self.maxFontSize, max(fit, fit * zoom))
        if abs(size - metrics.size) > 0.01 { metrics = CellMetrics(size: size) }
    }

    private func layoutGrid() {
        guard screen.cols > 0 else { return }
        let width = CGFloat(screen.cols) * metrics.width
        let total = max(screen.scrollbar.total, screen.rows.count - screen.rowsAbove)
        let height = CGFloat(total) * metrics.height
        settingOffset = true
        defer { settingOffset = false }
        contentSize = CGSize(width: width, height: height)
        let top = CGFloat(screen.scrollbar.offset - screen.rowsAbove) * metrics.height
        canvas.frame = CGRect(x: 0, y: top, width: width, height: CGFloat(screen.rows.count) * metrics.height)
        if follow { scrollToBottomEdge() }
    }

    private var maxOffsetY: CGFloat { max(0, contentSize.height - bounds.height) }

    private func scrollToBottomEdge() {
        let target = CGPoint(x: contentOffset.x, y: maxOffsetY)
        if contentOffset != target { contentOffset = target }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = metrics.size
        fitFont()
        if metrics.size != size || canvas.frame.width == 0 {
            layoutGrid()
            refresh = true
        } else if follow, !isTracking, !isDecelerating {
            settingOffset = true
            scrollToBottomEdge()
            settingOffset = false
        }
        if visibleRows > screen.rows.count { refresh = true }
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !settingOffset, metrics.height > 0, screen.cols > 0 else { return }
        follow = contentOffset.y >= maxOffsetY - metrics.height / 2
        if !follow {
            // Put the replica's viewport so it (plus overscan above)
            // covers what's visible.
            let viewport = screen.scrollbar.length
            let top = Int(floor(contentOffset.y / metrics.height))
            wantedRow = max(0, min(top + max(0, visibleRows - viewport), screen.scrollbar.total - viewport))
        }
        refresh = true
    }

    /// The scrollback row at the top of the visible area, and whether the
    /// view follows new output.
    var scrollPosition: (topRow: Int, following: Bool) {
        (metrics.height > 0 ? Int((contentOffset.y / metrics.height).rounded()) : 0, follow)
    }

    /// Scrolls so scrollback row `row` is at the top, as a drag would.
    func scroll(toTopRow row: Int) {
        guard metrics.height > 0 else { return }
        let y = max(0, min(CGFloat(row) * metrics.height, maxOffsetY))
        setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
    }

    /// Back to the live screen, as a drag to the end would.
    func scrollToLive() {
        setContentOffset(CGPoint(x: contentOffset.x, y: maxOffsetY), animated: false)
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch pinch.state {
        case .began:
            let point = pinch.location(in: self)
            pinchStart = (zoom, point, CGPoint(x: point.x / max(contentSize.width, 1),
                                               y: point.y / max(contentSize.height, 1)))
        case .changed:
            guard let start = pinchStart, screen.cols > 0 else { return }
            let fit = bounds.width / (CGFloat(screen.cols) * CellMetrics.widthPerPoint)
            zoom = max(1, min(start.zoom * pinch.scale, Self.maxFontSize / max(fit, 1)))
            fitFont()
            layoutGrid()
            // Keep the content under the fingers where it was.
            let finger = pinch.location(in: self)
            let anchored = CGPoint(x: start.anchor.x * contentSize.width, y: start.anchor.y * contentSize.height)
            let offset = CGPoint(x: anchored.x - (finger.x - contentOffset.x),
                                 y: anchored.y - (finger.y - contentOffset.y))
            contentOffset = CGPoint(x: max(0, min(offset.x, contentSize.width - bounds.width)),
                                    y: max(0, min(offset.y, maxOffsetY)))
            canvas.show(screen, metrics: metrics)
            refresh = true
        default:
            pinchStart = nil
        }
    }

    @objc func tapped() {
        if isFirstResponder { resignFirstResponder() } else { becomeFirstResponder() }
    }

    // MARK: Keyboard

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { keyboardBar }

    /// The keyboard bar's latched modifiers, and tapping its buttons
    /// (`KeyboardBar.press`), for automation.
    var latchedModifiers: Link.Key.Mods { keyboardBar.latched }
    @discardableResult
    func pressBarButton(_ id: String) -> Bool { keyboardBar.press(id) }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        canvas.showsFocus = isFirstResponder
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        canvas.showsFocus = isFirstResponder
        return resigned
    }

    var autocapitalizationType: UITextAutocapitalizationType = .none
    var autocorrectionType: UITextAutocorrectionType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var returnKeyType: UIReturnKeyType = .default

    var hasText: Bool { true }

    func insertText(_ text: String) {
        let mods = keyboardBar.takeLatchedModifiers()
        if !mods.isEmpty, text.count == 1, let key = RemoteKeys.key(for: text.first!) {
            sendKey(key.name, mods: key.shift ? mods.union(.shift) : mods)
            return
        }
        if mods.contains(.alt) {
            // Alt with something no key on a US layout types: the
            // traditional meaning, Escape first.
            sendKey("escape")
        }
        session.send(.text(tab: tabID, text: text))
        jumpToBottom()
    }

    func deleteBackward() {
        sendKey("backspace", mods: keyboardBar.takeLatchedModifiers())
    }

    func sendKey(_ name: String, mods: Link.Key.Mods = []) {
        session.send(.key(tab: tabID, key: Link.Key(name, mods: mods)))
        jumpToBottom()
    }

    func paste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        session.send(.paste(tab: tabID, text: text))
        jumpToBottom()
    }

    override func paste(_ sender: Any?) { paste() }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:)) ? UIPasteboard.general.hasStrings : super.canPerformAction(action, withSender: sender)
    }

    /// Typing shows what it does: back to the live screen.
    private func jumpToBottom() {
        guard !follow else { return }
        follow = true
        refresh = true
    }

    // Hardware keyboards: keys with no text (arrows, Escape, function
    // keys) and Control/Option chords. ⌘ stays with iOS (⌘V pastes).
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled: Set<UIPress> = []
        for press in presses {
            guard let key = press.key, let (name, mods) = RemoteKeys.hardware(key) else {
                unhandled.insert(press)
                continue
            }
            sendKey(name, mods: mods)
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }
}
