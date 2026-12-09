import Foundation
import UnragerKit

/// Everything a row of a thread draws from, flattened to one value: the post as
/// the server last sent it, and how this screen presents it. A diffable update
/// re-measures every visible row on every apply, but a row bound again typesets
/// its text from scratch, and on a long post that is the whole cost of opening a
/// thread — so the list binds only the rows whose state changed, the way the feed
/// keeps the rows `displayDiffers` leaves alone.
struct ThreadRowState: Hashable {
    let id: String
    let post: Int
    let width: CGFloat
    let indent: Int
    let implied: [String]?
    let focal: Bool
    let own: Bool
    let statsOpen: Bool
    let imagesEnabled: Bool
    let viewer: String?

    init(
        tweet: Tweet, width: CGFloat, indent: Int, implied: Set<String>?, focal: Bool, own: Bool,
        statsOpen: Bool, imagesEnabled: Bool, viewer: String?
    ) {
        id = tweet.restID
        post = tweet.renderFingerprint
        self.width = width
        self.indent = indent
        self.implied = implied?.sorted()
        self.focal = focal
        self.own = own
        self.statsOpen = statsOpen
        self.imagesEnabled = imagesEnabled
        self.viewer = viewer
    }

    /// The rows among `ids` that must be bound again: the ones never bound, and
    /// the ones whose state differs from what they were bound with. A row whose
    /// post is no longer in hand is left to the snapshot.
    static func stale(
        among ids: [String], rendered: [String: ThreadRowState],
        state: (String) -> ThreadRowState?
    ) -> [String] {
        ids.filter { id in
            guard let current = state(id) else { return false }
            guard let bound = rendered[id] else { return true }
            return bound != current
        }
    }
}

extension Tweet {
    /// Every field a row draws, as one value: a post that comes back from the
    /// server unchanged fingerprints the same, while any change in it — a count,
    /// a flag, an edited body, a quote, a picture, who reposted it — is a
    /// different value, so its row is bound again instead of kept stale.
    var renderFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(restID)
        hasher.combine(author)
        hasher.combine(createdAt)
        hasher.combine(text)
        hasher.combine(replyCount)
        hasher.combine(retweetCount)
        hasher.combine(likeCount)
        hasher.combine(quoteCount)
        hasher.combine(viewCount)
        hasher.combine(bookmarkCount)
        hasher.combine(favorited)
        hasher.combine(retweeted)
        hasher.combine(bookmarked)
        hasher.combine(lang)
        hasher.combine(inReplyToTweetID)
        hasher.combine(inReplyToHandle)
        hasher.combine(quotedTweet?.renderFingerprint)
        hasher.combine(quotedTweetID)
        hasher.combine(retweetedBy)
        hasher.combine(media)
        hasher.combine(url)
        hasher.combine(urls)
        return hasher.finalize()
    }
}
