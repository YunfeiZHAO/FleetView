import SwiftTerm
import UIKit

/// The accessory key bar above the software keyboard on the Terminal tab: the keys a phone
/// keyboard does not have, and the symbols it hides two layers deep.
///
/// It scrolls sideways with full-size keys: thirteen keys squeezed into one screen width came out
/// 26 pt wide, under Apple's 44 pt minimum, and a miss on "⌃C" typed "↓" into the agent instead.
///
/// ⌃ arms SwiftTerm's own `controlModifier`, so the next key — on this bar *or the software
/// keyboard* — is sent as its control character (⌃ then "r" is reverse search). The first version
/// kept its own flag that only applied to the bar's keys, so ⌃ + a typed letter did nothing.
final class KeyBar: UIInputView {
    private weak var termView: SwiftTerm.TerminalView?

    private enum Key {
        case send(String, String)                // title, bytes
        case ctrl
        case paste, copy, hide
    }

    private static let keys: [Key] = [
        .send("esc", "\u{1b}"),
        .ctrl,
        .send("tab", "\t"),
        .send("⌃C", "\u{03}"),
        .send("↑", "\u{1b}[A"),
        .send("↓", "\u{1b}[B"),
        .send("←", "\u{1b}[D"),
        .send("→", "\u{1b}[C"),
        .send("⏎", "\r"),
        .send("|", "|"),
        .send("~", "~"),
        .send("/", "/"),
        .send("-", "-"),
        .send("`", "`"),
        .send("⌃D", "\u{04}"),
        .send("⌃Z", "\u{1a}"),
        .send("PgUp", "\u{1b}[5~"),
        .send("PgDn", "\u{1b}[6~"),
        .send("Home", "\u{1b}[H"),
        .send("End", "\u{1b}[F"),
        .paste,
        .copy,
    ]

    init(termView: SwiftTerm.TerminalView) {
        self.termView = termView
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: 48), inputViewStyle: .keyboard)
        allowsSelfSizing = true

        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)

        for key in Self.keys {
            stack.addArrangedSubview(button(for: key))
        }

        // Hide stays put at the right edge, outside the scroll: it is how you get the screen back.
        let hide = button(for: .hide)
        hide.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(hide)

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.trailingAnchor.constraint(equalTo: hide.leadingAnchor, constant: -4),
            hide.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -6),
            hide.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -6),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -6),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor, constant: -12),
        ])

        // SwiftTerm clears controlModifier after the next key; follow it so the key un-lights.
        // Selector-based: removed with the view, so no token to drop from a nonisolated deinit.
        NotificationCenter.default.addObserver(self, selector: #selector(ctrlReset),
                                               name: .terminalViewControlModifierReset, object: termView)
    }

    @objc private func ctrlReset() { paintCtrl(false) }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 48)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    private func button(for key: Key) -> UIButton {
        var config = UIButton.Configuration.gray()
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        let title: String
        var image: UIImage?
        switch key {
        case .send(let t, _): title = t
        case .ctrl: title = "⌃ ctrl"
        case .paste: title = ""; image = UIImage(systemName: "doc.on.clipboard")
        case .copy: title = ""; image = UIImage(systemName: "doc.on.doc")
        case .hide: title = ""; image = UIImage(systemName: "keyboard.chevron.compact.down")
        }
        config.attributedTitle = AttributedString(title, attributes: AttributeContainer([
            .font: UIFont.monospacedSystemFont(ofSize: 15, weight: .medium),
        ]))
        config.image = image
        config.baseForegroundColor = .label
        let b = UIButton(configuration: config)
        b.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        switch key {
        case .send(let t, let bytes):
            b.accessibilityLabel = Self.spoken(t)
            b.addAction(UIAction { [weak self] _ in self?.send(bytes) }, for: .touchUpInside)
        case .ctrl:
            b.accessibilityLabel = "Control"
            b.addAction(UIAction { [weak self] _ in self?.toggleCtrl() }, for: .touchUpInside)
            b.tag = Self.ctrlTag     // the one stateful key: its colour follows the modifier
        case .paste:
            b.accessibilityLabel = "Paste"
            b.addAction(UIAction { [weak self] _ in self?.termView?.paste(nil) }, for: .touchUpInside)
        case .copy:
            b.accessibilityLabel = "Copy selection"
            b.addAction(UIAction { [weak self] _ in self?.copySelection() }, for: .touchUpInside)
        case .hide:
            b.accessibilityLabel = "Hide keyboard"
            b.addAction(UIAction { [weak self] _ in _ = self?.termView?.resignFirstResponder() }, for: .touchUpInside)
        }
        return b
    }

    private static let ctrlTag = 7301

    private func send(_ bytes: String) {
        UIDevice.current.playInputClick()
        var seq = bytes
        if termView?.controlModifier == true, seq.count == 1, let s = seq.unicodeScalars.first,
           (0x40...0x7f).contains(s.value) {
            // A bar key armed with ⌃ becomes its control byte, like the keyboard's letters do.
            seq = String(UnicodeScalar(UInt8(s.value & 0x1f)))
        }
        termView?.controlModifier = false
        termView?.send(txt: seq)
    }

    private func toggleCtrl() {
        guard let termView else { return }
        UIDevice.current.playInputClick()
        termView.controlModifier.toggle()
        paintCtrl(termView.controlModifier)
    }

    private func paintCtrl(_ on: Bool) {
        if let b = viewWithTag(Self.ctrlTag) as? UIButton {
            var c = b.configuration
            c?.baseBackgroundColor = on ? .systemBlue : nil
            c?.baseForegroundColor = on ? .white : .label
            b.configuration = c
        }
    }

    private func copySelection() {
        if let text = termView?.getSelection(), !text.isEmpty {
            UIPasteboard.general.string = text
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    private static func spoken(_ t: String) -> String {
        switch t {
        case "esc": return "Escape"
        case "tab": return "Tab"
        case "⌃C": return "Control C"
        case "⌃D": return "Control D"
        case "⌃Z": return "Control Z"
        case "↑": return "Up arrow"
        case "↓": return "Down arrow"
        case "←": return "Left arrow"
        case "→": return "Right arrow"
        case "⏎": return "Return"
        case "|": return "Pipe"
        case "~": return "Tilde"
        case "`": return "Backtick"
        default: return t
        }
    }
}

extension KeyBar: UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}
