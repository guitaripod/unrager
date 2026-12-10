import CryptoKit
import UIKit
import UniformTypeIdentifiers
import UnragerKit
import UserNotifications

/// A system banner, all of it: the category and the buttons it wears, the copy,
/// the grouping that stacks one post's activity together, the thumbnail beside
/// it, and the facts a tap or a button needs to act without the poller's page
/// being in memory any more.
///
/// The app has no push server, so every banner is a local notification; the
/// notification API is still the whole one — categories, actions (a reply
/// typed straight into the banner, Like and Follow back handled in the
/// background), attachments, threads, summaries, relevance and interruption
/// levels.
enum NotificationBanners {
    enum Identifier {
        static let conversation = "unrager.category.conversation"
        static let engagement = "unrager.category.engagement"
        static let follow = "unrager.category.follow"
        static let post = "unrager.category.post"
        static let summary = "unrager.category.summary"
        static let test = "unrager.category.test"

        static let like = "unrager.action.like"
        static let reply = "unrager.action.reply"
        static let followBack = "unrager.action.followBack"
        static let markAllRead = "unrager.action.markAllRead"
    }

    // MARK: - Payload

    /// What a banner carries into the app when it is opened or one of its
    /// buttons is pressed. Strings, numbers and dates only, so it crosses from
    /// the notification's `userInfo` into the app without dragging UIKit along.
    struct Payload: Sendable, Equatable {
        enum Action: String, Sendable {
            case open
            case like
            case reply
            case followBack
            case markAllRead
        }

        var action: Action = .open
        var notificationID: String?
        var timestamp: Date?
        var tweetID: String?
        var handle: String?
        var actorID: String?
        var text: String?
        /// Whether the user's own post is already liked, so a Like button can
        /// undo it instead of liking twice.
        var favorited = false

        /// The row this banner was about, as the seen marker wants it.
        var read: (id: String, timestamp: Date)? {
            guard let notificationID, let timestamp else { return nil }
            return (notificationID, timestamp)
        }
    }

    /// Turns a delivered notification and the identifier the system reported
    /// back into the action to take. A dismissed banner answers nil: there is
    /// nothing to open and nothing to undo.
    static func payload(from userInfo: [AnyHashable: Any], actionIdentifier: String, text: String?) -> Payload? {
        guard actionIdentifier != UNNotificationDismissActionIdentifier else { return nil }
        var payload = Payload()
        payload.notificationID = userInfo["notificationID"] as? String
        payload.tweetID = userInfo["tweetID"] as? String
        payload.handle = userInfo["handle"] as? String
        payload.actorID = userInfo["actorID"] as? String
        payload.favorited = userInfo["favorited"] as? Bool ?? false
        if let seconds = userInfo["timestamp"] as? Double {
            payload.timestamp = Date(timeIntervalSince1970: seconds)
        }
        switch actionIdentifier {
        case Identifier.like: payload.action = .like
        case Identifier.reply: payload.action = .reply
        case Identifier.followBack: payload.action = .followBack
        case Identifier.markAllRead: payload.action = .markAllRead
        default: payload.action = .open
        }
        payload.text = text
        if payload.action == .markAllRead, payload.notificationID == nil { return payload }
        return payload
    }

    // MARK: - Registration

    /// Registers the categories once, at launch: iOS keeps them for the process
    /// and any banner posted without one shows no buttons at all.
    static func register() {
        let reply = UNTextInputNotificationAction(
            identifier: Identifier.reply, title: "Reply", options: [],
            textInputButtonTitle: "Send", textInputPlaceholder: "Reply")
        let like = UNNotificationAction(identifier: Identifier.like, title: "Like", options: [])
        let followBack = UNNotificationAction(identifier: Identifier.followBack, title: "Follow back", options: [])
        let markAllRead = UNNotificationAction(identifier: Identifier.markAllRead, title: "Mark all read", options: [])

        let categories = [
            UNNotificationCategory(
                identifier: Identifier.conversation, actions: [reply, like], intentIdentifiers: [],
                hiddenPreviewsBodyPlaceholder: "%@ replied to you", options: []),
            UNNotificationCategory(
                identifier: Identifier.post, actions: [like], intentIdentifiers: [],
                hiddenPreviewsBodyPlaceholder: "%@ posted", options: []),
            UNNotificationCategory(
                identifier: Identifier.follow, actions: [followBack], intentIdentifiers: [],
                hiddenPreviewsBodyPlaceholder: "%@ followed you", options: []),
            UNNotificationCategory(
                identifier: Identifier.engagement, actions: [], intentIdentifiers: [],
                hiddenPreviewsBodyPlaceholder: "%@ interacted with your post", options: []),
            UNNotificationCategory(
                identifier: Identifier.summary, actions: [markAllRead], intentIdentifiers: [],
                hiddenPreviewsBodyPlaceholder: "New activity on X", options: []),
            UNNotificationCategory(
                identifier: Identifier.test, actions: [], intentIdentifiers: [], options: []),
        ]
        UNUserNotificationCenter.current().setNotificationCategories(Set(categories))
    }

