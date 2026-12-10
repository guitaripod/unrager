import Foundation
import Testing
import UIKit
import UnragerKit
import UserNotifications
@testable import Unrager

/// What a system banner is made of: the buttons it wears, the facts a tap brings
/// back, how a post's activity gathers, and the copy that reads beside a
/// thumbnail.
@MainActor
@Suite("Notification banners")
struct NotificationBannerTests {
    private func notif(
        _ id: String, type: String = "like", actors: [String] = ["ann"], avatar: String? = nil,
        at seconds: Int = 100, tweet: String? = "9", snippet: String? = nil,
        others: Int = 0, favorited: Bool = false
    ) throws -> XNotification {
        let people = actors.enumerated().map { index, name in
            let avatarField = avatar.map { ",\"avatar_url\":\"\($0)\"" } ?? ""
            return #"{"handle":"\#(name)","name":"\#(name)","rest_id":"\#(index + 1)","verified":false\#(avatarField)}"#
        }
        var fields: [String] = [
            "\"id\":\"\(id)\"", "\"type\":\"\(type)\"",
            "\"actors\":[\(people.joined(separator: ","))]",
            "\"others_count\":\(others)",
            "\"timestamp\":\"\(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(seconds))))\"",
            "\"target_tweet_favorited\":\(favorited)",
        ]
        if let tweet { fields.append("\"target_tweet_id\":\"\(tweet)\"") }
        if let snippet { fields.append("\"target_tweet_snippet\":\"\(snippet.replacingOccurrences(of: "\"", with: "\\\""))\"") }
        let json = "{" + fields.joined(separator: ",") + "}"
        return try UnragerJSON.decode(XNotification.self, from: Data(json.utf8))
    }

    // MARK: - Buttons

    @Test("Someone's words can be answered, a follower followed back, a post liked")
    func categories() throws {
        #expect(NotificationBanners.category(for: try notif("a", type: "reply")) == NotificationBanners.Identifier.conversation)
        #expect(NotificationBanners.category(for: try notif("a", type: "mention")) == NotificationBanners.Identifier.conversation)
        #expect(NotificationBanners.category(for: try notif("a", type: "quote")) == NotificationBanners.Identifier.conversation)
        #expect(NotificationBanners.category(for: try notif("a", type: "follow")) == NotificationBanners.Identifier.follow)
        #expect(NotificationBanners.category(for: try notif("a", type: "like")) == NotificationBanners.Identifier.engagement)
        #expect(NotificationBanners.category(for: try notif("a", type: "post")) == NotificationBanners.Identifier.post)
        #expect(NotificationBanners.category(for: try notif("a", type: "poll")) == NotificationBanners.Identifier.engagement)
    }

    @Test("A tap brings back the post, the person and what the row was about")
    func payloadRoundTrip() throws {
        let notification = try notif("row", type: "reply", actors: ["ann"], at: 1_700_000_000,
                                     tweet: "42", favorited: true)
        let payload = NotificationBanners.payload(
            from: NotificationBanners.userInfo(for: notification),
            actionIdentifier: UNNotificationDefaultActionIdentifier, text: nil)
        #expect(payload?.action == .open)
        #expect(payload?.notificationID == "row")
        #expect(payload?.tweetID == "42")
        #expect(payload?.handle == "ann")
        #expect(payload?.actorID == "1")
        #expect(payload?.favorited == true)
        #expect(payload?.read?.id == "row")
        #expect(payload?.read?.timestamp == notification.timestamp)
    }

    @Test("Each button says what to do, and a dismissed banner says nothing")
    func payloadActions() throws {
        let info = NotificationBanners.userInfo(for: try notif("row", type: "mention", tweet: "7"))
        func action(_ identifier: String, text: String? = nil) -> NotificationBanners.Payload? {
            NotificationBanners.payload(from: info, actionIdentifier: identifier, text: text)
        }
        #expect(action(NotificationBanners.Identifier.like)?.action == .like)
        #expect(action(NotificationBanners.Identifier.followBack)?.action == .followBack)
        #expect(action(NotificationBanners.Identifier.markAllRead)?.action == .markAllRead)
        let reply = action(NotificationBanners.Identifier.reply, text: "nice")
        #expect(reply?.action == .reply)
        #expect(reply?.text == "nice")
        #expect(action(UNNotificationDismissActionIdentifier) == nil)
    }

    // MARK: - Grouping

    @Test("One post's activity gathers under it, follows gather together")
    func threads() throws {
        let liked = try notif("a", type: "like", tweet: "9")
        let replied = try notif("b", type: "reply", tweet: "9")
        #expect(NotificationBanners.thread(for: liked) == NotificationBanners.thread(for: replied))
        #expect(NotificationBanners.thread(for: try notif("c", type: "follow")) == "unrager.follows")
        #expect(NotificationBanners.thread(for: try notif("d", type: "like", tweet: nil)) !=
                NotificationBanners.thread(for: liked))
    }

    @Test("Conversation outranks a followed account's post, which outranks engagement")
    func relevance() throws {
        let reply = NotificationBanners.relevance(try notif("a", type: "reply"))
        let post = NotificationBanners.relevance(try notif("b", type: "post"))
        let follow = NotificationBanners.relevance(try notif("c", type: "follow"))
        let like = NotificationBanners.relevance(try notif("d", type: "like"))
        #expect(reply > post)
        #expect(post > follow)
        #expect(follow > like)
    }

    @Test("A tap knows where it is going")
    func targets() throws {
        #expect(NotificationBanners.target(try notif("a", type: "like", tweet: "9")) == "thread:9")
        #expect(NotificationBanners.target(try notif("b", type: "follow", tweet: nil)) == "profile:ann")
    }

    // MARK: - Copy and content

    @Test("The subtitle names the person the title starts with, the body carries the post")
    func copy() throws {
        let grouped = try notif("a", actors: ["ann", "bo"], snippet: "the post itself", others: 2)
        let copy = NotificationPresentation.banner(for: grouped)
        #expect(copy.title == "ann, bo and 2 others liked your post")
        #expect(copy.subtitle == "@ann")
        #expect(copy.body == "the post itself")

        let found = NotificationPresentation.banner(for: try notif("b", type: "follow", tweet: nil))
        #expect(found.title == "ann followed you")
        #expect(found.body.isEmpty)
        #expect(NotificationPresentation.banner(for: try notif("c", actors: [], tweet: nil)).subtitle == "")
    }

    @Test("A banner carries its category, grouping, badge and the right volume")
    func content() async throws {
        let notification = try notif("row", type: "reply", actors: ["ann", "bo"],
                                     snippet: "hi there", others: 1)
        let loud = await NotificationBanners.content(for: notification, badge: 4, quiet: false)
        #expect(loud.title == "ann, bo and 1 other replied to you")
        #expect(loud.subtitle == "@ann")
        #expect(loud.body == "hi there")
        #expect(loud.categoryIdentifier == NotificationBanners.Identifier.conversation)
        #expect(loud.threadIdentifier == "unrager.post.9")
        #expect(loud.badge == 4)
        #expect(loud.summaryArgument == "ann")
        #expect(loud.interruptionLevel == UNNotificationInterruptionLevel.active)
        #expect(loud.targetContentIdentifier == "thread:9")
        #expect(loud.attachments.isEmpty)

        let quiet = await NotificationBanners.content(for: notification, badge: 4, quiet: true)
        #expect(quiet.sound == nil)
        #expect(quiet.interruptionLevel == UNNotificationInterruptionLevel.passive)

        let like = await NotificationBanners.content(
            for: try notif("like", type: "like", tweet: "9"), badge: 1, quiet: false)
        #expect(like.interruptionLevel == UNNotificationInterruptionLevel.passive, "volume engagement lands silently")
        #expect(like.categoryIdentifier == NotificationBanners.Identifier.engagement)
        #expect(like.summaryArgumentCount == 1)
    }

    @Test("A batch of arrivals folds into one banner that can be cleared from it")
    func summary() async throws {
        let content = NotificationBanners.summary(count: 7, digest: "6 likes · 1 reply", badge: 9, quiet: false)
        #expect(content.title == "7 new notifications")
        #expect(content.subtitle == "6 likes · 1 reply")
        #expect(content.categoryIdentifier == NotificationBanners.Identifier.summary)
        #expect(content.badge == 9)
        #expect(content.summaryArgumentCount == 7)
    }

    @Test("The test banner proves the whole surface, thumbnail-free")
    func testBanner() async throws {
        let content = NotificationBanners.test(sound: true)
        #expect(content.title == "Test banner")
        #expect(content.categoryIdentifier == NotificationBanners.Identifier.test)
        #expect(content.interruptionLevel == UNNotificationInterruptionLevel.active)
        #expect(content.sound != nil)
        #expect(NotificationBanners.test(sound: false).sound == nil)
    }

    @Test("A banner about someone carries their face beside it")
    func attachment() async throws {
        let address = "https://pbs.twimg.com/profile_images/1/face.jpg"
        let name = NotificationThumbnails.name(for: URL(string: address)!)
        let caches = try #require(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let directory = caches.appendingPathComponent("NotificationThumbnails", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let face = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        try #require(face.pngData()).write(to: directory.appendingPathComponent(name))
        defer { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }

        let notification = try notif("face", type: "follow", actors: ["ann"], avatar: address, tweet: nil)
        let content = await NotificationBanners.content(for: notification, badge: 1, quiet: false)
        #expect(content.attachments.count == 1)
        #expect(content.attachments.first?.identifier == "face")
    }

    @Test("Every poster for a banner lands on one file name per address")
    func thumbnailNames() {
        let one = NotificationThumbnails.name(for: URL(string: "https://pbs.twimg.com/a.jpg")!)
        let two = NotificationThumbnails.name(for: URL(string: "https://pbs.twimg.com/a.jpg")!)
        let other = NotificationThumbnails.name(for: URL(string: "https://pbs.twimg.com/b.jpg")!)
        #expect(one == two)
        #expect(one != other)
        #expect(one.hasSuffix(".jpg"))
    }
}
