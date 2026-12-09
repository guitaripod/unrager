import Foundation
import Testing
import UIKit
import UnragerKit
@testable import Unrager

@Suite("Tweet row measuring")
struct TweetCellMeasureTests {
    private func tweet(_ text: String) throws -> Tweet {
        let data = try JSONSerialization.data(withJSONObject: [
            "rest_id": "1",
            "author": ["rest_id": "2", "handle": "a", "name": "Ada", "verified": false,
                       "followers": 0, "following": 0],
            "created_at": "2026-06-19T12:00:00Z",
            "text": text,
            "reply_count": 3, "retweet_count": 4, "like_count": 10, "quote_count": 0,
            "bookmark_count": 1, "retweeted": false, "bookmarked": false,
            "url": "https://x.com/a/status/1",
        ])
        return try UnragerJSON.decode(Tweet.self, from: data)
    }

    @Test("A rebind measures a row's height once, and only when it can have changed")
    @MainActor
    func heightMeasuredOncePerChange() throws {
        let cell = TweetCell(frame: CGRect(x: 0, y: 0, width: 390, height: 300))
        let post = try tweet(String(repeating: "a long post body. ", count: 120))
        cell.configure(with: post, imagesEnabled: false, contentWidth: 390)

        PerfProbe.begin()
        let height = cell.fittedHeight(forWidth: 390)
        let again = cell.fittedHeight(forWidth: 390)
        let narrower = cell.fittedHeight(forWidth: 320)
        cell.invalidateIntrinsicContentSize()
        let remeasured = cell.fittedHeight(forWidth: 390)
        let probes = PerfProbe.end()

        #expect(height == again)
        #expect(narrower > height)
        #expect(remeasured == height)
        #expect(probes["measure"]?.count == 3)
    }
}
