import PigeonLink
import PigeonPhone
import PigeonReplica
import UIKit

/// How a mirrored tab is laid out on the phone.
enum TerminalLayout: String, CaseIterable {
    /// The primary screen's lines rewrapped to the phone's width, at a
    /// size the user picks (pinch).
    case fit
    /// The Mac's grid as it is, fitted to the width (pinch to zoom in,
    /// then pan).
    case grid

    /// Remembered apart for shell tabs and coding agents' tabs: an agent
    /// (Claude Code, Codex) draws its frame, rules and wrapped paragraphs
    /// on the primary screen for the Mac's width, which rewrapping breaks
    /// up, and on the phone its tab is a chat first — its terminal is
    /// shown as the grid unless the user picks otherwise.
    static func defaultsKey(agent: Bool) -> String { agent ? "agentTerminalLayout" : "terminalLayout" }
    static func standard(agent: Bool) -> TerminalLayout { agent ? .grid : .fit }

    static func preferred(agent: Bool) -> TerminalLayout {
        UserDefaults.standard.string(forKey: defaultsKey(agent: agent)).flatMap(TerminalLayout.init)
            ?? standard(agent: agent)
    }
}

/// One mirrored Mac tab: draws its replica, scrolls its scrollback, and
/// types into it.
///
/// The Mac's grid is the truth: the phone never resizes the Mac's
/// terminal. It shows it one of two ways (TerminalLayout):
///
/// - fit (TerminalView+Fit): the primary screen's lines rewrapped to the
///   phone's width (PhoneLayout), so shell output reads like it was
///   printed for the phone. The default for shell tabs.
/// - grid (TerminalView+Grid): the Mac's grid cell for cell. The default
///   for a coding agent's terminal (its phone view is the chat).
///
/// The alternate screen (vim, htop, less) is always the grid: programs
/// lay it out for the Mac's size, and rewrapping would scramble it.
///
/// Either way the replica's viewport is local (the Mac's doesn't move):
/// scrolling moves it, and at the bottom the view follows new output.
final class TerminalView: UIScrollView, UIScrollViewDelegate, UITextInput {
    let session: MacSession
    let tabID: String
    private(set) var stream: UInt32?
    private var attaching: Task<Void, Never>?

    let canvas = TerminalCanvas()
    private let keyboardBar = KeyboardBar()

