import UIKit
import UnragerKit

/// What a block in the reader asks its screen to do.
@MainActor
struct ArticleBlockActions {
    var openLink: (URL) -> Void
    var openPost: (String) -> Void
    var openImage: (ArticleMedia, UIImageView) -> Void
    var playVideo: (ArticleMedia) -> Void
}

/// One run of an article's prose (paragraphs, headings and list entries) in a
/// single text view, so a selection can run across paragraphs the way it does
/// in a book.
final class ArticleFlowView: UITextView, UITextViewDelegate {
    var onLink: ((URL) -> Void)?

    init() {
        super.init(frame: .zero, textContainer: nil)
        isEditable = false
        isScrollEnabled = false
        isSelectable = true
        backgroundColor = .clear
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        adjustsFontForContentSizeCategory = false
        dataDetectorTypes = []
        delegate = self
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem,
                  defaultAction: UIAction) -> UIAction? {
        guard case let .link(url) = textItem.content else { return defaultAction }
        return UIAction { [weak self] _ in self?.onLink?(url) }
    }
}

/// A pulled-out quote: a bar in the theme's accent beside the words.
final class ArticleQuoteView: UIView {
    let flow = ArticleFlowView()
    private let bar = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        bar.layer.cornerRadius = 1.5
        addManaged(bar)
        addManaged(flow)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            bar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            bar.widthAnchor.constraint(equalToConstant: 3),
            flow.leadingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 16),
            flow.trailingAnchor.constraint(equalTo: trailingAnchor),
            flow.topAnchor.constraint(equalTo: topAnchor),
            flow.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(text: NSAttributedString, palette: ArticlePalette) {
        bar.backgroundColor = palette.accent
        flow.attributedText = text
        flow.linkTextAttributes = [.foregroundColor: palette.accent]
    }
}

/// Pictures and clips, each as wide as the column, with an optional caption.
final class ArticleMediaView: UIView {
    private let stack = UIStackView()
    private let caption = UILabel()
    private var tiles: [AsyncImageView] = []
    private let items: [ArticleMedia]

    /// The tallest a picture is shown relative to its width; taller ones are
    /// cropped in the column and open whole when tapped.
    static let tallestRatio: CGFloat = 1.3

    init(items: [ArticleMedia], caption text: String?, actions: ArticleBlockActions) {
        self.items = items
        self.actions = actions
        super.init(frame: .zero)
        stack.axis = .vertical
        stack.spacing = 6
        addManaged(stack)
        stack.pinEdges(to: self)
        for item in items {
            let tile = AsyncImageView(frame: .zero)
            tile.setRounded(DesignSystem.Radius.media)
            tile.fadesIn = true
            tile.isUserInteractionEnabled = true
            tile.isAccessibilityElement = true
            tile.accessibilityTraits = item.videoURL == nil ? UIAccessibilityTraits.image : [.button, .startsMediaSession]
            tile.accessibilityLabel = item.videoURL == nil ? (text ?? "Picture") : (item.isGIF ? "GIF" : "Video")
            let ratio = min(CGFloat(item.aspectRatio ?? 0.5625), Self.tallestRatio)
            tile.heightAnchor.constraint(equalTo: tile.widthAnchor, multiplier: ratio).isActive = true
            tile.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
            if item.videoURL != nil { addPlayBadge(to: tile, item: item) }
            stack.addArrangedSubview(tile)
            tiles.append(tile)
        }
        if let text, !text.isEmpty {
            caption.text = text
            caption.numberOfLines = 0
            stack.addArrangedSubview(caption)
            stack.setCustomSpacing(8, after: tiles.last ?? stack)
        }
    }

    private let actions: ArticleBlockActions

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(typography: ArticleTypography, palette: ArticlePalette, width: CGFloat) {
        caption.font = typography.caption
        caption.textColor = palette.secondary
        for (tile, item) in zip(tiles, items) {
            tile.placeholderColor = palette.surface
            let ratio = min(CGFloat(item.aspectRatio ?? 0.5625), Self.tallestRatio)
            tile.load(url: URL(string: item.url), targetSize: CGSize(width: width, height: width * ratio))
        }
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        guard let tile = gesture.view as? AsyncImageView, let index = tiles.firstIndex(of: tile) else { return }
        let item = items[index]
        if item.videoURL != nil {
            actions.playVideo(item)
        } else {
            actions.openImage(item, tile)
        }
    }

