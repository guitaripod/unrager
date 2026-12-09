import Foundation
import Testing
import UIKit
import UnragerKit
@testable import Unrager

@Suite("Thread row state")
struct ThreadRowStateTests {
    private func tweet(
        text: String = "hello world", likeCount: Int = 10, quote: String? = nil
    ) throws -> Tweet {
        let quoted = quote.map { """
        "quoted_tweet":{"rest_id":"7","author":{"rest_id":"8","handle":"q","name":"Quoter","verified":false,
          "followers":0,"following":0},"created_at":"2026-06-19T12:00:00Z","text":"\($0)",
          "reply_count":0,"retweet_count":0,"like_count":0,"quote_count":0,"bookmark_count":0,
          "in_reply_to_tweet_id":"6","url":"https://x.com/q/status/7"},
        """ } ?? ""
        let json = """
        {"rest_id":"1","author":{"rest_id":"2","handle":"a","name":"Ada","verified":false,
          "followers":0,"following":0},"created_at":"2026-06-19T12:00:00Z","text":"\(text)",\(quoted)
          "reply_count":3,"retweet_count":4,"like_count":\(likeCount),"quote_count":0,
          "bookmark_count":1,"retweeted":false,"bookmarked":false,
          "url":"https://x.com/a/status/1"}
        """
        return try UnragerJSON.decode(Tweet.self, from: Data(json.utf8))
    }

    private func state(
        _ tweet: Tweet, width: CGFloat = 390, indent: Int = 0, implied: Set<String>? = nil,
        focal: Bool = false, statsOpen: Bool = false, viewer: String? = "me"
    ) -> ThreadRowState {
        ThreadRowState(
            tweet: tweet, width: width, indent: indent, implied: implied, focal: focal,
            own: viewer != nil && viewer == tweet.author.handle, statsOpen: statsOpen,
            imagesEnabled: true, viewer: viewer)
    }

    @Test("A conversation that comes back unchanged binds none of its rows again")
    func unchangedThreadRebindsNothing() throws {
        let before = [try tweet(), try tweet(text: "second")]
        var rendered: [String: ThreadRowState] = [:]
        for post in before { rendered[post.restID] = state(post) }

        let later = [try tweet(), try tweet(text: "second")]
        var held: [String: Tweet] = [:]
        for post in later { held[post.restID] = post }
        let stale = ThreadRowState.stale(
            among: later.map(\.restID), rendered: rendered,
            state: { id in held[id].map { state($0) } })
        #expect(stale.isEmpty)
    }

    @Test("A row never bound, or gone from the thread, is left to the snapshot")
    func unboundAndMissingRows() throws {
        let post = try tweet()
        var held = [post.restID: post]
        let never = ThreadRowState.stale(among: [post.restID], rendered: [:],
                                         state: { id in held[id].map { state($0) } })
        #expect(never == [post.restID])

        held = [:]
        let gone = ThreadRowState.stale(among: [post.restID], rendered: [:],
                                        state: { id in held[id].map { state($0) } })
        #expect(gone.isEmpty)
    }

    @Test("A count, a flag or an edited body binds only that row again")
    func postChangesRebindTheRow() throws {
        let row = state(try tweet())
        #expect(state(try tweet(likeCount: 11)) != row)
        #expect(state(try tweet(text: "hello worlds")) != row)
        #expect(state(try tweet(quote: "quoted text")) != row)

        let liked = ThreadRowState(
            tweet: try UnragerJSON.decode(Tweet.self, from: Data("""
            {"rest_id":"1","author":{"rest_id":"2","handle":"a","name":"Ada","verified":false,
              "followers":0,"following":0},"created_at":"2026-06-19T12:00:00Z","text":"hello world",
              "reply_count":3,"retweet_count":4,"like_count":11,"quote_count":0,
              "bookmark_count":1,"favorited":true,"retweeted":false,"bookmarked":false,
              "url":"https://x.com/a/status/1"}
            """.utf8)), width: 390, indent: 0, implied: nil, focal: false, own: false,
            statsOpen: false, imagesEnabled: true, viewer: "me")
        #expect(liked != row)
    }

    @Test("How the thread presents a row binds it again")
    func presentationChangesRebindTheRow() throws {
        let post = try tweet()
        let row = state(post)
        #expect(state(post, width: 320) != row)
        #expect(state(post, indent: 2) != row)
        #expect(state(post, implied: ["Ada"]) != row)
        #expect(state(post, focal: true) != row)
        #expect(state(post, statsOpen: true) != row)
        #expect(state(post, viewer: nil) != row)
    }
}
