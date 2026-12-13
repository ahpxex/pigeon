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
        allowsSelfSizing = true
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: 46),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -6),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor, constant: -12),
        ])

        func add(_ button: UIButton, _ action: @escaping () -> Void) {
            button.addAction(UIAction { _ in
                UIDevice.current.playInputClick()
                action()
            }, for: .touchUpInside)
            stack.addArrangedSubview(button)
        }
        add(Self.button("esc")) { [weak self] in self?.key("escape") }
        add(Self.button("tab")) { [weak self] in self?.key("tab") }
        add(ctrlButton) { [weak self] in self?.ctrl.toggle() }
        add(altButton) { [weak self] in self?.alt.toggle() }
        add(Self.button(symbol: "arrow.left")) { [weak self] in self?.key("left") }
        add(Self.button(symbol: "arrow.down")) { [weak self] in self?.key("down") }
        add(Self.button(symbol: "arrow.up")) { [weak self] in self?.key("up") }
        add(Self.button(symbol: "arrow.right")) { [weak self] in self?.key("right") }
        for symbol in ["|", "~", "-", "/", "`", "$"] {
            add(Self.button(symbol)) { [weak self] in self?.type(symbol) }
        }
        add(Self.button(symbol: "doc.on.clipboard")) { [weak self] in self?.view?.paste() }
        add(Self.button(symbol: "keyboard.chevron.compact.down")) { [weak self] in
            _ = self?.view?.resignFirstResponder()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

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
        view?.insertText(symbol)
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
