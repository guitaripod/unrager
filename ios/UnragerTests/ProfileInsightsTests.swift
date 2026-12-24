import Foundation
import Testing
import UnragerKit
@testable import Unrager

@MainActor
@Suite("Profile insights")
struct ProfileInsightsTests {
    private func tweet(_ id: String, likes: Int, reposts: Int = 0, replies: Int = 0, views: Int? = nil,
                       reply: Bool = false, repost: Bool = false, text: String = "t", day: Int = 1) throws -> Tweet {
        let user = #"{"rest_id":"1","handle":"a","name":"A","verified":false,"followers":0,"following":0}"#
        let json = """
        {"rest_id":"\(id)","author":\(user),"created_at":"2026-01-\(day < 10 ? "0" : "")\(day)T00:00:00Z","text":"\(text)",
         "reply_count":\(replies),"retweet_count":\(reposts),"like_count":\(likes),"quote_count":0,
         "bookmark_count":0,"favorited":false,"retweeted":false,"bookmarked":false,"media":[],
         "url":"https://x.com/a/status/\(id)","urls":[]
         \(views.map { ",\"view_count\":\($0)" } ?? "")
         \(reply ? #","in_reply_to_tweet_id":"9""# : "")
         \(repost ? ",\"retweeted_by\":\(user)" : "")}
        """
        return try UnragerJSON.decode(Tweet.self, from: Data(json.utf8))
    }

    @Test("Totals cover the account's own original posts and the best one is picked by views")
    func totals() throws {
        let tweets = [
            try tweet("1", likes: 10, reposts: 1, replies: 2, views: 1_000, text: "first"),
            try tweet("2", likes: 5, reposts: 0, replies: 1, views: 4_000, text: "second"),
            try tweet("3", likes: 1, reposts: 3, replies: 0, views: 500),
            try tweet("4", likes: 999, reply: true),
            try tweet("5", likes: 999, repost: true),
        ]
        let insights = try #require(ProfileInsights.make(from: tweets))
        #expect(insights.postCount == 3)
        #expect(insights.views == 5_500)
        #expect(insights.likes == 16)
        #expect(insights.reposts == 4)
        #expect(insights.replies == 3)
        #expect(insights.top == .init(tweetID: "2", text: "second", metric: "4K views"))
    }

    @Test("Without view counts the most liked post wins and says likes")
    func likesFallback() throws {
        let tweets = [try tweet("1", likes: 3), try tweet("2", likes: 9), try tweet("3", likes: 1)]
        let insights = try #require(ProfileInsights.make(from: tweets))
        #expect(insights.views == nil)
        #expect(insights.top.tweetID == "2")
        #expect(insights.top.metric == "9 likes")
    }

    @Test("Too few posts say nothing, and only the last twenty count")
    func limits() throws {
        #expect(ProfileInsights.make(from: [try tweet("1", likes: 1), try tweet("2", likes: 1)]) == nil)
        let many = try (0..<30).map { try tweet("\($0)", likes: 1) }
        #expect(ProfileInsights.make(from: many)?.postCount == ProfileInsights.window)
    }

    @Test("The chart runs oldest to newest, with a pinned old post first and the best one marked")
    func chartOrder() throws {
        let tweets = [
            try tweet("pinned", likes: 4, views: 27_000, day: 1),
            try tweet("new", likes: 1, views: 40, day: 20),
            try tweet("mid", likes: 2, views: 216, text: #"two\n  lines"#, day: 9),
        ]
        let insights = try #require(ProfileInsights.make(from: tweets))
        #expect(insights.posts.map(\.tweetID) == ["pinned", "mid", "new"])
        #expect(insights.topIndex == 0)
        #expect(insights.posts[1].text == "two lines")
        #expect(insights.barHeights[0] == 1)
        #expect(abs(insights.barHeights[1] - 0.0894) < 0.001)
    }

    @Test("A pinned post from before the others is left out of the figures, a recent one counts")
    func pinnedPost() throws {
        let recent = try (10...13).map { try tweet("\($0)", likes: 1, views: 100, day: $0) }
        let old = try tweet("old", likes: 50, views: 27_000, day: 2)
        let without = try #require(ProfileInsights.make(from: [old] + recent, pinnedID: "old"))
        #expect(without.postCount == 4)
        #expect(without.views == 400)
        #expect(without.top.tweetID != "old")

        let fresh = try tweet("fresh", likes: 50, views: 900, day: 12)
        let with = try #require(ProfileInsights.make(from: [fresh] + recent, pinnedID: "fresh"))
        #expect(with.postCount == 5)
        #expect(with.top.tweetID == "fresh")
    }

    @Test("Engagement is a share of views, for all posts or one, and absent without views")
    func engagement() throws {
        let tweets = [try tweet("1", likes: 6, reposts: 1, replies: 3, views: 100, day: 1),
                      try tweet("2", likes: 0, views: 100, day: 2), try tweet("3", likes: 0, views: 0, day: 3)]
        let insights = try #require(ProfileInsights.make(from: tweets))
        #expect(insights.engagement() == 0.05)
        #expect(insights.engagement(of: insights.posts[0]) == 0.1)
        #expect(insights.engagement(of: insights.posts[2]) == nil)
        #expect(insights.reachNoun(for: 1) == "view")

        let unseen = try #require(ProfileInsights.make(from: try (1...3).map { try tweet("\($0)", likes: $0) }))
        #expect(unseen.engagement() == nil)
        #expect(unseen.reach == 6)
        #expect(unseen.reachNoun(for: 6) == "likes")
        let quiet = try #require(ProfileInsights.make(from: try (1...3).map { try tweet("\($0)", likes: 0) }))
        #expect(quiet.barHeights == [0, 0, 0])
    }

    @Test("A touch anywhere on the chart picks a post, the edges included")
    func chartTouches() {
        #expect(RecentPostsChart.index(at: -5, width: 180, count: 18, widest: 20) == 0)
        #expect(RecentPostsChart.index(at: 95, width: 180, count: 18, widest: 20) == 9)
        #expect(RecentPostsChart.index(at: 180, width: 180, count: 18, widest: 20) == 17)
        #expect(RecentPostsChart.index(at: 145, width: 200, count: 3, widest: 20) == 0)
        #expect(RecentPostsChart.index(at: 199, width: 200, count: 3, widest: 20) == 2)
        #expect(RecentPostsChart.index(at: 10, width: 0, count: 18, widest: 20) == nil)
        #expect(RecentPostsChart.index(at: 10, width: 180, count: 0, widest: 20) == nil)
    }
}
