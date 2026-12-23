import Foundation
import Testing
import UnragerKit
@testable import Unrager

@MainActor
@Suite("Notifications list and settings")
struct NotificationsLogicTests {
    private func notif(_ id: String, type: String = "like", actors: [String], others: Int = 0, at seconds: Int,
                       tweet: String? = "9") throws -> XNotification {
        let people = actors.enumerated().map { index, name in
            #"{"handle":"\#(name)","name":"\#(name)","rest_id":"\#(index + 1)","verified":false}"#
        }
        let tweetField = tweet.map { "\"target_tweet_id\":\"\($0)\"," } ?? ""
        let json = """
        {"id":"\(id)","type":"\(type)","actors":[\(people.joined(separator: ","))],"others_count":\(others),
         \(tweetField)"timestamp":"\(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(seconds))))"}
        """
        return try UnragerJSON.decode(XNotification.self, from: Data(json.utf8))
    }

    @Test("A chip reports only the rows older than the unread ones it hides, so those stay unread")
    func reportableUnderAChip() throws {
        let olderLike = try notif("l1", actors: ["ann"], at: 100)
        let newerLike = try notif("l2", actors: ["ben"], at: 300)
        let hiddenMention = try notif("m1", type: "mention", actors: ["cy"], at: 200)
        let shown = [newerLike, olderLike]
        #expect(NotificationPresentation.reportable(shown: shown, hiddenUnread: []) == shown)
        #expect(NotificationPresentation.reportable(shown: shown, hiddenUnread: [hiddenMention]) == [olderLike])
        let sameInstant = try notif("m2", type: "mention", actors: ["dee"], at: 100)
        #expect(NotificationPresentation.reportable(shown: shown, hiddenUnread: [sameInstant]).isEmpty)
    }

    @Test("A grown group replaces its row and moves to the top; an unchanged one changes nothing")
    func mergeGrownGroup() throws {
        let old = try notif("a", actors: ["alice"], at: 100)
        let other = try notif("b", actors: ["bob"], at: 200)
        let items = ["a": old, "b": other]
        let grown = try notif("a", actors: ["alice", "bob"], others: 3, at: 300)
        let merged = NotificationsViewController.merge([grown], into: ["b", "a"], items: items)
        #expect(merged.order == ["a", "b"])
        #expect(merged.grown == ["a"])
        #expect(merged.incoming == [grown])

        let unchanged = NotificationsViewController.merge([other], into: ["b", "a"], items: items)
        #expect(unchanged.incoming.isEmpty && unchanged.order == ["b", "a"])

        let fresh = try notif("c", actors: ["cy"], at: 400)
        let both = NotificationsViewController.merge([fresh, grown], into: ["b", "a"], items: items)
        #expect(both.order == ["c", "a", "b"])
        #expect(both.grown == ["a"])
    }

