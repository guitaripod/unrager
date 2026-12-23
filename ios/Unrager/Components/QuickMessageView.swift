import UIKit

/// A screen with controls of its own along the bottom, which a message must stay
/// above.
@MainActor
protocol QuickMessageHost: UIViewController {
    /// The lowest a message may reach, in the screen's own view.
    var messageFloor: CGFloat { get }
}

/// A word about what just happened ("Link copied", "Reply posted") in a glass
/// capsule over the bottom of the screen. It never takes a touch, so scrolling
/// and tapping carry on underneath, and leaves by itself. A second message takes
/// the first one's place.
final class QuickMessageView: UIView {
    enum Stay {
        /// Long enough to read the words, then gone.
        case brief
        /// Up until the next message replaces it, or for a minute when none does.
        case untilReplaced
    }

    private static weak var current: QuickMessageView?
    private static let gap: CGFloat = 12
    private static let widest: CGFloat = 420

    private let glass = NoticeGlassView(radius: 22)
    private var dismissal: DispatchWorkItem?

    /// Shows `message` over `controller`'s window, just above its tab bar or
    /// the keyboard. The place is read once: the screen it speaks for may be on
    /// its way out.
    static func show(_ message: String, symbol: String?, stay: Stay, over controller: UIViewController) {
        guard let window = controller.viewIfLoaded?.window ?? controller.presentingViewController?.viewIfLoaded?.window
        else { return }
        hide()
        let view = QuickMessageView(message: message, symbol: symbol)
        window.addManaged(view)
        let floor = Self.floor(of: controller, in: window)
        let rest = view.bottomAnchor.constraint(
            equalTo: window.topAnchor, constant: min(floor, window.safeAreaLayoutGuide.layoutFrame.maxY) - gap)
        rest.priority = .defaultHigh
        NSLayoutConstraint.activate([
            rest,
            view.bottomAnchor.constraint(lessThanOrEqualTo: window.keyboardLayoutGuide.topAnchor, constant: -gap),
            view.centerXAnchor.constraint(equalTo: window.centerXAnchor),
            view.widthAnchor.constraint(lessThanOrEqualToConstant: widest),
            view.leadingAnchor.constraint(
                greaterThanOrEqualTo: window.safeAreaLayoutGuide.leadingAnchor, constant: DesignSystem.Spacing.l),
        ])
        window.layoutIfNeeded()
        current = view
        view.arrive()
        view.leave(after: stay == .brief ? readingTime(for: message) : 60)
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    /// The lowest a message from `controller` may reach: its own safe area,
    /// which an iPhone's tab bar is part of, or the top of the iPad's bar.
    private static func floor(of controller: UIViewController, in window: UIWindow) -> CGFloat {
        guard controller.view.window != nil else { return window.safeAreaLayoutGuide.layoutFrame.maxY }
        if let host = controller as? any QuickMessageHost {
            return host.view.convert(CGPoint(x: 0, y: host.messageFloor), to: window).y
        }
        let own = controller.view.convert(controller.view.safeAreaLayoutGuide.layoutFrame, to: window).maxY
        let tabs = sequence(first: controller, next: \.parent).lazy.compactMap { $0 as? PadTabsController }.first
        return min(own, tabs?.bottomBarTop(in: window) ?? own)
    }

    static func hide() {
        current?.leave(after: 0)
        current = nil
    }

    /// How long `message` stays up: a beat for two words, up to four seconds for
    /// a sentence.
    static func readingTime(for message: String) -> TimeInterval {
        min(4, max(1.8, 1 + Double(message.count) * 0.05))
    }

    private init(message: String, symbol: String?) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        addManaged(glass)
        glass.pinEdges(to: self)

        let label = UILabel()
        label.text = message
        label.font = DesignSystem.Typography.name()
        label.textColor = DesignSystem.Color.label
        label.numberOfLines = 3
        let row = UIStackView(arrangedSubviews: [label])
        row.spacing = DesignSystem.Spacing.s
        row.alignment = .center
        if let symbol {
            let glyph = UIImageView(image: DesignSystem.icon(symbol, pointSize: 15, weight: .semibold))
            glyph.tintColor = DesignSystem.Color.accent
            glyph.setContentHuggingPriority(.required, for: .horizontal)
            glyph.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.insertArrangedSubview(glyph, at: 0)
        }
        glass.contentView.addManaged(row)
        row.pinEdges(to: glass.contentView, insets: UIEdgeInsets(top: 12, left: 18, bottom: 12, right: 18))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static var movesFreely: Bool { !UIAccessibility.isReduceMotionEnabled }

    private func arrive() {
        alpha = 0
        if Self.movesFreely { transform = CGAffineTransform(translationX: 0, y: 16).scaledBy(x: 0.94, y: 0.94) }
        UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 0.82, initialSpringVelocity: 0) {
            self.alpha = 1
            self.transform = .identity
        }
    }

    private func leave(after delay: TimeInterval) {
        dismissal?.cancel()
        let work = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.22, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) {
                self?.alpha = 0
                if Self.movesFreely { self?.transform = CGAffineTransform(translationX: 0, y: 8) }
            } completion: { _ in self?.removeFromSuperview() }
        }
        dismissal = work
        guard delay > 0 else { return work.perform() }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

extension UIViewController {
    /// Says `message` in a capsule that goes away by itself.
    func showToast(_ message: String, symbol: String? = nil, stay: QuickMessageView.Stay = .brief) {
        QuickMessageView.show(message, symbol: symbol, stay: stay, over: self)
    }

    /// Presents `controller` in place of a message that was waiting for the
    /// outcome ("Saving…" giving way to why saving failed).
    func presentReplacingToast(_ controller: UIViewController) {
        QuickMessageView.hide()
        present(controller, animated: true)
    }
}
