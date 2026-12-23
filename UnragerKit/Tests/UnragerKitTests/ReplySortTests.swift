import Foundation
import Testing
@testable import UnragerKit

@Suite("Reply order")
struct ReplySortTests {
    private func reply(_ id: String, to parent: String = "focal", likes: Int = 0, minute: Int = 0) throws -> Tweet {
        let json = """
        {"rest_id":"\(id)","author":{"rest_id":"2","handle":"a","name":"A","verified":false,
          "followers":0,"following":0},"created_at":"2026-12-22T12:\(String(format: "%02d", minute)):00Z","text":"hi",
          "reply_count":0,"retweet_count":0,"like_count":\(likes),"quote_count":0,"view_count":null,
          "in_reply_to_tweet_id":"\(parent)","url":"https://x.com/a/status/\(id)"}
        """
        return try UnragerJSON.decode(Tweet.self, from: Data(json.utf8))
    }

    private func conversation() throws -> [Tweet] {
        try [
            reply("a", likes: 5, minute: 1),
            reply("a1", to: "a", likes: 900, minute: 50),
            reply("a2", to: "a1", likes: 2, minute: 51),
            reply("b", likes: 40, minute: 9),
            reply("c", likes: 5, minute: 30),
            reply("c1", to: "c", minute: 31),
        ]
    }

    @Test("A reply's answers stay under it, however deep")
    func branches() throws {
        let branches = try ReplyBranches.split(conversation()).map { $0.map(\.restID) }
        #expect(branches == [["a", "a1", "a2"], ["b"], ["c", "c1"]])
    }

    @Test("Conversations are ordered by the reply that opens them, ties as they came")
    func ordering() throws {
        let replies = try conversation()
        #expect(ReplyBranches.sorted(replies, by: .liked).map(\.restID) == ["b", "a", "a1", "a2", "c", "c1"])
        #expect(ReplyBranches.sorted(replies, by: .newest).map(\.restID) == ["c", "c1", "b", "a", "a1", "a2"])
        #expect(ReplyBranches.sorted(replies, by: .top).map(\.restID) == replies.map(\.restID))
    }

    @Test("Any shuffle of conversations keeps every reply once and every parent above its answer")
    func wholeness() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var replies: [Tweet] = []
            for index in 0..<Int.random(in: 1...40, using: &random) {
                let parent = Bool.random(using: &random) ? replies.randomElement(using: &random)?.restID : nil
                replies.append(try reply("\(index)", to: parent ?? "focal", likes: Int.random(in: 0...4, using: &random),
                                         minute: Int.random(in: 0...59, using: &random)))
            }
            for sort in ReplySort.allCases {
                let sorted = ReplyBranches.sorted(replies, by: sort)
                #expect(Set(sorted.map(\.restID)) == Set(replies.map(\.restID)))
                #expect(sorted.count == replies.count)
                let place = Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($1.restID, $0) })
                for tweet in sorted {
                    guard let parent = tweet.inReplyToTweetID.flatMap({ place[$0] }) else { continue }
                    #expect(parent < place[tweet.restID]!)
                }
            }
        }
    }

    @Test("Pages append without repeats, and an order ends with the cursor or an empty answer")
    func paging() {
        var list = ReplyList()
        list.append(["1", "2", "2"], cursor: "c1")
        #expect(list == ReplyList(ids: ["1", "2"], cursor: "c1", isComplete: false))
        list.append(["2", "3"], cursor: "c2")
        #expect(list.ids == ["1", "2", "3"])
        #expect(!list.isComplete)
        list.append(["3"], cursor: "c3")
        #expect(list.isComplete)

        var short = ReplyList()
        short.append(["1"], cursor: nil)
        #expect(short.isComplete)
        short.remove("1")
        #expect(short.ids.isEmpty)
    }

    @Test("A page says which order it came in; an older server or an unknown order leaves it out")
    func threadViewSort() throws {
        func sort(_ json: String) throws -> ReplySort? {
            try UnragerJSON.decode(ThreadView.self, from: Data(json.utf8)).sort
        }
        #expect(try sort(#"{"replies":[],"cursor":null,"sort":"newest"}"#) == .newest)
        #expect(try sort(#"{"replies":[],"cursor":null}"#) == nil)
        #expect(try sort(#"{"replies":[],"cursor":null,"sort":"loudest"}"#) == nil)
    }
}
