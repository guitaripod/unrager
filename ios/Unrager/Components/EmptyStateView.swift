import UIKit

/// What a screen says when it has nothing to show: a glyph, what is missing, why
/// or what to do about it, and a retry when another try could help.
final class EmptyStateView: UIView {
    private static let widest: CGFloat = 320
    private let imageView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let retryButton = UIButton(configuration: .tinted())

    var onRetry: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        imageView.tintColor = DesignSystem.Color.tertiaryLabel
        imageView.contentMode = .scaleAspectFit

        titleLabel.textColor = DesignSystem.Color.label
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityTraits = .header

        subtitleLabel.textAlignment = .center
        subtitleLabel.numberOfLines = 0

        var retry = UIButton.Configuration.tinted()
        retry.title = "Try again"
        retry.cornerStyle = .capsule
        retry.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 20)
        retryButton.configuration = retry
        retryButton.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [imageView, titleLabel, subtitleLabel, retryButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = DesignSystem.Spacing.xs + DesignSystem.Spacing.xxs
        stack.setCustomSpacing(DesignSystem.Spacing.l, after: imageView)
        stack.setCustomSpacing(DesignSystem.Spacing.l + DesignSystem.Spacing.xs, after: subtitleLabel)
        addManaged(stack)
        let top = stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor)
        let bottom = stack.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor)
        for edge in [top, bottom] { edge.priority = .defaultHigh }
        NSLayoutConstraint.activate([
            top, bottom,
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -32),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: Self.widest),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(symbol: String, title: String, subtitle: String, showRetry: Bool) {
        imageView.image = DesignSystem.icon(symbol, pointSize: 44, weight: .light)
        titleLabel.font = DesignSystem.Typography.emptyTitle()
        titleLabel.text = title
        subtitleLabel.attributedText = InlineMarkdown.render(
            subtitle.prefix(1).uppercased() + subtitle.dropFirst(),
            font: DesignSystem.Typography.handle(), color: DesignSystem.Color.secondaryLabel)
        subtitleLabel.textAlignment = .center
        retryButton.isHidden = !showRetry
    }

    /// Only the Retry button takes touches; everything else falls through to the
    /// screen underneath, so pull-to-refresh and any header above an empty feed
    /// keep working while this overlay is up.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard !isHidden, !retryButton.isHidden else { return false }
        return retryButton.point(inside: convert(point, to: retryButton), with: event)
    }

    @objc private func retryTapped() { onRetry?() }
}
