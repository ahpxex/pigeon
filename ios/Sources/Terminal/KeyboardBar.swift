import PigeonLink
import UIKit

/// The row above the keyboard with the keys a phone keyboard lacks:
/// Escape, Tab, Control and Option (latched for the next key, tap again
/// to release), arrows, a few symbols that are deep in the iOS keyboard's
/// layers, paste, and hiding the keyboard.
final class KeyboardBar: UIInputView {
    weak var view: TerminalView?
    private var ctrl = false { didSet { ctrlButton.isSelected = ctrl } }
    private var alt = false { didSet { altButton.isSelected = alt } }
    private let ctrlButton = KeyboardBar.button("ctrl")
    private let altButton = KeyboardBar.button("alt")

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 46), inputViewStyle: .keyboard)
        // The height comes from the constraints (the row above the safe
        // area's bottom), as the system lays the bar out where it shows
        // it: over the keyboard, or at the bottom of the screen.
        autoresizingMask = .flexibleHeight
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        // Within the safe area: without a software keyboard (a hardware
        // one is attached) the bar sits at the bottom of the screen, over
        // the home indicator and between the rounded corners.
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor),
            scroll.heightAnchor.constraint(equalToConstant: Self.rowHeight),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -6),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor, constant: -12),
        ])

        func add(_ id: String, _ button: UIButton, _ action: @escaping () -> Void) {
            button.accessibilityIdentifier = "bar-\(id)"
            button.addAction(UIAction { _ in
                UIDevice.current.playInputClick()
                action()
            }, for: .touchUpInside)
            stack.addArrangedSubview(button)
        }
        add("esc", Self.button("esc")) { [weak self] in self?.key("escape") }
        add("tab", Self.button("tab")) { [weak self] in self?.key("tab") }
        add("ctrl", ctrlButton) { [weak self] in self?.ctrl.toggle() }
        add("alt", altButton) { [weak self] in self?.alt.toggle() }
        add("left", Self.button(symbol: "arrow.left")) { [weak self] in self?.key("left") }
        add("down", Self.button(symbol: "arrow.down")) { [weak self] in self?.key("down") }
        add("up", Self.button(symbol: "arrow.up")) { [weak self] in self?.key("up") }
        add("right", Self.button(symbol: "arrow.right")) { [weak self] in self?.key("right") }
        for symbol in ["|", "~", "-", "/", "`", "$"] {
            add(symbol, Self.button(symbol)) { [weak self] in self?.type(symbol) }
        }
        add("paste", Self.button(symbol: "doc.on.clipboard")) { [weak self] in self?.view?.paste() }
        add("hide", Self.button(symbol: "keyboard.chevron.compact.down")) { [weak self] in
            _ = self?.view?.resignFirstResponder()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private static let rowHeight: CGFloat = 46

    // No height of its own: the constraints give it.
    override var intrinsicContentSize: CGSize { .zero }

    // The terminal keeps its rows clear of wherever the bar is.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        view?.updateInsets()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        view?.updateInsets()
    }

    /// Control/Option latched for the next key (shown, not consumed).
    var latched: Link.Key.Mods {
        var mods: Link.Key.Mods = []
        if ctrl { mods.insert(.ctrl) }
        if alt { mods.insert(.alt) }
        return mods
    }

    /// Taps a button as a finger would: `bar-<id>` (esc, tab, ctrl, alt,
    /// left, down, up, right, the symbols, paste, hide). For automation.
    @discardableResult
    func press(_ id: String) -> Bool {
        guard let button = findButton("bar-\(id)") else { return false }
        button.sendActions(for: .touchUpInside)
        return true
    }

    /// Where the bar and its first and last buttons are on screen (for
    /// automation: they must be on it, clear of the home indicator).
    var screenFrames: [String: [Double]] {
        func onScreen(_ view: UIView) -> [Double] {
            guard let window = view.window else { return [] }
            let rect = view.convert(view.bounds, to: window.screen.coordinateSpace)
            return [rect.minX, rect.minY, rect.width, rect.height].map(Double.init)
        }
        var frames = ["bar": onScreen(self)]
        if let first = findButton("bar-esc") { frames["first"] = onScreen(first) }
        if let last = findButton("bar-tab") { frames["second"] = onScreen(last) }
        frames["safeArea"] = [safeAreaInsets.top, safeAreaInsets.left, safeAreaInsets.bottom, safeAreaInsets.right].map(Double.init)
        return frames
    }

    /// Control/Option latched for the next key, released by using them.
    func takeLatchedModifiers() -> Link.Key.Mods {
        var mods: Link.Key.Mods = []
        if ctrl { mods.insert(.ctrl) }
        if alt { mods.insert(.alt) }
        ctrl = false
        alt = false
        return mods
    }

    private func key(_ name: String) {
        view?.sendKey(name, mods: takeLatchedModifiers())
    }

    private func type(_ symbol: String) {
        view?.type(symbol)
    }

    private static func button(_ title: String? = nil, symbol: String? = nil) -> UIButton {
        var configuration = UIButton.Configuration.gray()
        configuration.cornerStyle = .medium
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        if let title {
            configuration.attributedTitle = AttributedString(title, attributes: AttributeContainer([
                .font: UIFont.monospacedSystemFont(ofSize: 15, weight: .medium),
            ]))
        }
        if let symbol {
            configuration.image = UIImage(systemName: symbol,
                                          withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        }
        let button = UIButton(configuration: configuration)
        button.configurationUpdateHandler = { button in
            var updated = button.configuration
            updated?.baseBackgroundColor = button.isSelected ? .tintColor : nil
            updated?.baseForegroundColor = button.isSelected ? .white : .label
            button.configuration = updated
        }
        return button
    }
}

extension KeyboardBar: UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

private extension UIView {
    func findButton(_ identifier: String) -> UIButton? {
        if let button = self as? UIButton, button.accessibilityIdentifier == identifier { return button }
        for subview in subviews {
            if let found = subview.findButton(identifier) { return found }
        }
        return nil
    }
}
