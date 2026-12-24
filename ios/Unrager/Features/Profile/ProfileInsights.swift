import Foundation
import UnragerKit

/// A glance at how an account's recent posts did, worked out from the posts
/// already on screen: no extra request, and only the numbers X itself shows on
/// each post. Shown on your own profile.
struct ProfileInsights: Equatable {
    static let window = 20
    static let minimumPosts = 3

    let postCount: Int
    let views: Int?
    let likes: Int
    let reposts: Int
    let replies: Int
    let top: Top
    /// The same posts one by one, oldest first, for the card's chart.
    let posts: [Post]

    /// One post as the card shows it when its bar is picked.
    struct Post: Equatable {
        let tweetID: String
        let text: String
        let createdAt: Date
        /// Its views, or its likes when X gave no view counts at all.
        let reach: Int
        let likes: Int
        let reposts: Int
        let replies: Int
    }

    /// What the reach figures count, in the number that goes with `count`.
    func reachNoun(for count: Int) -> String {
        guard views != nil else { return count == 1 ? "like" : "likes" }
        return count == 1 ? "view" : "views"
    }

    /// The whole window's reach.
    var reach: Int { views ?? likes }

    /// The share of views that became a like, repost or reply, for the whole
    /// window or for `post`. Nil without views to take a share of.
    func engagement(of post: Post? = nil) -> Double? {
        guard views != nil else { return nil }
        let seen = post?.reach ?? reach
        guard seen > 0 else { return nil }
        let acted = post.map { $0.likes + $0.reposts + $0.replies } ?? (likes + reposts + replies)
        return Double(acted) / Double(seen)
    }

    /// How tall each post's bar stands, 0 to 1. The square root of its share
    /// of the best one, so a single runaway post doesn't flatten the rest into
    /// a line; the exact figure shows when a bar is picked.
    var barHeights: [Double] {
        let peak = posts.map(\.reach).max() ?? 0
        guard peak > 0 else { return posts.map { _ in 0 } }
        return posts.map { (Double(max($0.reach, 0)) / Double(peak)).squareRoot() }
    }

    /// The best post's place among `posts`.
    var topIndex: Int? { posts.firstIndex { $0.tweetID == top.tweetID } }

    /// The post that did best: the most viewed, or the most liked when X
    /// gave no view counts.
    struct Top: Equatable {
        let tweetID: String
        let text: String
        let metric: String
    }

    /// The last `window` original posts of `tweets` (not reposts, not
    /// replies), or nil when there are fewer than `minimumPosts` to say
    /// anything about.
    static func make(from tweets: [Tweet], pinnedID: String? = nil) -> ProfileInsights? {
        let own = recent(of: tweets, pinnedID: pinnedID)
        guard own.count >= minimumPosts, let best = own.max(by: { score($0) < score($1) }) else { return nil }
        let known = own.compactMap(\.viewCount)
        return ProfileInsights(
            postCount: own.count,
            views: known.isEmpty ? nil : known.reduce(0, +),
            likes: own.reduce(0) { $0 + $1.likeCount },
            reposts: own.reduce(0) { $0 + $1.retweetCount },
            replies: own.reduce(0) { $0 + $1.replyCount },
            top: Top(tweetID: best.restID, text: line(best), metric: metric(best)),
            posts: own.sorted { $0.createdAt < $1.createdAt }.map { post in
                Post(tweetID: post.restID, text: line(post), createdAt: post.createdAt,
                     reach: known.isEmpty ? post.likeCount : post.viewCount ?? 0,
                     likes: post.likeCount, reposts: post.retweetCount, replies: post.replyCount)
            })
    }

    /// The posts the figures are about. A pinned post leads the list however
    /// old it is, so it only counts when it is as recent as the others: a hit
    /// from months ago would drown out how the last posts did.
    private static func recent(of tweets: [Tweet], pinnedID: String?) -> [Tweet] {
        let own = tweets.filter { $0.retweetedBy == nil && $0.inReplyToTweetID == nil }
        let others = own.filter { $0.restID != pinnedID }.prefix(window)
        guard let pinned = own.first(where: { $0.restID == pinnedID }), let oldest = others.map(\.createdAt).min(),
              pinned.createdAt < oldest else { return Array(own.prefix(window)) }
        return Array(others)
    }

    /// A post's words on one line, or what it is when it has none.
    private static func line(_ tweet: Tweet) -> String {
        let words = tweet.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard words.isEmpty else { return words }
        return tweet.media.isEmpty ? "Post" : "Post with media"
    }

    private static func score(_ tweet: Tweet) -> Int {
        tweet.viewCount ?? tweet.likeCount
    }

    private static func metric(_ tweet: Tweet) -> String {
        if let views = tweet.viewCount { return "\(Format.count(views)) \(views == 1 ? "view" : "views")" }
        return "\(Format.count(tweet.likeCount)) \(tweet.likeCount == 1 ? "like" : "likes")"
    }
}
