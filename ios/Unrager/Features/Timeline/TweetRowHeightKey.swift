import UIKit
import UnragerKit

/// Everything a post's row takes its height from, so two rows with the same key
/// are the same height at the same width. Counts, read state and the author's
/// flag are left out: they sit on lines whose height is fixed.
struct TweetRowHeightKey: Hashable {
    private let post: String
    private let body: String
    private let name: String
    private let caption: String?
    private let repost: String?
    private let quotes: [String]
    private let missingQuote: String?
    private let media: [String]
    private let bodyLines: Int
    private let indent: Int
    private let contentWidth: CGFloat
    private let imagesEnabled: Bool
    private let card: Bool
    private let quoteLeftOut: Bool
    private let awaitedEmoji: Int
    private let textSize: CGFloat
    private let category: UIContentSizeCategory
    private let boldText: Bool

    /// Nil for a post holding a poll or a Space, whose cards change height on
    /// their own as votes close and rooms load.
    @MainActor
    init?(
        tweet: Tweet, body: String, caption: String?, repost: String?, bodyLines: Int, indent: Int,
        contentWidth: CGFloat, imagesEnabled: Bool, card: Bool, quoteLeftOut: Bool = false, awaitedEmoji: Int, category: UIContentSizeCategory
    ) {
        let posts = [tweet] + tweet.quoteChain
        guard !posts.contains(where: { $0.media.contains(where: Self.resizesItself) }) else { return nil }
        post = tweet.restID
        self.body = body
        name = tweet.author.name
        self.caption = caption
        self.repost = repost
        quotes = tweet.quoteChain.flatMap { [$0.restID, $0.author.name, $0.text] }
        missingQuote = posts.compactMap(\.quotedTweetID).last
        media = posts.flatMap { $0.media.map(Self.shape) }
        self.bodyLines = bodyLines
        self.indent = indent
        self.contentWidth = contentWidth
        self.imagesEnabled = imagesEnabled
        self.card = card
        self.quoteLeftOut = quoteLeftOut
        self.awaitedEmoji = awaitedEmoji
        textSize = DesignSystem.Typography.body().pointSize
        self.category = category
        boldText = UIAccessibility.isBoldTextEnabled
    }

    private static func resizesItself(_ media: Media) -> Bool {
        switch media.kind {
        case .poll, .space: return true
        default: return false
        }
    }

    /// A picture or card by its address, its shape and the words on it.
    private static func shape(_ media: Media) -> String {
        "\(media.kind)|\(media.url)|\(media.aspectRatio.map { "\($0)" } ?? "")"
    }
}
