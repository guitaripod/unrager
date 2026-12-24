import UnragerKit

/// How a profile's Posts tab orders tweets. `.newest` is X's own order
/// (newest first, pinned first); `.oldest` sorts every loaded post — the
/// pinned one included — oldest-first; each metric mode sorts them
/// descending by its metric, ties keeping the incoming order.
enum PostSort: String, CaseIterable, Codable {
    case newest, oldest, likes, replies, retweets, views

    /// Orders `tweets` by `sort`: Newest is the identity, Oldest sorts
    /// ascending, every metric mode sorts descending, and all are stable, so
    /// ties keep X's order.
    static func sorted(_ tweets: [Tweet], by sort: PostSort) -> [Tweet] {
        switch sort {
        case .newest:
            return tweets
        case .oldest:
            return tweets.sorted { $0.createdAt < $1.createdAt }
        case .likes:
            return tweets.sorted { $0.likeCount > $1.likeCount }
        case .replies:
            return tweets.sorted { $0.replyCount > $1.replyCount }
        case .retweets:
            return tweets.sorted { $0.retweetCount > $1.retweetCount }
        case .views:
            return tweets.sorted { viewCount(of: $0) > viewCount(of: $1) }
        }
    }

    /// A post's sort value for Views: its view count, falling back to likes,
    /// since many posts carry no view count.
    private static func viewCount(of tweet: Tweet) -> Int {
        tweet.viewCount ?? tweet.likeCount
    }
}