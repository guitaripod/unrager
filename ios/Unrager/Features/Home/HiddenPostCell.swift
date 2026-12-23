import UIKit
import UnragerKit

/// A post the filter kept off Home: the rule that hid it, the post at a glance,
/// and the button that shows it anyway.
final class HiddenPostCell: UICollectionViewListCell {
    var onShow: (() -> Void)?

    private let reason = UILabel()
    private let preview = PostPreviewView(bodyLines: 5, bodyFont: DesignSystem.Typography.body)
    private let showButton = UIButton(configuration: .tinted())

    override init(frame: CGRect) {
        super.init(frame: frame)
        reason.numberOfLines = 2
        showButton.addAction(UIAction { [weak self] _ in self?.onShow?() }, for: .touchUpInside)
        showButton.setContentHuggingPriority(.required, for: .horizontal)
        showButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let foot = UIStackView(arrangedSubviews: [reason, showButton])
        foot.alignment = .center
        foot.spacing = DesignSystem.Spacing.m
        let column = UIStackView(arrangedSubviews: [preview, foot])
        column.axis = .vertical
        column.spacing = DesignSystem.Spacing.s
        contentView.addManaged(column)
        column.pinEdges(to: contentView, insets: UIEdgeInsets(
            top: DesignSystem.Spacing.m + 2, left: DesignSystem.Spacing.l,
            bottom: DesignSystem.Spacing.m, right: DesignSystem.Spacing.l))
        NSLayoutConstraint.activate([
            separatorLayoutGuide.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            separatorLayoutGuide.trailingAnchor.constraint(equalTo: column.trailingAnchor),
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityHint = "Opens the post"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(with post: HiddenPost) {
        preview.show(post.tweet)
        reason.attributedText = Self.reasonLine(Self.rule(of: post) ?? "Hidden by the rage filter")
        var button = UIButton.Configuration.tinted()
        button.cornerStyle = .capsule
        button.buttonSize = .small
        button.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16)
        button.attributedTitle = AttributedString(
            "Show", attributes: AttributeContainer([.font: DesignSystem.Typography.rowButton()]))
        showButton.configuration = button
        accessibilityLabel = "Hidden by \(Self.rule(of: post) ?? "the rage filter"). \(post.tweet.author.name): \(PostPreviewView.words(of: post.tweet))"
        accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Show this post") { [weak self] _ in
            self?.onShow?()
            return true
        }]
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        preview.prepareForReuse()
        onShow = nil
    }

    /// The rule the model hid the post under, or nil when it named none.
    static func rule(of post: HiddenPost) -> String? {
        let reason = post.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return reason.isEmpty ? nil : reason
    }

    private static func reasonLine(_ rule: String) -> NSAttributedString {
        let font = DesignSystem.Typography.metric()
        let line = NSMutableAttributedString()
        if let glyph = DesignSystem.icon("eye.slash", pointSize: font.pointSize - 1)?
            .withTintColor(DesignSystem.Color.secondaryLabel, renderingMode: .alwaysOriginal) {
            line.append(NSAttributedString(attachment: NSTextAttachment(image: glyph)))
            line.append(NSAttributedString(string: "  "))
        }
        line.append(NSAttributedString(string: rule.prefix(1).uppercased() + rule.dropFirst(), attributes: [
            .font: font, .foregroundColor: DesignSystem.Color.secondaryLabel,
        ]))
        return line
    }
}