    // Text input (TerminalView+TextInput): what an input method is
    // composing, kept on the phone until it is committed.
    var composition = TerminalComposition() {
        didSet {
            canvas.composition = composition.text.isEmpty ? nil : composition
            Automation.compositionChanged(self)
        }
    }
    weak var inputDelegate: UITextInputDelegate?
    var markedTextStyle: [NSAttributedString.Key: Any]?
    lazy var tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)

    /// The user's choice; the alternate screen overrides it.
    var preferredLayout = TerminalLayout.fit {
        didSet { if preferredLayout != oldValue { refresh = true } }
    }
    /// What is on screen now.
    private(set) var shownLayout = TerminalLayout.fit
    /// Where the user's choice for this kind of tab is kept.
    var layoutDefaultsKey = TerminalLayout.defaultsKey(agent: false)

    var grid = GridState()
    var fit = FitState()

    /// The terminal's background, for what surrounds the view (the bars
    /// above it, the status bar, the keyboard): called when it changes.
    var onBackground: ((UIColor) -> Void)?
    /// Whether a program's screen (vim, less) is shown — always as the
    /// grid, whatever the layout picked: called when it changes.
    var onProgramScreen: ((Bool) -> Void)?
    private var programScreen = false
    private var shownBackground: ScreenFrame.Color?

    private var screenVersion = -1
    private var holding = false
    /// Something besides new frames needs a fresh frame: a scroll, a
    /// relayout, a zoom.
    var refresh = true
    /// Offsets set by the view itself (not a drag) aren't scrolls.
    var settingOffset = false
    private var displayLink: CADisplayLink?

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
        accessibilityIdentifier = "terminal"
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardDidChangeFrameNotification,
                     UIResponder.keyboardDidHideNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(keyboardMoved), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Lifecycle

    func attach() {
        attaching = Task { @MainActor in
            let stream = await session.stream(for: tabID)
            guard !Task.isCancelled else { return }
            self.stream = stream
            refresh = true
        }
        let link = CADisplayLink(target: DisplayTarget(self), selector: #selector(DisplayTarget.tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func detach() {
        // Still waiting for the Mac: it lets go of a stream it gets after this.
        attaching?.cancel()
        attaching = nil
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

    /// Rows of `height` that the visible area spans (a partial one counts).
    func visibleRows(of height: CGFloat) -> Int {
        guard height > 0 else { return 0 }
        return Int(ceil(bounds.height / height))
    }

    /// The part content can be read in. The view runs under the
    /// navigation bar and the home indicator (the terminal's background
    /// fills the whole screen, and scrolled text passes under the bar),
    /// but the first row stops below the bar and the live end above the
    /// indicator: the content insets are the safe area.
    var readableHeight: CGFloat { bounds.height - contentInset.top - contentInset.bottom }
    /// The content y at the top of the readable part.
    var readableTop: CGFloat { contentOffset.y + contentInset.top }
    var minOffsetY: CGFloat { -contentInset.top }
    var maxOffsetY: CGFloat { max(minOffsetY, contentSize.height + contentInset.bottom - bounds.height) }
    var maxOffsetX: CGFloat { max(0, contentSize.width - bounds.width) }

    private func tick() {
        guard let stream else { return }
        let arrived = session.frames.take(stream)
        guard arrived || refresh || holding else { return }
        var forced = refresh
        refresh = false
        let preferred = preferredLayout
        var next: (frame: ScreenFrame, version: Int, layout: TerminalLayout)?
        var alternate = false
        session.connection.withStream(stream) { stream in
            guard let replica = stream.replica else { return }
            let layout: TerminalLayout = replica.isAlternateScreen ? .grid : preferred
            alternate = replica.isAlternateScreen
            switch layout {
            case .grid: prepareGridCapture(stream.screen, replica: replica)
            case .fit: prepareFitCapture(stream.screen, replica: replica)
            }
            stream.screen.update(from: replica)
            next = (stream.screen.frame, stream.screen.version, layout)
            holding = stream.screen.isHolding
        }
        guard let next else { return }
        if alternate != programScreen {
            programScreen = alternate
            onProgramScreen?(alternate)
        }
        if next.layout != shownLayout {
            // Into a program's screen or back out: start at the live end.
            shownLayout = next.layout
            grid.follow = true
            fit.following = true
            refresh = true
            forced = true
        }
        guard next.version != screenVersion || forced else { return }
        screenVersion = next.version
        if next.frame.background != shownBackground {
            shownBackground = next.frame.background
            themeChanged(UIColor(next.frame.background))
        }
        switch shownLayout {
        case .grid: showGrid(next.frame)
        case .fit: showFit(next.frame)
        }
        Automation.terminalDrew(self, frame: next.frame)
    }

    /// The view, the keyboard and the bar above it take the terminal's
    /// light or dark: a light keyboard under a dark terminal (or the
    /// other way round) is a band that belongs to neither.
    private func themeChanged(_ background: UIColor) {
        backgroundColor = background
        let style: UIUserInterfaceStyle = background.isDark ? .dark : .light
        keyboardBar.overrideUserInterfaceStyle = style
        let appearance: UIKeyboardAppearance = style == .dark ? .dark : .light
        if keyboardAppearance != appearance {
            keyboardAppearance = appearance
            if isFirstResponder { reloadInputViews() }
        }
        onBackground?(background)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateInsets()
    }

    @objc private func keyboardMoved() { updateInsets() }

    /// The bars above (SwiftUI's safe area); below, whichever reaches
    /// higher into the view: the home indicator's strip, or the keyboard
    /// bar with the keyboard under it.
    ///
    /// The view keeps clear of the keyboard itself, as a text view does,
    /// rather than letting SwiftUI shorten it: SwiftUI sizes it from the
    /// keyboard's reported frame, and with a software keyboard that frame
    /// counts the bar at the height it has on its own at the bottom of the
    /// screen (row and home indicator, 34 pt taller than over the keys) —
    /// the view ended under the bar, or a band above it (iOS 26). The bar
    /// is this view's own, so where it is on screen is exact.
    func updateInsets() {
        var bottom: CGFloat = 0
        if let window {
            let space = window.screen.coordinateSpace
            let shown = convert(bounds, to: space)
            let strip = window.convert(window.bounds, to: space).maxY - window.safeAreaInsets.bottom
            bottom = min(safeAreaInsets.bottom, max(0, shown.maxY - strip))
            if isFirstResponder, keyboardBar.window != nil {
                let bar = keyboardBar.convert(keyboardBar.bounds, to: space)
                bottom = max(bottom, shown.maxY - bar.minY)
            }
        }
        let insets = UIEdgeInsets(top: safeAreaInsets.top, left: 0, bottom: bottom, right: 0)
        if contentInset != insets {
            contentInset = insets
            verticalScrollIndicatorInsets = insets
            refresh = true
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Its size (rotation, the window).
        updateInsets()
        switch shownLayout {
        case .grid: layoutGridSubviews()
        case .fit: layoutFitSubviews()
        }
    }

    // MARK: Scrolling

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !settingOffset else { return }
        switch shownLayout {
        case .grid: gridDidScroll()
        case .fit: fitDidScroll()
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        grid.revealUntil = 0
    }

    /// The row at the top of the readable part (scrollback rows in the
    /// grid, rewrapped rows when fitted), and whether the view follows
    /// new output.
    var scrollPosition: (topRow: Int, following: Bool) {
        switch shownLayout {
        case .grid: return (grid.metrics.height > 0 ? Int((readableTop / grid.metrics.height).rounded()) : 0, grid.follow)
        case .fit: return (fit.metrics.height > 0 ? Int((readableTop / fit.metrics.height).rounded()) : 0, fit.following)
        }
    }

    /// Scrolls so row `row` (as in `scrollPosition`) is at the top, as a
    /// drag would.
    func scroll(toTopRow row: Int) {
        let height = shownLayout == .grid ? grid.metrics.height : fit.metrics.height
        guard height > 0 else { return }
        let y = max(minOffsetY, min(CGFloat(row) * height - contentInset.top, maxOffsetY))
        setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
    }

    /// Moves by `rows` rows (negative: up), as a short drag would.
    func scroll(byRows rows: Int) {
        let height = shownLayout == .grid ? grid.metrics.height : fit.metrics.height
        guard height > 0 else { return }
        let y = max(minOffsetY, min(contentOffset.y + CGFloat(rows) * height, maxOffsetY))
        setContentOffset(CGPoint(x: contentOffset.x, y: y), animated: false)
    }

    /// Back to the live screen, as a drag to the end would.
    func scrollToLive() {
        setContentOffset(CGPoint(x: contentOffset.x, y: maxOffsetY), animated: false)
    }

    @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
        switch shownLayout {
        case .grid: gridPinched(pinch)
        case .fit: fitPinched(pinch)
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
    var keyboardBarFrames: [String: [Double]] { keyboardBar.screenFrames }
    func takeLatchedModifiers() -> Link.Key.Mods { keyboardBar.takeLatchedModifiers() }
    @discardableResult
    func pressBarButton(_ id: String) -> Bool { keyboardBar.press(id) }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        canvas.showsFocus = isFirstResponder
        return became
    }

    override func resignFirstResponder() -> Bool {
        // Leaving the keyboard keeps what was composed, as text fields do.
        finishComposition()
        let resigned = super.resignFirstResponder()
        canvas.showsFocus = isFirstResponder
        updateInsets()
        return resigned
    }

    var autocapitalizationType: UITextAutocapitalizationType = .none
    var autocorrectionType: UITextAutocorrectionType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    // Not .asciiCapable: that hides every keyboard that composes text
    // (Chinese, Japanese, Korean) from the globe key.
    var keyboardType: UIKeyboardType = .default
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var returnKeyType: UIReturnKeyType = .default

    /// Types `text` as the keyboard would, after the latched modifiers
    /// (a single character with Control or Option is a key chord).
    func type(_ text: String) {
        finishComposition()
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

    /// A key from the keyboard bar or a hardware keyboard. Pressed in the
    /// middle of a composition (the bar is outside the input method), the
    /// composition is committed first, as shown.
    func sendKey(_ name: String, mods: Link.Key.Mods = []) {
        finishComposition()
        session.send(.key(tab: tabID, key: Link.Key(name, mods: mods)))
        jumpToBottom()
    }

    func paste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        finishComposition()
        session.send(.paste(tab: tabID, text: text))
        jumpToBottom()
    }

    override func paste(_ sender: Any?) { paste() }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:)) ? UIPasteboard.general.hasStrings : super.canPerformAction(action, withSender: sender)
    }

    /// Typing shows what it does: back to the live screen.
    func jumpToBottom() {
        grid.revealUntil = CACurrentMediaTime() + GridState.revealWindow
        switch shownLayout {
        case .grid:
            guard !grid.follow else { return }
            grid.follow = true
        case .fit:
            guard !fit.following else { return }
            fit.following = true
        }
        refresh = true
    }

    // Hardware keyboards: keys with no text (arrows, Escape, function
    // keys) and Control/Option chords. ⌘ stays with iOS (⌘V pastes).
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // Composing, every key is the input method's: arrows and Tab pick
        // candidates, Escape cancels, Return commits.
        guard composition.text.isEmpty else {
            super.pressesBegan(presses, with: event)
            return
        }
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