    static func category(for notification: XNotification) -> String {
        switch NotificationType(raw: notification.type) {
        case .reply, .mention, .quote: return Identifier.conversation
        case .follow: return Identifier.follow
        case .post: return Identifier.post
        case .like, .repost, .communityNote, .recommendation, .trending, .other: return Identifier.engagement
        }
    }

    // MARK: - Content

    /// The banner for one notification: who did what, whose words it carries, a
    /// thumbnail when one can be fetched in time, and the route to whatever it
    /// is about.
    @MainActor
    static func content(for notification: XNotification, badge: Int, quiet: Bool) async -> UNMutableNotificationContent {
        let copy = NotificationPresentation.banner(for: notification)
        let content = UNMutableNotificationContent()
        content.title = copy.title
        if !copy.subtitle.isEmpty { content.subtitle = copy.subtitle }
        content.body = copy.body
        content.categoryIdentifier = category(for: notification)
        content.threadIdentifier = thread(for: notification)
        content.targetContentIdentifier = target(notification)
        content.summaryArgument = notification.actors.first?.handle ?? ""
        content.summaryArgumentCount = max(notification.actors.count, 1)
        content.relevanceScore = relevance(notification)
        content.userInfo = userInfo(for: notification)
        content.badge = NSNumber(value: badge)
        if let attachment = await attachment(for: notification) {
            content.attachments = [attachment]
        }
        apply(style: quiet || isPassive(notification) ? .quiet : .alert, to: content)
        return content
    }

    /// The one banner a batch of more than three arrivals folds into.
    @MainActor
    static func summary(count: Int, digest: String?, badge: Int, quiet: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "\(count) new notifications"
        if let digest, !digest.isEmpty { content.subtitle = digest }
        content.body = "Tap to catch up on X."
        content.categoryIdentifier = Identifier.summary
        content.threadIdentifier = "unrager.summary"
        content.summaryArgument = "Unrager"
        content.summaryArgumentCount = count
        content.relevanceScore = 0.5
        content.userInfo = ["kind": "summary"]
        content.badge = NSNumber(value: badge)
        apply(style: quiet ? .quiet : .alert, to: content)
        return content
    }

