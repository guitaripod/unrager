import UIKit
import UnragerKit

/// The top of the Quotes list: the post being quoted, once, and how many posts
/// quote it. Takes no room until the post is known.
final class QuotesHeaderView: UIView {
    var onOpen: (() -> Void)?

    private let card = LikedPostCardView(subject: .quotes)
    private let countLabel = UILabel()
    private let column = UIStackView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        card.onOpen = { [weak self] in self?.onOpen?() }
        countLabel.textColor = DesignSystem.Color.label
        countLabel.accessibilityTraits = .header
        countLabel.numberOfLines = 0
        column.addArrangedSubview(card)
        column.addArrangedSubview(countLabel)
        column.axis = .vertical
        column.spacing = DesignSystem.Spacing.l
        column.isLayoutMarginsRelativeArrangement = true
        column.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: DesignSystem.Spacing.s, leading: DesignSystem.Spacing.l,
            bottom: DesignSystem.Spacing.s, trailing: DesignSystem.Spacing.l)
        column.isHidden = true
        addManaged(column)
        let fill = column.trailingAnchor.constraint(equalTo: trailingAnchor)
        fill.priority = .defaultHigh
        let bottom = column.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor),
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: DesignSystem.maxContentWidth),
            column.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            fill, bottom,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Draws `tweet` for a list `width` wide.
    func show(_ tweet: Tweet, width: CGFloat) {
        column.isHidden = false
        let row = min(width, DesignSystem.maxContentWidth)
        card.configure(post: LikedPost(tweet: tweet), contentWidth: LikedPostCardView.contentWidth(rowWidth: row))
        countLabel.font = DesignSystem.Typography.title()
        countLabel.text = Self.countText(tweet.quoteCount)
        countLabel.isHidden = tweet.quoteCount == 0
    }

    static func countText(_ count: Int) -> String {
        "\(Format.count(count)) \(count == 1 ? "quote" : "quotes")"
    }
}
