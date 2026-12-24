import UIKit
import UnragerKit

/// The viewer's own website as one small row: the site's icon, its name, and
/// its address with what it says about itself. It stands at its full height
/// from the start, with the address alone until the page has been read, so
/// nothing under it moves. Holding it offers the link to copy or share.
final class WebsiteCardView: UIControl {
    var onOpen: ((URL) -> Void)?

    private static let iconSide: CGFloat = 34

    private let icon = AsyncImageView(frame: .zero)
    private let globe = UIImageView()
    private let nameLabel = UILabel()
    private let detailLabel = UILabel()
    private let arrow = UIImageView()
    private var url: URL?
    private var preview: LinkPreview?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = DesignSystem.Color.surface
        layer.cornerRadius = DesignSystem.Radius.card
        layer.cornerCurve = .continuous

        icon.setRounded(9)
        icon.placeholderColor = DesignSystem.Color.accent.withAlphaComponent(0.14)
        icon.backgroundColor = icon.placeholderColor
        icon.fadesIn = true
        icon.onLoad = { [weak self] _ in self?.globe.isHidden = true }
        globe.image = DesignSystem.icon("globe", pointSize: 17, weight: .medium)
        globe.tintColor = DesignSystem.Color.accent
        globe.contentMode = .center
        icon.addManaged(globe)
        globe.pinEdges(to: icon)
        nameLabel.textColor = DesignSystem.Color.label
        arrow.image = DesignSystem.icon("arrow.up.right", pointSize: 11, weight: .semibold)
        arrow.tintColor = DesignSystem.Color.tertiaryLabel
        arrow.setContentHuggingPriority(.required, for: .horizontal)
        arrow.setContentCompressionResistancePriority(.required, for: .horizontal)

        let text = UIStackView(arrangedSubviews: [nameLabel, detailLabel])
        text.axis = .vertical
        text.spacing = 1
        let row = UIStackView(arrangedSubviews: [icon, text, arrow])
        row.alignment = .center
        row.spacing = 10
        row.isUserInteractionEnabled = false
        addManaged(row)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: Self.iconSide),
            icon.heightAnchor.constraint(equalToConstant: Self.iconSide),
            row.topAnchor.constraint(equalTo: topAnchor, constant: DesignSystem.Spacing.s),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -DesignSystem.Spacing.s),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: DesignSystem.Spacing.s),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
        addPointerHighlight(shape: .rect(cornerRadius: DesignSystem.Radius.card))
        isAccessibilityElement = true
        accessibilityTraits = .link
        addAction(UIAction { [weak self] _ in
            guard let self, let url = self.url else { return }
            Haptics.selection()
            self.onOpen?(url)
        }, for: .touchUpInside)
        isContextMenuInteractionEnabled = true
        applyFonts()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { alpha = isHighlighted ? 0.6 : 1 }
    }

    func applyFonts() {
        nameLabel.font = DesignSystem.Typography.name()
        render()
    }

    /// Shows the card for `url`, or hides it when there is no website. What was
    /// read from the page stays until a different address comes.
    func configure(url newURL: URL?, preview newPreview: LinkPreview?) {
        isHidden = newURL == nil
        guard newURL != url || newPreview != preview else { return }
        url = newURL
        preview = newPreview
        let picture = AppSettings.imagesEnabled ? newPreview?.iconURL : nil
        if picture == nil { globe.isHidden = false }
        icon.load(url: picture, targetSize: CGSize(width: Self.iconSide, height: Self.iconSide))
        render()
    }

    /// The name over the address; the address alone says "Website" under it
    /// until the page has given its name.
    private func render() {
        guard let url else { return }
        let address = ProfileText.websiteLabel(url.absoluteString)
        let font = DesignSystem.Typography.metric()
        nameLabel.text = preview?.name ?? address
        let detail = NSMutableAttributedString()
        if let preview {
            detail.append(NSAttributedString(string: address, attributes: [
                .font: font, .foregroundColor: DesignSystem.Color.accent,
            ]))
            if let tagline = preview.tagline {
                detail.append(NSAttributedString(string: "  \(tagline)", attributes: [
                    .font: font, .foregroundColor: DesignSystem.Color.secondaryLabel,
                ]))
            }
        } else {
            detail.append(NSAttributedString(string: "Website", attributes: [
                .font: font, .foregroundColor: DesignSystem.Color.secondaryLabel,
            ]))
        }
        detailLabel.attributedText = detail
        detailLabel.lineBreakMode = .byTruncatingTail
        accessibilityLabel = ["Website: \(address)", preview?.name, preview?.tagline].compactMap { $0 }
            .joined(separator: ", ")
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let url else { return nil }
        return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "Copy link", image: DesignSystem.icon("link")) { _ in
                    UIPasteboard.general.url = url
                    Haptics.success()
                },
                UIAction(title: "Open in browser", image: DesignSystem.icon("safari")) { _ in
                    UIApplication.shared.open(url)
                },
                UIAction(title: "Share", image: DesignSystem.icon("square.and.arrow.up")) { _ in
                    self?.share(url)
                },
            ])
        })
    }

    private func share(_ url: URL) {
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = self
        window?.rootViewController?.present(sheet, animated: true)
    }
}