    /// A glass play button in the middle and the clip's length (or GIF) in
    /// the corner.
    private func addPlayBadge(to tile: UIView, item: ArticleMedia) {
        let play = UIVisualEffectView.glass(tint: UIColor.black.withAlphaComponent(0.25))
        play.setCapsuleCorners()
        play.clipsToBounds = true
        let glyph = UIImageView(image: DesignSystem.icon("play.fill", pointSize: 22, weight: .semibold))
        glyph.tintColor = .white
        play.contentView.addManaged(glyph)
        tile.addManaged(play)
        let length = UILabel()
        length.font = DesignSystem.Typography.caption()
        length.textColor = .white
        length.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        length.layer.cornerRadius = 6
        length.layer.masksToBounds = true
        length.textAlignment = .center
        length.text = item.isGIF ? " GIF " : item.durationMs.map { " \(Self.clock($0)) " }
        length.isHidden = length.text == nil
        tile.addManaged(length)
        NSLayoutConstraint.activate([
            play.centerXAnchor.constraint(equalTo: tile.centerXAnchor),
            play.centerYAnchor.constraint(equalTo: tile.centerYAnchor),
            play.widthAnchor.constraint(equalToConstant: 60),
            play.heightAnchor.constraint(equalToConstant: 60),
            glyph.centerXAnchor.constraint(equalTo: play.contentView.centerXAnchor, constant: 2),
            glyph.centerYAnchor.constraint(equalTo: play.contentView.centerYAnchor),
            length.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 10),
            length.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -10),
        ])
    }

    /// A clip's length as `m:ss`.
    static func clock(_ milliseconds: Int) -> String {
        let seconds = max(0, milliseconds / 1000)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// A code listing: monospaced, never wrapped, scrolled sideways when wide,
/// with its language and a copy button above it.
final class ArticleCodeView: UIView {
    private let header = UILabel()
    private let copyButton = UIButton(configuration: .plain())
    private let scroll = UIScrollView()
    private let codeLabel = UILabel()
    private let code: String

    init(language: String?, code: String) {
        self.code = code
        super.init(frame: .zero)
        layer.cornerRadius = DesignSystem.Radius.control
        layer.cornerCurve = .continuous
        clipsToBounds = true
        header.text = (language?.isEmpty == false ? language : "code")?.lowercased()
        var copy = UIButton.Configuration.plain()
        copy.image = DesignSystem.icon("doc.on.doc", pointSize: 13)
        copy.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        copyButton.configuration = copy
        copyButton.accessibilityLabel = "Copy code"
        copyButton.addAction(UIAction { [weak self] _ in self?.copyCode() }, for: .touchUpInside)
        codeLabel.numberOfLines = 0
        codeLabel.text = code
        codeLabel.accessibilityLabel = code
        scroll.showsHorizontalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        addManaged(header)
        addManaged(copyButton)
        addManaged(scroll)
        scroll.addManaged(codeLabel)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            header.centerYAnchor.constraint(equalTo: copyButton.centerYAnchor),
            copyButton.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            copyButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            scroll.topAnchor.constraint(equalTo: copyButton.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.heightAnchor.constraint(equalTo: codeLabel.heightAnchor, constant: 28),
            codeLabel.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 14),
            codeLabel.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -14),
            codeLabel.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 4),
            codeLabel.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -24),
            codeLabel.widthAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -28),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(typography: ArticleTypography, palette: ArticlePalette) {
        backgroundColor = palette.surface
        header.font = typography.font(size: 12, weight: .semibold, design: .mono)
        header.textColor = palette.secondary
        copyButton.tintColor = palette.secondary
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.2
        codeLabel.attributedText = NSAttributedString(string: code, attributes: [
            .font: typography.code, .foregroundColor: palette.text, .paragraphStyle: paragraph,
        ])
    }

    private func copyCode() {
        UIPasteboard.general.string = code
        Haptics.success()
        var config = copyButton.configuration
        config?.image = DesignSystem.icon("checkmark", pointSize: 13, weight: .semibold)
        copyButton.configuration = config
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            var reset = self?.copyButton.configuration
            reset?.image = DesignSystem.icon("doc.on.doc", pointSize: 13)
            self?.copyButton.configuration = reset
        }
    }
}

/// A table: a bold header row on a tinted ground, hairlines between rows,
/// columns as wide as their widest cell (up to a cap, past which cells wrap),
/// and the whole grid scrolled sideways when it is wider than the column.
final class ArticleTableView: UIView {
    private let header: [String]
    private let rows: [[String]]
    private let scroll = UIScrollView()
    private let grid = UIStackView()

    /// The widest a column grows before its cells wrap.
    static let widestColumn: CGFloat = 240
    private static let cellInsets = UIEdgeInsets(top: 9, left: 12, bottom: 9, right: 12)

