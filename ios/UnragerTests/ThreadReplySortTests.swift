import Foundation
import Testing
import UnragerKit
@testable import Unrager

/// A thread whose pages are scripted per order and cursor, each answered after
/// a delay, so a test can choose an order while another is still on its way.
@MainActor
private final class ScriptedThread {
    typealias Answer = (delay: Duration, page: Result<ThreadView, Error>)
    var answers: [String: Answer] = [:]
    private(set) var asked: [String] = []
    let controller: ThreadViewController

    init(replyCount: Int = 50) throws {
        controller = ThreadViewController(tweet: try Self.tweet("focal", to: nil, replyCount: replyCount))
        controller.fetchPage = { [weak self] cursor, sort in
            guard let self else { throw CancellationError() }
            let key = [sort.rawValue, cursor].compactMap { $0 }.joined(separator: "+")
            asked.append(key)
            guard let answer = answers[key] else { throw URLError(.badServerResponse) }
            try? await Task.sleep(for: answer.delay)
            return try answer.page.get()
        }
    }

    static func json(_ id: String, to parent: String?, likes: Int = 0, replyCount: Int = 0) -> String {
        """
        {"rest_id":"\(id)","author":{"rest_id":"2","handle":"a","name":"A","verified":false,"followers":0,
          "following":0},"created_at":"2026-12-22T12:00:00Z","text":"hi","reply_count":\(replyCount),
          "retweet_count":0,"like_count":\(likes),"quote_count":0,"view_count":null,
          "in_reply_to_tweet_id":\(parent.map { "\"\($0)\"" } ?? "null"),"url":"https://x.com/a/status/\(id)"}
        """
    }

    static func tweet(_ id: String, to parent: String?, replyCount: Int = 0) throws -> Tweet {
        try UnragerJSON.decode(Tweet.self, from: Data(json(id, to: parent, replyCount: replyCount).utf8))
    }

    /// Scripts the answer to `key` ("newest", "newest+c1"): replies to the post
    /// by id, liked as many times as `likes` says.
    func answer(_ key: String, _ ids: [String], likes: [String: Int] = [:], cursor: String? = nil,
                sort: ReplySort?, after delay: Duration = .zero) throws {
        let replies = ids.map { Self.json($0, to: "focal", likes: likes[$0] ?? 0) }.joined(separator: ",")
        let json = """
        {"replies":[\(replies)],"cursor":\(cursor.map { "\"\($0)\"" } ?? "null"),
         "sort":\(sort.map { "\"\($0.rawValue)\"" } ?? "null")}
        """
        answers[key] = (delay, .success(try UnragerJSON.decode(ThreadView.self, from: Data(json.utf8))))
    }

    func open() async {
        controller.loadViewIfNeeded()
        await settle()
    }

    /// Reads the next page, which a list too short to scroll has already asked
    /// for on its own.
    func readOn() async {
        controller.loadMore()
        await settle()
    }

    func settle(_ milliseconds: Int = 60) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }
}

@MainActor
@Suite("Thread reply order", .serialized)
struct ThreadReplySortTests {
    init() { AppSettings.replySort = .top }

    @Test("A new order comes from X, pages on in that order, and the way back is instant")
    func ordersAreReadFromX() async throws {
        let thread = try ScriptedThread()
        try thread.answer("top", ["a", "b", "c"], cursor: "t1", sort: .top)
        try thread.answer("top+t1", ["c", "d"], sort: .top)
        try thread.answer("newest", ["z", "y", "x"], cursor: "n1", sort: .newest)
        try thread.answer("newest+n1", ["x", "w"], sort: .newest)
        await thread.open()
        await thread.readOn()
        #expect(thread.controller.shownReplies == ["a", "b", "c", "d"])

        thread.controller.chooseSort(.newest)
        await thread.settle()
        await thread.readOn()
        #expect(thread.controller.shownReplies == ["z", "y", "x", "w"])

        thread.controller.chooseSort(.top)
        #expect(thread.controller.shownReplies == ["a", "b", "c", "d"])
        thread.controller.chooseSort(.newest)
        #expect(thread.controller.shownReplies == ["z", "y", "x", "w"])
        #expect(thread.asked == ["top", "top+t1", "newest", "newest+n1"])
        AppSettings.replySort = .top
    }

    @Test("Only the last order chosen lands, however late an earlier one answers")
    func lateAnswersAreDropped() async throws {
        let thread = try ScriptedThread()
        try thread.answer("top", ["a", "b", "c"], cursor: "t1", sort: .top)
        try thread.answer("newest", ["z"], cursor: "n1", sort: .newest, after: .milliseconds(120))
        try thread.answer("liked", ["m"], cursor: "l1", sort: .liked, after: .milliseconds(20))
        await thread.open()
        thread.controller.chooseSort(.newest)
        thread.controller.chooseSort(.liked)
        await thread.settle(250)
        #expect(thread.controller.shownReplies == ["m"])

        thread.controller.chooseSort(.newest)
        thread.controller.chooseSort(.liked)
        await thread.settle(250)
        #expect(thread.controller.shownReplies == ["m"])
        #expect(thread.controller.sortChoice == .liked)
        AppSettings.replySort = .top
    }

    @Test("An order X couldn't give leaves the replies and the choice as they were")
    func failureGoesBack() async throws {
        let thread = try ScriptedThread()
        try thread.answer("top", ["a", "b", "c"], cursor: "t1", sort: .top)
        await thread.open()
        thread.controller.chooseSort(.liked)
        await thread.settle()
        #expect(thread.controller.shownReplies == ["a", "b", "c"])
        #expect(thread.controller.sortChoice == .top)
        #expect(AppSettings.replySort == .top)
    }

    @Test("With every reply in hand the order is worked out without asking")
    func wholeThreadsSortHere() async throws {
        let thread = try ScriptedThread(replyCount: 3)
        try thread.answer("top", ["a", "b", "c"], likes: ["a": 1, "b": 9, "c": 4], sort: .top)
        await thread.open()
        thread.controller.chooseSort(.liked)
        #expect(thread.controller.shownReplies == ["b", "c", "a"])
        #expect(thread.asked == ["top"])
        AppSettings.replySort = .top
    }

    @Test("A server too old to sort has its page put in order here")
    func olderServer() async throws {
        let thread = try ScriptedThread()
        try thread.answer("top", ["a", "b", "c"], cursor: "t1", sort: nil)
        try thread.answer("liked", ["a", "b", "c"], likes: ["c": 7, "b": 2], cursor: "t1", sort: nil)
        await thread.open()
        thread.controller.chooseSort(.liked)
        await thread.settle()
        #expect(thread.controller.shownReplies == ["c", "b", "a"])
        AppSettings.replySort = .top
    }

    @Test("The next thread opens in the order last chosen, and a thread with little to sort has no chips")
    func choiceIsRememberedAndChipsNeedReplies() async throws {
        let first = try ScriptedThread()
        try first.answer("top", ["a", "b", "c"], cursor: "t1", sort: .top)
        try first.answer("newest", ["z", "y", "x"], cursor: "n1", sort: .newest)
        await first.open()
        #expect(first.controller.sortChips.map(\.title) == ["Top", "Newest", "Most liked"])
        first.controller.chooseSort(.newest)
        await first.settle()

        let second = try ScriptedThread(replyCount: 2)
        try second.answer("newest", ["b", "a"], sort: .newest)
        await second.open()
        #expect(second.asked == ["newest"])
        #expect(second.controller.sortChips.isEmpty)
        AppSettings.replySort = .top
    }
}
