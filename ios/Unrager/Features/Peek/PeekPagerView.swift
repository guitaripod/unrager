import UIKit

/// The glass puck under the carousel: where the reader is, and how many people
/// there are. Up to seven pages read as dots; a wider group gets a track with a
/// thumb, because forty dots stop being dots.
final class PeekPagerView: UIView {
    static let width: CGFloat = 160

    private let glass = UIVisualEffectView.glass()
    private let dots = PagerDots()
    private let track = UIView()
    private let thumb = UIView()
    private let label = UILabel()
    private var count = 0
    private var page = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        isUserInteractionEnabled = false

        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        glass.setCapsuleCorners()
        NSLayoutConstraint.activate([
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            widthAnchor.constraint(equalToConstant: Self.width),
        ])

        dots.translatesAutoresizingMaskIntoConstraints = false
        track.translatesAutoresizingMaskIntoConstraints = false
        track.backgroundColor = DesignSystem.Color.tertiaryLabel.withAlphaComponent(0.35)
        track.layer.cornerRadius = 1.5
        thumb.backgroundColor = DesignSystem.Color.label
        thumb.layer.cornerRadius = 1.5
        track.addSubview(thumb)

        label.font = UIFontMetrics(forTextStyle: .caption1).scaledFont(
            for: .monospacedDigitSystemFont(ofSize: 12 * DesignSystem.Typography.scale, weight: .semibold),
            maximumPointSize: 14)
        label.textColor = DesignSystem.Color.label
        label.textAlignment = .center
        label.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false

        glass.contentView.addSubview(dots)
        glass.contentView.addSubview(track)
        glass.contentView.addSubview(label)
        NSLayoutConstraint.activate([
            dots.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 12),
            dots.centerYAnchor.constraint(equalTo: glass.contentView.centerYAnchor),
            dots.widthAnchor.constraint(equalToConstant: PagerDots.width),
            dots.heightAnchor.constraint(equalToConstant: 8),
            track.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 14),
            track.centerYAnchor.constraint(equalTo: glass.contentView.centerYAnchor),
            track.widthAnchor.constraint(equalToConstant: PagerDots.width - 4),
            track.heightAnchor.constraint(equalToConstant: 3),
            label.leadingAnchor.constraint(equalTo: dots.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: glass.contentView.centerYAnchor),
        ])
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) {
            (view: PeekPagerView, _) in view.paint()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize {
        CGSize(width: Self.width, height: 30)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layoutThumb()
    }

    /// Shows `page` of `count`, animating the dot or thumb across unless the
    /// reader has asked for less motion.
    func show(page: Int, of count: Int, animated: Bool = true) {
        let count = max(0, count)
        let page = min(max(0, page), max(0, count - 1))
        let countChanged = count != self.count
        self.count = count
        self.page = page
        label.text = count > 0 ? "\(page + 1) of \(count)" : ""
        accessibilityLabel = count > 0 ? "Person \(page + 1) of \(count)" : nil
        let usesDots = count <= PagerDots.maximum
        dots.isHidden = !usesDots
        track.isHidden = usesDots
        if countChanged {
            dots.configure(count: count, page: page)
            label.alpha = 1
        }
        let updates = {
            self.dots.select(page)
            self.layoutThumb()
        }
        guard animated, !UIAccessibility.isReduceMotionEnabled else {
            updates()
            return
        }
        UIView.animate(withDuration: 0.24, delay: 0, options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction],
                       animations: updates)
    }

    private func layoutThumb() {
        let width = track.bounds.width
        guard width > 0 else { return }
        let count = max(1, count)
        let span = max(0, width - 14)
        let x = count > 1 ? span * CGFloat(page) / CGFloat(count - 1) : 0
        thumb.frame = CGRect(x: x, y: (track.bounds.height - 3) / 2, width: 14, height: 3)
    }

    private func paint() {
        track.backgroundColor = DesignSystem.Color.tertiaryLabel.withAlphaComponent(0.35)
        thumb.backgroundColor = DesignSystem.Color.label
    }
}

/// The dots themselves: six points each, the one in front stretched into a
/// small capsule.
private final class PagerDots: UIView {
    static let maximum = 6
    static let width: CGFloat = 58

    private static let diameter: CGFloat = 6
    private static let stretch: CGFloat = 16
    private static let gap: CGFloat = 4

    private var dots: [UIView] = []
    private var count = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(count: Int, page: Int) {
        self.count = max(0, count)
        dots.forEach { $0.removeFromSuperview() }
        dots = (0..<min(count, Self.maximum)).map { _ in
            let dot = UIView()
            dot.backgroundColor = DesignSystem.Color.secondaryLabel
            dot.layer.cornerRadius = Self.diameter / 2
            addSubview(dot)
            return dot
        }
        layoutDots(page: page)
    }

    func select(_ page: Int) {
        layoutDots(page: page)
    }

    private func layoutDots(page: Int) {
        guard !dots.isEmpty else { return }
        let visible = CGFloat(dots.count)
        let available = Self.width - Self.stretch
        let gap = visible > 1 ? min(Self.gap, max(0, (available - Self.diameter * visible) / (visible - 1))) : 0
        let total = visible * Self.diameter + (visible - 1) * gap + (Self.stretch - Self.diameter)
        var x = max(0, (Self.width - total) / 2)
        for (index, dot) in dots.enumerated() {
            let active = index == page
            let width = active ? Self.stretch : Self.diameter
            dot.frame = CGRect(x: x, y: (bounds.height - Self.diameter) / 2, width: width, height: Self.diameter)
            dot.layer.cornerRadius = Self.diameter / 2
            dot.backgroundColor = active ? DesignSystem.Color.label : DesignSystem.Color.tertiaryLabel
            dot.alpha = active ? 1 : 0.55
            x += width + gap
        }
    }
}
