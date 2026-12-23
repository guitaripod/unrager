import UIKit
import UnragerKit

/// A post at a glance: who wrote it and when, a few lines of what it says, and
/// a square of its first picture. Used where a post is spoken about rather than
/// read: over a reply, under a quote being written, in the hidden list.
final class PostPreviewView: UIView {
    private static let avatarSide: CGFloat = 24
    private static let thumbSide: CGFloat = 60

    private let avatar = AsyncImageView(frame: .zero)
    private let header = UILabel()
    private let body = UILabel()
    private let thumb = AsyncImageView(frame: .zero)
    private let playGlyph = UIImageView(image: DesignSystem.icon("play.fill", pointSize: 15, weight: .bold))
    private let bodyFont: () -> UIFont

    /// `bodyFont` is asked again on every `show`, so the text follows a change
    /// of text size.
    init(bodyLines: Int, bodyFont: @escaping () -> UIFont) {
        self.bodyFont = bodyFont
        super.init(frame: .zero)
        body.numberOfLines = bodyLines
        avatar.setRounded(Self.avatarSide / 2)
        thumb.setRounded(DesignSystem.Radius.control)
        thumb.fadesIn = true
        playGlyph.tintColor = .white
        playGlyph.layer.shadowOpacity = 0.5
        playGlyph.layer.shadowRadius = 3
        playGlyph.layer.shadowOffset = .zero
        thumb.addManaged(playGlyph)
        header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let author = UIStackView(arrangedSubviews: [avatar, header])
        author.spacing = DesignSystem.Spacing.s
        author.alignment = .center
        let words = UIStackView(arrangedSubviews: [author, body])
        words.axis = .vertical
        words.spacing = 6
        let row = UIStackView(arrangedSubviews: [words, thumb])
        row.alignment = .top
        row.spacing = DesignSystem.Spacing.m
        addManaged(row)
        row.pinEdges(to: self)
        NSLayoutConstraint.activate([
            avatar.widthAnchor.constraint(equalToConstant: Self.avatarSide),
            avatar.heightAnchor.constraint(equalToConstant: Self.avatarSide),
            thumb.widthAnchor.constraint(equalToConstant: Self.thumbSide),
            thumb.heightAnchor.constraint(equalToConstant: Self.thumbSide),
            playGlyph.centerXAnchor.constraint(equalTo: thumb.centerXAnchor),
            playGlyph.centerYAnchor.constraint(equalTo: thumb.centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func show(_ tweet: Tweet) {
        let images = AppSettings.imagesEnabled
        header.attributedText = QuotedPostView.header(for: tweet)
        let text = Self.words(of: tweet)
        body.attributedText = TwemojiText.attributed(text, font: bodyFont(), color: DesignSystem.Color.label)
        body.isHidden = text.isEmpty
        if images, let url = tweet.author.avatarURL.flatMap(URL.init) {
            avatar.load(url: url, targetSize: CGSize(width: Self.avatarSide, height: Self.avatarSide))
        } else {
            avatar.cancel()
            avatar.image = DesignSystem.icon("person.crop.circle.fill", pointSize: Self.avatarSide - 2)
            avatar.tintColor = DesignSystem.Color.tertiaryLabel
        }
        let picture = images ? Self.picture(of: tweet) : nil
        thumb.isHidden = picture == nil
        playGlyph.isHidden = picture?.isVideo != true
        thumb.load(url: picture?.url, targetSize: CGSize(width: Self.thumbSide, height: Self.thumbSide))
    }

    func prepareForReuse() {
        avatar.cancel()
        thumb.cancel()
    }

    /// The post's text with its line breaks folded into spaces, so a preview
    /// spends its lines on words rather than blank gaps. A post without any
    /// says what it carries instead.
    static func words(of tweet: Tweet) -> String {
        let text = ReplyContext.body(of: tweet).split(whereSeparator: \.isNewline).joined(separator: " ")
        guard text.isEmpty, let first = tweet.media.first else { return text }
        if first.isVideo { return "Video" }
        return tweet.media.count > 1 ? "\(tweet.media.count) photos" : "Photo"
    }

    private static func picture(of tweet: Tweet) -> (url: URL, isVideo: Bool)? {
        guard let first = tweet.media.first(where: { media in
            if case .photo = media.kind { return true }
            return media.isVideo
        }), let url = URL(string: first.url) else { return nil }
        return (url, first.isVideo)
    }
}