    /// The banner the Notification settings screen posts to prove one arrives.
    @MainActor
    static func test(sound: Bool) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Test banner"
        content.subtitle = "@unrager"
        content.body = "Banners from Unrager reach this device. Tap to open, or reply straight from here."
        content.categoryIdentifier = Identifier.test
        content.threadIdentifier = "unrager.test"
        content.userInfo = ["kind": "test"]
        content.interruptionLevel = .active
        content.sound = sound ? .default : nil
        return content
    }

    enum Style { case alert, quiet }

    /// Sound and interruption level in one place: quiet deliveries land silently
    /// in the list; alerting ones sound only when the user hasn't switched
    /// banner sound off.
    static func apply(style: Style, to content: UNMutableNotificationContent) {
        switch style {
        case .quiet:
            content.sound = nil
            content.interruptionLevel = .passive
        case .alert:
            content.sound = NotificationPrefs.bannerSoundEnabled ? .default : nil
            content.interruptionLevel = .active
        }
    }

    static func isPassive(_ notification: XNotification) -> Bool {
        NotificationKind.from(rawType: notification.type)?.isPassiveDelivery ?? false
    }

    /// One post's activity stacks under one identifier, so a post being liked by
    /// a dozen people reads as one group in Notification Center; follows gather
    /// on their own.
    static func thread(for notification: XNotification) -> String {
        if NotificationType(raw: notification.type) == .follow { return "unrager.follows" }
        if let tweetID = notification.targetTweetID { return "unrager.post.\(tweetID)" }
        return "unrager.\(notification.type)"
    }

    /// Where a tap leads, for the system's own content-identity bookkeeping.
    static func target(_ notification: XNotification) -> String {
        if let tweetID = notification.targetTweetID { return "thread:\(tweetID)" }
        if let handle = notification.actors.first?.handle { return "profile:\(handle)" }
        return "notifications"
    }

    /// Conversation outranks a followed account's post, which outranks a
    /// follow, which outranks volume engagement — the order the system sorts a
    /// summary of them by.
    static func relevance(_ notification: XNotification) -> Double {
        switch NotificationType(raw: notification.type) {
        case .reply, .mention, .quote: return 1
        case .post: return 0.9
        case .follow: return 0.7
        case .communityNote: return 0.6
        case .like, .repost: return 0.3
        case .recommendation, .trending, .other: return 0.5
        }
    }

    static func userInfo(for notification: XNotification) -> [String: Any] {
        var info: [String: Any] = [
            "kind": "single", "notificationID": notification.id,
            "timestamp": notification.timestamp.timeIntervalSince1970,
        ]
        if let tweetID = notification.targetTweetID { info["tweetID"] = tweetID }
        if let actor = notification.actors.first {
            info["handle"] = actor.handle
            info["actorID"] = actor.restID
        }
        if notification.targetTweetFavorited { info["favorited"] = true }
        return info
    }

    // MARK: - Thumbnail

    /// The picture beside the banner: the post's own photo or clip poster when
    /// there is one, else the face of whoever it is about. Fetched with a short
    /// leash — a banner that arrives a breath late is better than one that
    /// arrives without its picture, and one that doesn't arrive at all is worse
    /// than both.
    @MainActor
    static func attachment(for notification: XNotification) async -> UNNotificationAttachment? {
        let url = notification.thumbnailURL
            ?? notification.actors.first?.avatarURL.flatMap(URL.init(string:))
        guard let url else { return nil }
        guard let file = await NotificationThumbnails.shared.file(for: url) else { return nil }
        return try? UNNotificationAttachment(
            identifier: notification.id,
            url: file,
            options: [UNNotificationAttachmentOptionsTypeHintKey: UTType.image.identifier])
    }
}

/// The on-disk cache behind a banner's picture. X's CDN is asked once per
/// address, with a short timeout, and the answer is kept under `Caches` until
/// the cap evicts it, so a burst of banners never waits on the network twice.
@MainActor
final class NotificationThumbnails {
    static let shared = NotificationThumbnails()

    private let directory: URL
    private let limit = 60
    nonisolated private static let timeout: TimeInterval = 2.5
    private var inFlight: [String: Task<URL?, Never>] = [:]

    private init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        directory = caches.appendingPathComponent("NotificationThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// A local image file for `url`, downloading it once when it isn't here yet.
    func file(for url: URL) async -> URL? {
        let directory = self.directory
        let limit = self.limit
        let path = directory.appendingPathComponent(Self.name(for: url))
        if FileManager.default.fileExists(atPath: path.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
            return path
        }
        if let running = inFlight[path.path] { return await running.value }
        let task = Task.detached(priority: .utility) { () -> URL? in
            var request = URLRequest(url: url)
            request.timeoutInterval = Self.timeout
            request.cachePolicy = .returnCacheDataElseLoad
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  !data.isEmpty else { return nil }
            do {
                try data.write(to: path, options: .atomic)
            } catch {
                return nil
            }
            Self.prune(directory: directory, keeping: limit)
            return path
        }
        inFlight[path.path] = task
        let result = await task.value
        inFlight[path.path] = nil
        return result
    }

    /// The address as a filename: stable across launches, and the extension is
    /// the one the attachment's type hint promises.
    nonisolated static func name(for url: URL) -> String {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".jpg"
    }

    nonisolated private static func prune(directory: URL, keeping limit: Int) {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys) else { return }
        guard files.count > limit else { return }
        let oldest = files.sorted {
            let left = (try? $0.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            let right = (try? $1.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
            return left < right
        }
        for file in oldest.prefix(files.count - limit) {
            try? FileManager.default.removeItem(at: file)
        }
    }
}
