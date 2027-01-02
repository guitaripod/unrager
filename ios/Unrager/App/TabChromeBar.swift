import UIKit

/// The iPad's floating tab bar: the same tabs as the phone's in one capsule of
/// glass, the chosen one tinted, unread activity badged.
final class TabChromeBar: UIView {
    struct Tab: Equatable {
        var title: String
        var image: UIImage?
        var badge: String?
    }

    var onTab: ((Int) -> Void)?

    private let glass = UIVisualEffectView.glass()
    private let stack = UIStackView()
    private var tabs: [Tab] = []
    private var chosen = 0
    private var buttons: [TabChromeButton] = []
    private var minimized = false
    private var heightConstraint: NSLayoutConstraint!

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityContainerType = .semanticGroup
        glass.isUserInteractionEnabled = false
        glass.clipsToBounds = true
        glass.setCapsuleCorners()
        addManaged(glass)
        glass.pinEdges(to: self)
        stack.axis = .horizontal
        stack.distribution = .fillEqually
        stack.spacing = 2
        addManaged(stack)
        stack.pinEdges(to: self, insets: UIEdgeInsets(top: 8, left: 6, bottom: 8, right: 6))
        heightConstraint = heightAnchor.constraint(equalToConstant: 62)
        heightConstraint.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// How many tabs the bar carries, which is what its width is made of.
    var tabCount: Int { tabs.count }

    func setHeight(_ height: CGFloat) {
        heightConstraint.constant = height
    }

    func setTabs(_ newTabs: [Tab], chosen newChosen: Int) {
        guard newTabs != tabs || newChosen != chosen else { return }
        tabs = newTabs
        chosen = newChosen
        if buttons.count != tabs.count { rebuild() }
        refresh()
    }

    /// Draws the bar in to the chosen tab alone, out of the way of what is
    /// being read, or lets it out again.
    func setMinimized(_ on: Bool) {
        guard on != minimized else { return }
        minimized = on
        refresh()
    }

    private func rebuild() {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = tabs.indices.map { index in
            let button = TabChromeButton()
            button.addAction(UIAction { [weak self] _ in self?.onTab?(index) }, for: .touchUpInside)
            stack.addArrangedSubview(button)
            return button
        }
    }

    private func refresh() {
        for (index, button) in buttons.enumerated() {
            button.show(tabs[index], chosen: index == chosen)
            let hidden = minimized && index != chosen
            if button.isHidden != hidden { button.isHidden = hidden }
            button.alpha = hidden ? 0 : 1
        }
    }
}

/// One tab of the bar: its symbol over its name, with the unread count at the
/// symbol's shoulder.
private final class TabChromeButton: UIButton {
    private let badge = BadgeCapsule()

    init() {
        super.init(frame: .zero)
        addManaged(badge)
        badge.isUserInteractionEnabled = false
        NSLayoutConstraint.activate([
            badge.centerXAnchor.constraint(equalTo: centerXAnchor, constant: 15),
            badge.topAnchor.constraint(equalTo: topAnchor, constant: 2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ tab: TabChromeBar.Tab, chosen: Bool) {
        var config = UIButton.Configuration.plain()
        config.title = tab.title
        config.image = tab.image?.applyingSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 19, weight: .regular))
        config.imagePlacement = .top
        config.imagePadding = 2
        config.titleLineBreakMode = .byTruncatingTail
        config.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = DesignSystem.Typography.tabLabel()
            return out
        }
        config.background.cornerRadius = 16
        config.baseForegroundColor = chosen ? DesignSystem.Color.accent : DesignSystem.Color.label
        configuration = config
        badge.text = tab.badge
        accessibilityLabel = tab.badge.map { "\(tab.title), \($0) new" } ?? tab.title
        accessibilityTraits = chosen ? [.button, .selected] : .button
    }
}

/// The unread count on a tab: a small capsule that disappears when the
/// count does, so a quiet tab shows a bare icon.
private final class BadgeCapsule: UIView {
    private let label = UILabel()

    var text: String? {
        didSet {
            guard text != oldValue else { return }
            label.text = text
            isHidden = text?.isEmpty != false
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = DesignSystem.Color.badge
        setCapsuleCorners()
        label.font = DesignSystem.Typography.system(10, weight: .bold)
        label.textColor = .white
        label.textAlignment = .center
        addManaged(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            heightAnchor.constraint(equalToConstant: 17),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 17),
        ])
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