    @Test("Names read the way a sentence does")
    func whoText() throws {
        #expect(NotificationPresentation.whoText(for: try notif("a", actors: [], at: 1)) == nil)
        #expect(NotificationPresentation.whoText(for: try notif("a", actors: ["ann"], at: 1)) == "ann")
        #expect(NotificationPresentation.whoText(for: try notif("a", actors: ["ann", "bo"], at: 1)) == "ann and bo")
        #expect(NotificationPresentation.whoText(for: try notif("a", actors: ["ann", "bo", "cy"], at: 1)) == "ann, bo and 1 other")
        #expect(NotificationPresentation.whoText(for: try notif("a", actors: ["ann", "bo"], others: 41, at: 1))
                == "ann, bo and 41 others")
        #expect(NotificationPresentation.whoText(for: try notif("a", actors: ["ann"], others: 1, at: 1)) == "ann and 1 other")
        #expect(NotificationPresentation.whoText(for: try notif("a", actors: ["ann"], others: 1201, at: 1)) == "ann and 1.2K others")
    }

    @Test("The raw type decides the style, whatever its case or underscores")
    func typeParsing() {
        #expect(NotificationType(raw: "Like") == .like)
        #expect(NotificationType(raw: "FAVORITE") == .like)
        #expect(NotificationType(raw: "retweet") == .repost)
        #expect(NotificationType(raw: "community_note") == .communityNote)
        #expect(NotificationType(raw: "poll_ended") == .other("poll ended"))
        #expect(NotificationType.reply.isConversation && NotificationType.quote.isConversation)
        #expect(NotificationType.like.isEngagement && !NotificationType.follow.isEngagement)
    }

    @Test("Chips narrow the list; Mentions takes replies, mentions and quotes")
    func categories() throws {
        let like = try notif("l", type: "Like", actors: ["a"], at: 1)
        let reply = try notif("r", type: "Reply", actors: ["a"], at: 1)
        let quote = try notif("q", type: "Quote", actors: ["a"], at: 1)
        let follow = try notif("f", type: "Follow", actors: ["a"], at: 1, tweet: nil)
        let repost = try notif("p", type: "Retweet", actors: ["a"], at: 1)
        let all = [like, reply, quote, follow, repost]
        #expect(all.filter(NotificationCategory.all.includes).count == 5)
        #expect(all.filter(NotificationCategory.mentions.includes).map(\.id) == ["r", "q"])
        #expect(all.filter(NotificationCategory.likes.includes).map(\.id) == ["l"])
        #expect(all.filter(NotificationCategory.reposts.includes).map(\.id) == ["p"])
        #expect(all.filter(NotificationCategory.follows.includes).map(\.id) == ["f"])
    }

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    @Test("Unread leads; the rest fall under their day, in order, with empty days left out")
    func sections() throws {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let rows = [
            try notif("new", actors: ["a"], at: 999_000),
            try notif("today", actors: ["a"], at: 990_000),
            try notif("today2", actors: ["a"], at: 960_000),
            try notif("yesterday", actors: ["a"], at: 900_000),
            try notif("week", actors: ["a"], at: 600_000),
            try notif("earlier", actors: ["a"], at: 100_000),
        ]
        let items = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        let result = NotificationPresentation.sections(
            order: rows.map(\.id), items: items, isUnread: { $0.id == "new" }, now: now, calendar: utc)
        #expect(result.map(\.section) == [.new, .today, .yesterday, .thisWeek, .earlier])
        #expect(result[1].ids == ["today", "today2"])

        let quiet = NotificationPresentation.sections(
            order: ["today", "week"], items: items, isUnread: { _ in false }, now: now, calendar: utc)
        #expect(quiet.map(\.section) == [.today, .thisWeek])
    }

    @Test("A time just after midnight is today, just before it is yesterday")
    func dayBoundary() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let midnight = Date(timeIntervalSince1970: 950_400)
        #expect(NotificationSection.bucket(for: midnight, now: now, calendar: utc) == .today)
        #expect(NotificationSection.bucket(for: midnight.addingTimeInterval(-1), now: now, calendar: utc) == .yesterday)
        #expect(NotificationSection.bucket(for: now.addingTimeInterval(3_600), now: now, calendar: utc) == .today)
    }

    @Test("The digest names the three biggest kinds, conversation first, people counted in full")
    func digest() throws {
        let like = try notif("l", type: "Like", actors: ["a", "b", "c"], others: 41, at: 1)
        let reply = try notif("r", type: "Reply", actors: ["a"], at: 1)
        let follow = try notif("f", type: "Follow", actors: ["a", "b"], others: 6, at: 1, tweet: nil)
        #expect(NotificationPresentation.digest(of: []) == nil)
        #expect(NotificationPresentation.digest(of: [like, reply, follow]) == "1 reply · 8 new followers · 44 likes")
        let repost = try notif("p", type: "Retweet", actors: ["a"], at: 1)
        #expect(NotificationPresentation.digest(of: [like, reply, follow, repost]) == "1 reply · 8 new followers · 1 repost")
        #expect(NotificationPresentation.digest(of: [try notif("x", type: "Follow", actors: ["a"], at: 1, tweet: nil)])
                == "1 new follower")
    }

    @Test("A row opens its post, else its people, else its person")
    func destinations() throws {
        #expect(NotificationPresentation.destination(of: try notif("a", actors: ["x"], at: 1)) == .post("9"))
        #expect(NotificationPresentation.destination(of: try notif("a", type: "Follow", actors: ["x", "y"], at: 1, tweet: nil)) == .people)
        #expect(NotificationPresentation.destination(of: try notif("a", type: "Follow", actors: ["x"], at: 1, tweet: nil))
                == .profile("x"))
        #expect(NotificationPresentation.destination(of: try notif("a", type: "Poll", actors: [], at: 1, tweet: nil)) == nil)
    }

    @Test("A post the user asked to hear about reads as the account's words and opens the post")
    func followedPost() throws {
        let post = try notif("p", type: "Post", actors: ["ann"], at: 1, tweet: "44")
        #expect(NotificationType(raw: post.type) == .post)
        #expect(NotificationType.post.showsTheirWords && !NotificationType.post.isConversation)
        #expect(NotificationPresentation.destination(of: post) == .post("44"))
        #expect(NotificationPresentation.canLike(post))
        #expect(NotificationPresentation.bannerCopy(for: post).title == "ann posted")
        #expect(!NotificationCategory.mentions.includes(post))
    }

    @Test("A Community Note says so in a line and opens the note's page")
    func communityNote() throws {
        let json = """
        {"id":"n","type":"CommunityNote","actors":[],
         "message":"Readers added a Community Note to a post to which you replied, Liked or reposted",
         "target_tweet_snippet":"The clip is spliced.","url":"https://x.com/i/birdwatch/n/1",
         "timestamp":"2026-06-19T12:00:00Z"}
        """
        let note = try UnragerJSON.decode(XNotification.self, from: Data(json.utf8))
        #expect(NotificationPresentation.headline(for: note)
                == "Readers added a Community Note to a post you engaged with")
        #expect(NotificationPresentation.destination(of: note)
                == .page(URL(string: "https://x.com/i/birdwatch/n/1")!))
        #expect(NotificationPresentation.bannerCopy(for: note).body == "The clip is spliced.")
    }

    @Test("Only what someone wrote to the user about a post can be liked back")
    func likeEligibility() throws {
        #expect(NotificationPresentation.canLike(try notif("r", type: "Reply", actors: ["a"], at: 1)))
        #expect(NotificationPresentation.canLike(try notif("m", type: "Mention", actors: ["a"], at: 1)))
        #expect(NotificationPresentation.canLike(try notif("q", type: "Quote", actors: ["a"], at: 1)))
        #expect(!NotificationPresentation.canLike(try notif("l", type: "Like", actors: ["a"], at: 1)))
        #expect(!NotificationPresentation.canLike(try notif("p", type: "Retweet", actors: ["a"], at: 1)))
        #expect(!NotificationPresentation.canLike(try notif("f", type: "Follow", actors: ["a"], at: 1, tweet: nil)))
        #expect(!NotificationPresentation.canLike(try notif("r", type: "Reply", actors: ["a"], at: 1, tweet: nil)))
    }

    @Test("A liked-your-post row opens the post's own list of likes, one liker or many")
    func likedPostList() throws {
        #expect(NotificationPresentation.likedPostID(of: try notif("l", type: "Like", actors: ["a"], at: 1)) == "9")
        #expect(NotificationPresentation.likedPostID(of: try notif("l", type: "Like", actors: ["a", "b"], others: 8, at: 1)) == "9")
        #expect(NotificationPresentation.likedPostID(of: try notif("l", type: "Like", actors: ["a"], at: 1, tweet: nil)) == nil)
        #expect(NotificationPresentation.likedPostID(of: try notif("p", type: "Retweet", actors: ["a"], at: 1)) == nil)
    }

    @Test("A heart flips at once, goes out once, and comes back when the server refuses")
    func likeToggle() async throws {
        let original = Engagement.send
        defer { Engagement.send = original }
        let sent = Box<[Bool]>([])
        Engagement.send = { _, on, _ in
            sent.value.append(on)
            try await Task.sleep(for: .milliseconds(30))
        }
        let reply = try notif("r", type: "Reply", actors: ["a"], at: 1)
        let likes = NotificationLikes()
        let changes = Box<[String]>([])
        likes.onChange = { changes.value.append($0) }
        #expect(likes.isLiked(reply) == false)
        #expect(likes.isLiked(try notif("l", type: "Like", actors: ["a"], at: 1)) == nil)
        likes.toggle(reply) { _ in }
        likes.toggle(reply) { _ in }
        #expect(likes.isLiked(reply) == true)
        try await Task.sleep(for: .milliseconds(150))
        #expect(sent.value == [true])

        Engagement.send = { _, _, _ in throw URLError(.notConnectedToInternet) }
        let failures = Box<Int>(0)
        likes.toggle(reply) { _ in failures.value += 1 }
        #expect(likes.isLiked(reply) == false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(likes.isLiked(reply) == true)
        #expect(failures.value == 1)
        #expect(changes.value == ["9", "9", "9"])
    }

    private final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    @Test("Banner copy names the people, falls back to X's message, and never says Someone Poll")
    func bannerCopy() throws {
        let like = try notif("l", type: "Like", actors: ["ann", "bo"], others: 3, at: 1)
        #expect(NotificationPresentation.bannerCopy(for: like).title == "ann, bo and 3 others liked your post")
        let message = try UnragerJSON.decode(XNotification.self, from: Data(
            #"{"id":"m","type":"poll","actors":[],"message":"Your poll has ended","timestamp":"2026-01-01T00:00:00Z"}"#.utf8))
        #expect(NotificationPresentation.bannerCopy(for: message).title == "Your poll has ended")
    }

    @Test("The people list says how many X left out")
    func othersNote() {
        #expect(NotificationActorsViewController.othersNote(0) == nil)
        #expect(NotificationActorsViewController.othersNote(1) == "And 1 other X doesn't list here.")
        #expect(NotificationActorsViewController.othersNote(47) == "And 47 others X doesn't list here.")
        #expect(NotificationActorsViewController.othersNote(1201) == "And \(1201.formatted()) others X doesn't list here.")
    }

    @Test("Diagnostics say when the last check ran and why it failed")
    func diagnosticsText() {
        let now = Date(timeIntervalSince1970: 10_000)
        #expect(NotificationSettingsViewController.checkText(at: nil, error: nil, now: now) == "Not yet")
        #expect(NotificationSettingsViewController.checkText(at: now, error: nil, now: now) == "OK, just now")
        #expect(NotificationSettingsViewController.checkText(
            at: now.addingTimeInterval(-120), error: nil, now: now) == "OK, 2m ago")
        #expect(NotificationSettingsViewController.checkText(
            at: now.addingTimeInterval(-30), error: "Server unreachable", now: now)
            == "Failed 30s ago: Server unreachable")
        #expect(NotificationSettingsViewController.permissionText(.denied) == "Off in iOS Settings")
        #expect(NotificationSettingsViewController.permissionText(nil) == "Checking…")
        #expect(NotificationSettingsViewController.seenSyncText(.unsupported) == "Off: this server doesn't sync it")
    }

    @Test("The banners footer explains a refusal in iOS Settings and a window that never applies")
    func bannersFooter() {
        let plain = NotificationSettingsViewController.bannersFooter(
            deniedBySystem: false, bannersOn: true, quietHoursOn: true, quietStart: 22 * 60, quietEnd: 8 * 60)
        #expect(plain.hasPrefix("While Unrager is open"))
        let denied = NotificationSettingsViewController.bannersFooter(
            deniedBySystem: true, bannersOn: true, quietHoursOn: false, quietStart: 0, quietEnd: 0)
        #expect(denied.hasPrefix("Off in iOS Settings"))
        let same = NotificationSettingsViewController.bannersFooter(
            deniedBySystem: false, bannersOn: true, quietHoursOn: true, quietStart: 600, quietEnd: 600)
        #expect(same.hasPrefix("Start and end are the same"))
        let off = NotificationSettingsViewController.bannersFooter(
            deniedBySystem: true, bannersOn: false, quietHoursOn: true, quietStart: 600, quietEnd: 600)
        #expect(off.hasPrefix("While Unrager is open"))
    }
}