    init(header: [String], rows: [[String]]) {
        self.header = header
        self.rows = rows
        super.init(frame: .zero)
        layer.cornerRadius = DesignSystem.Radius.control
        layer.cornerCurve = .continuous
        layer.borderWidth = 1
        clipsToBounds = true
        scroll.showsHorizontalScrollIndicator = false
        grid.axis = .vertical
        addManaged(scroll)
        scroll.pinEdges(to: self)
        scroll.addManaged(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            grid.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            grid.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            scroll.frameLayoutGuide.heightAnchor.constraint(equalTo: grid.heightAnchor),
            grid.widthAnchor.constraint(greaterThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor),
        ])
        isAccessibilityElement = true
        accessibilityLabel = "Table. " + ([header] + rows).map { $0.joined(separator: ", ") }.joined(separator: ". ")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(typography: ArticleTypography, palette: ArticlePalette) {
        layer.borderColor = palette.rule.cgColor
        grid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let widths = Self.columnWidths(header: header, rows: rows,
                                       headerFont: typography.tableHeader, bodyFont: typography.tableBody)
        for (index, cells) in ([header] + rows).enumerated() {
            let isHeader = index == 0
            let row = UIStackView()
            row.axis = .horizontal
            row.alignment = .fill
            row.backgroundColor = isHeader ? palette.surface : .clear
            for (column, width) in widths.enumerated() {
                let label = PaddedLabel(insets: Self.cellInsets)
                label.numberOfLines = 0
                label.font = isHeader ? typography.tableHeader : typography.tableBody
                label.textColor = palette.text
                label.text = column < cells.count ? cells[column] : ""
                label.widthAnchor.constraint(greaterThanOrEqualToConstant: width).isActive = true
                let widthWanted = label.widthAnchor.constraint(equalToConstant: width)
                widthWanted.priority = column == widths.count - 1 ? .defaultLow : .defaultHigh
                widthWanted.isActive = true
                row.addArrangedSubview(label)
            }
            grid.addArrangedSubview(row)
            if index < rows.count {
                let rule = UIView()
                rule.backgroundColor = palette.rule
                rule.heightAnchor.constraint(equalToConstant: 1).isActive = true
                grid.addArrangedSubview(rule)
            }
        }
    }

    /// Each column's width: its widest cell plus padding, capped at
    /// `widestColumn`.
    static func columnWidths(header: [String], rows: [[String]], headerFont: UIFont, bodyFont: UIFont) -> [CGFloat] {
        let columns = max(header.count, rows.map(\.count).max() ?? 0)
        return (0..<columns).map { column in
            let measure = { (text: String, font: UIFont) -> CGFloat in
                ceil((text as NSString).size(withAttributes: [.font: font]).width)
            }
            let widest = ([header] + rows).enumerated().map { index, cells in
                column < cells.count ? measure(cells[column], index == 0 ? headerFont : bodyFont) : 0
            }.max() ?? 0
            return min(widest + cellInsets.left + cellInsets.right, widestColumn)
        }
    }
}

/// A label with padding inside its own bounds.
final class PaddedLabel: UILabel {
    private let insets: UIEdgeInsets

    init(insets: UIEdgeInsets) {
        self.insets = insets
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = super.sizeThatFits(CGSize(width: max(0, size.width - insets.left - insets.right),
                                              height: size.height))
        return CGSize(width: inner.width + insets.left + insets.right, height: inner.height + insets.top + insets.bottom)
    }

    override var intrinsicContentSize: CGSize {
        let inner = super.intrinsicContentSize
        return CGSize(width: inner.width + insets.left + insets.right, height: inner.height + insets.top + insets.bottom)
    }

    override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines numberOfLines: Int) -> CGRect {
        let inner = super.textRect(forBounds: bounds.inset(by: insets), limitedToNumberOfLines: numberOfLines)
        return inner.inset(by: UIEdgeInsets(top: -insets.top, left: -insets.left, bottom: -insets.bottom, right: -insets.right))
    }
}

/// A section break: three spaced dots in the middle of the column.
final class ArticleDividerView: UIView {
    private let dots = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        dots.text = "•   •   •"
        dots.textAlignment = .center
        dots.isAccessibilityElement = false
        addManaged(dots)
        dots.pinEdges(to: self, insets: UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(palette: ArticlePalette, typography: ArticleTypography) {
        dots.textColor = palette.secondary
        dots.font = typography.meta
    }
}

/// A post embedded in an article, as the same card a quote uses; a post the
/// server couldn't read becomes a row that opens it.
final class ArticlePostView: UIView {
    private let card = QuotedPostView()
    private let tweetID: String
    private let tweet: Tweet?

    init(tweetID: String, tweet: Tweet?, actions: ArticleBlockActions) {
        self.tweetID = tweetID
        self.tweet = tweet
        super.init(frame: .zero)
        addManaged(card)
        card.pinEdges(to: self)
        card.onTap = { post in actions.openPost(post.restID) }
        card.onTapMissing = { id in actions.openPost(id) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func apply(width: CGFloat) {
        if let tweet {
            card.configure(with: tweet, imagesEnabled: AppSettings.imagesEnabled,
                           contentWidth: width - QuotedPostView.nestingInset)
        } else {
            card.configureMissing(id: tweetID)
        }
    }

    func refreshFonts() { card.refreshFonts() }
}
