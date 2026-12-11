import BackgroundTasks
import UIKit
import UnragerKit
import UserNotifications

/// The iOS notification hub. Owns the foreground `NotificationPoller`, drives the
/// Notifications-tab unread badge (and the app icon badge), and — when the user
/// opts in — posts local banners for new activity via `UNUserNotificationCenter`.
///
/// NO PUSH SERVER: there is no APNs. Delivery is the foreground poller plus a
/// short `BGAppRefreshTask`, so banners are reliable while the app is active,
/// best-effort in the background, and never arrive when the app is fully
/// terminated. The unread badge is always tracked; banners are opt-in.
@MainActor
final class NotificationCenterService: NSObject {
    static let shared = NotificationCenterService()

    /// The identifier registered for the best-effort background refresh. Must
    /// match the `BGTaskSchedulerPermittedIdentifiers` entry in Info.plist
    /// (see `ios/project.yml`).
    static let backgroundTaskID = "com.guitaripod.unrager.refresh"

    private let poller = NotificationPoller(
        api: AppEnvironment.shared.api,
        seenAPI: NotificationSeenAPI(baseURL: { AppSettings.serverURL }),
        cadence: NotificationCenterService.pollCadence)

    /// Seconds between polls: fifteen, or whatever `UNRAGER_POLL_SECONDS` says
    /// in a debug build, so a demo recording doesn't wait on an arrival.
    private static var pollCadence: TimeInterval {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["UNRAGER_POLL_SECONDS"], let seconds = TimeInterval(raw),
           seconds >= 1 {
            return seconds
        }
        #endif
        return 15
    }
    private weak var root: RootViewController?
    private var unreadCount = 0
    private var observersInstalled = false
    /// A banner tap that arrived before `attach(to:)` wired the root (cold
    /// launch from a notification), or while the app was still in the
    /// background; replayed once the app is up and in front.
    private var pendingTap: NotificationBanners.Payload?

    private override init() {
        super.init()
        poller.onUnreadCount = { [weak self] count in self?.setUnreadCount(count) }
        poller.onNewNotifications = { [weak self] new in self?.deliver(new) }
    }

    // MARK: - Wiring

    /// Registers the background-refresh handler and the notification delegate.
    /// Must run during `application(_:didFinishLaunchingWithOptions:)` —
    /// `BGTaskScheduler.register` has to be called before launch completes.
    func registerLaunchHandlers() {
        UNUserNotificationCenter.current().delegate = self
        NotificationBanners.register()
        registerBackgroundTask()
    }

    /// Wires the service to the live root tab bar and starts the poller. Called
    /// once from the scene's `willConnectTo`. Replays a banner tap that landed
    /// during cold launch, before the root existed.
    func attach(to root: RootViewController) {
        self.root = root
        installLifecycleObserversIfNeeded()
        root.setNotificationsBadge(nil)
        start()
        if let pendingTap {
            self.pendingTap = nil
            route(pendingTap)
        }
    }

    private func installLifecycleObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appBecameActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appResignedActive),
                           name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(appEnteredBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    // MARK: - Lifecycle

    private func start() { poller.start() }

    @objc private func appBecameActive() {
        appIsActive = true
        poller.resetDiffBaseline()
        poller.start()
        if let pendingTap {
            self.pendingTap = nil
            route(pendingTap)
        }
        if notificationsVisible {
            root?.setNotificationsBadge(nil)
            mirrorIconBadge(0)
            onResumeWhileVisible?()
        }
    }

    @objc private func appResignedActive() {
        appIsActive = false
        poller.pause()
    }

    @objc private func appEnteredBackground() {
        scheduleBackgroundRefresh()
    }

    // MARK: - Badge

    /// True while the Notifications tab is the front-most view. The badge is
    /// pinned to zero the whole time it's up — the list itself is the unread
    /// surface — but the seen marker only advances for items the list actually
    /// rendered (`notificationsDisplayed`), never silently from a poll.
    private var notificationsVisible = false
    private var appIsActive = true

    /// The list counts as being viewed only while the app is in the foreground
    /// as well: a backgrounded app with the tab open must keep its badges and
    /// seen marker tracking arrivals, since the list isn't showing them.
    private var isViewingNotifications: Bool { notificationsVisible && appIsActive }

    /// Called when the app returns to the foreground with the Notifications
    /// list still on screen, so the list can refresh what it missed.
    var onResumeWhileVisible: (() -> Void)?

    /// The Notifications list's hook for fresh activity arriving while it is
    /// front-most: the poller's new items are handed to the list to render
    /// (which then reports them displayed), instead of being toasted over it.
    var onVisibleFresh: (([XNotification]) -> Void)?

    private func setUnreadCount(_ count: Int) {
        guard root?.hasNotificationsTab != false else {
            unreadCount = 0
            mirrorIconBadge(0)
            return
        }
        if isViewingNotifications {
            unreadCount = 0
            root?.setNotificationsBadge(nil)
            mirrorIconBadge(0)
            return
        }
        unreadCount = count
        root?.setNotificationsBadge(badgeText(for: count))
        mirrorIconBadge(count)
    }

    /// The tab-badge string: nil at zero; "N+" when every item on the poller's
    /// page is unread (the true count may extend past the fetched page).
    private func badgeText(for count: Int) -> String? {
        guard count > 0 else { return nil }
        let pageSize = poller.lastPage.count
        return pageSize > 0 && count >= pageSize ? "\(count)+" : "\(count)"
    }

    /// Mirrors the unread count onto the app icon (badge authorization is
    /// requested with the master toggle; the call is a no-op without it).
    private func mirrorIconBadge(_ count: Int) {
        UNUserNotificationCenter.current().setBadgeCount(count)
    }

    /// The Notifications list reports the items it actually rendered; the seen
    /// marker advances to the newest of them (and syncs to the server), so a
    /// stale poller page can't re-light the badge for rows the user just read —
    /// and a poll can never consume activity the list hasn't shown.
    func notificationsDisplayed(_ notifications: [XNotification]) {
        guard !notifications.isEmpty else { return }
        if NotificationPrefs.markSeen(in: notifications) {
            poller.pushSeenMarker()
        }
        unreadCount = NotificationPrefs.unreadCount(in: poller.lastPage)
        clearDeliveredState()
    }

    /// Marks everything fetched so far as seen — the newest the poller has
    /// pulled and whatever the list displayed — and clears every badge. The
    /// explicit "Mark all read" action.
    @discardableResult
    func markAllSeen(displayed: [XNotification] = []) -> Task<Void, Never>? {
        NotificationPrefs.markSeen(in: displayed)
        let push = poller.markCurrentSeen()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        root?.setNotificationsBadge(nil)
        mirrorIconBadge(0)
        return push
    }

    /// Adopts the marker the server keeps in step with x.com, so a list that has
    /// just loaded draws its unread block against what the browser has read.
    func syncSeenMarker() async {
        await poller.syncSeenMarker()
    }

    /// Marks a single notification read when the user taps it, advancing the
    /// seen marker to that row and refreshing the badge.
    func markSeen(_ notification: XNotification) {
        poller.markSeen(notification)
    }

    /// Whether the badge is lit: activity arrived that the list hasn't shown.
    /// The list reads it as it comes forward, before the badge is pinned to
    /// zero, to know it must reload instead of trusting a recent load.
    var hasUnreadActivity: Bool { unreadCount > 0 }

    private func clearDeliveredState() {
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        if isViewingNotifications {
            root?.setNotificationsBadge(nil)
            mirrorIconBadge(0)
        }
    }

    /// Driven by the Notifications view as it comes forward / goes away. While
    /// visible the badge stays 0 and fresh activity flows through
    /// `onVisibleFresh`; the marker advances only via `notificationsDisplayed`.
    func setViewingNotifications(_ viewing: Bool) {
        notificationsVisible = viewing
        if isViewingNotifications {
            root?.setNotificationsBadge(nil)
            mirrorIconBadge(0)
        }
    }

    // MARK: - Permission

    /// Requests alert/sound/badge authorization. Triggered when the user enables
    /// the master toggle in Settings — never unprompted at launch. Returns whether
    /// banners can actually be shown.
    func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            AppLogger.shared.warn("notification auth error: \(error)", category: .app)
            return false
        }
    }

    // MARK: - Delivery

    /// Surfaces new activity. When the Notifications list is front-most the
    /// items feed straight into it (no toast over the surface that shows them);
    /// otherwise a foregrounded app gets an in-app Liquid Glass toast filtered
    /// through the per-kind mute toggles, and a backgrounded app falls back to
    /// system banners honoring the master + per-type toggles.
    private func deliver(_ notifications: [XNotification]) {
        guard !notifications.isEmpty else { return }

        if UIApplication.shared.applicationState == .active {
            if isViewingNotifications, let onVisibleFresh {
                onVisibleFresh(notifications)
                return
            }
            let toastable = notifications.filter { NotificationPrefs.shouldToast(rawType: $0.type) }
            if !toastable.isEmpty {
                NotificationPrefs.recordDeliveredBanners(ids: toastable.map(\.id))
                root?.showNotificationToast(toastable)
            }
            return
        }

        postBannersIfAuthorized(notifications.filter { NotificationPrefs.shouldBanner(rawType: $0.type) })
    }

    /// Records the delivered-banner ids **synchronously** — before the async
    /// authorization probe — so a second delivery path (the background
    /// seen-marker diff) computing its own `fresh` set can never re-alert the
    /// same events the moment before this batch finishes posting. The
    /// "never alerted twice" contract depends on the recording being atomic
    /// with respect to the enqueue, not deferred inside `postBanners`.
    private func postBannersIfAuthorized(_ notifications: [XNotification]) {
        guard NotificationPrefs.bannersEnabled else { return }
        let fresh = notifications.filter { !NotificationPrefs.hasDeliveredBanner(id: $0.id) }
        guard !fresh.isEmpty else { return }
        NotificationPrefs.recordDeliveredBanners(ids: fresh.map(\.id))
        Task { @MainActor in
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            let status = settings.authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            self.postBanners(fresh)
        }
    }

    private func postBanners(_ allowed: [XNotification]) {
        let quiet = NotificationPrefs.isQuietHours()
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            if allowed.count > 3 {
                let content = NotificationBanners.summary(
                    count: allowed.count, digest: NotificationPresentation.digest(of: allowed),
                    badge: unreadCount, quiet: quiet)
                try? await center.add(UNNotificationRequest(
                    identifier: "unrager.summary.\(UUID().uuidString)", content: content, trigger: nil))
                return
            }
            for notif in allowed {
                let content = await NotificationBanners.content(for: notif, badge: unreadCount, quiet: quiet)
                try? await center.add(UNNotificationRequest(
                    identifier: "unrager.\(notif.id)", content: content, trigger: nil))
            }
        }
    }

    // MARK: - Diagnostics

    /// What the foreground poller last did, for Notification settings to
    /// answer "why didn't a banner arrive?".
    struct Diagnostics {
        let lastPollAt: Date?
        let lastPollError: String?
        let seenSync: NotificationPoller.SeenSyncState
    }

    var diagnostics: Diagnostics {
        Diagnostics(lastPollAt: poller.lastPollAt, lastPollError: poller.lastPollError,
                    seenSync: poller.seenSyncState)
    }

    /// Posts a sample banner five seconds from now, so the user can leave the
    /// app and see one arrive. Returns false when iOS doesn't allow banners.
    func sendTestBanner(after delay: TimeInterval = 5) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional || status == .ephemeral else { return false }
        let content = NotificationBanners.test(sound: NotificationPrefs.bannerSoundEnabled)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false)
        do {
            try await center.add(UNNotificationRequest(
                identifier: "unrager.test.\(UUID().uuidString)", content: content, trigger: trigger))
            AppLogger.shared.info("test banner scheduled", category: .app)
            return true
        } catch {
            AppLogger.shared.warn("test banner failed: \(error)", category: .app)
            return false
        }
    }

    // MARK: - Deep linking

    /// Routes what a banner was opened for. It runs on a later turn of the main
    /// run loop (see the delegate below), never inside the response itself, and
    /// waits while the app isn't in front: iOS files the response while it is
    /// still archiving the scene, and the screens a tap builds belong after
    /// that archive is done.
    /// `finished` answers iOS, and runs only once a button's work is done: iOS may
    /// suspend an app the moment its response is answered, which would strand a
    /// like or a reply sent from a banner with the app in the background.
    private func handle(_ payload: NotificationBanners.Payload, finished: @escaping () -> Void) {
        switch payload.action {
        case .open:
            route(payload)
            finished()
        case .like:
            performLike(payload, finished: finished)
        case .reply:
            performReply(payload, finished: finished)
        case .followBack:
            performFollowBack(payload, finished: finished)
        case .markAllRead:
            let push = markAllSeen()
            Task {
                await push?.value
                finished()
            }
        }
    }

    private func route(_ target: NotificationBanners.Payload) {
        guard let root, UIApplication.shared.applicationState == .active else {
            pendingTap = target
            return
        }
        if let read = target.read { poller.markSeen(timestamp: read.timestamp, id: read.id) }
        if let tweetID = target.tweetID {
            root.openInNotificationsStack(ThreadViewController(tweetID: tweetID))
        } else if let handle = target.handle {
            root.openInNotificationsStack(ProfileViewController(handle: handle))
        } else {
            root.showNotificationsTab()
        }
    }

    // MARK: - Banners' own buttons

    /// Like the post behind a banner without opening the app, undoing the like
    /// when the banner was posted for a post the user had already liked.
    private func performLike(_ payload: NotificationBanners.Payload, finished: @escaping () -> Void) {
        guard let tweetID = payload.tweetID else { return finished() }
        let api = AppEnvironment.shared.api
        Task {
            defer { finished() }
            do {
                if payload.favorited {
                    _ = try await api.unlike(tweetID: tweetID)
                } else {
                    _ = try await api.like(tweetID: tweetID)
                }
                AppLogger.shared.info("banner like handled · \(tweetID)", category: .api)
            } catch {
                AppLogger.shared.warn("banner like failed · \(error)", category: .api)
                await postFailure("Couldn't like that post", detail: error.localizedDescription)
            }
        }
    }

    /// Sends a reply typed into the banner itself. The app stays where it is;
    /// a failure comes back as a banner of its own, since nobody is looking at
    /// a screen.
    private func performReply(_ payload: NotificationBanners.Payload, finished: @escaping () -> Void) {
        guard let tweetID = payload.tweetID, let text = payload.text?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return finished() }
        let api = AppEnvironment.shared.api
        Task {
            defer { finished() }
            do {
                _ = try await api.reply(to: tweetID, text: text)
                AppLogger.shared.info("banner reply sent · \(tweetID)", category: .api)
            } catch {
                AppLogger.shared.warn("banner reply failed · \(error)", category: .api)
                await postFailure("Your reply didn't send", detail: error.localizedDescription)
            }
        }
    }

    /// Follows back from a new-follower banner.
    private func performFollowBack(_ payload: NotificationBanners.Payload, finished: @escaping () -> Void) {
        guard let actorID = payload.actorID ?? payload.handle else { return finished() }
        let social = SocialAPI(baseURL: { AppSettings.serverURL })
        Task {
            defer { finished() }
            do {
                _ = try await social.follow(userID: actorID)
                AppLogger.shared.info("banner follow handled · \(actorID)", category: .api)
            } catch {
                AppLogger.shared.warn("banner follow failed · \(error)", category: .api)
                await postFailure("Couldn't follow back", detail: error.localizedDescription)
            }
        }
    }

    /// Says what went wrong where the user is: in Notification Center. Awaited,
    /// so the notice is filed before the banner's response is answered.
    private func postFailure(_ title: String, detail: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = detail
        content.categoryIdentifier = NotificationBanners.Identifier.test
        content.interruptionLevel = .active
        content.sound = nil
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "unrager.failure.\(UUID().uuidString)", content: content, trigger: nil))
    }

    // MARK: - Background refresh

    /// The handler runs on the main queue: it is formed on the main actor, and
    /// on a background queue Swift's isolation check stopped the app the moment
    /// iOS woke it for a refresh.
    private func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.backgroundTaskID, using: .main) { [weak self] task in
            guard let refresh = task as? BGAppRefreshTask else { task.setTaskCompleted(success: false); return }
            Task { @MainActor in self?.runBackgroundRefresh(refresh) }
        }
    }

    /// Schedules a single best-effort refresh ~15 minutes out (the system decides
    /// the real cadence). Re-armed each time the app backgrounds.
    func scheduleBackgroundRefresh() {
        guard NotificationPrefs.bannersEnabled else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundTaskID)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            AppLogger.shared.warn("bg refresh submit failed: \(error)", category: .app)
        }
    }

    /// One-shot background poll: await one fetch, banner everything newer than
    /// the persisted seen marker (deduped against already-posted banners), and
    /// report task success from whether the fetch actually completed — no blind
    /// sleep, no baseline reset that would swallow the diff. Re-arms the next
    /// refresh. Deliberately minimal — a best-effort top-up, not a guarantee.
    /// The expiration handler is `@Sendable`, belonging to no actor, since iOS
    /// may call it from any queue.
    private func runBackgroundRefresh(_ task: BGAppRefreshTask) {
        NotificationPrefs.lastBackgroundRefreshAt = Date()
        scheduleBackgroundRefresh()
        let work = Task { @MainActor in
            let fetched = await poller.poll()
            if fetched { bannerNewSinceSeenMarker() }
            task.setTaskCompleted(success: fetched)
        }
        task.expirationHandler = { @Sendable in work.cancel() }
    }

    /// Banners for everything on the freshly-polled page that is newer than the
    /// durable seen marker — the background counterpart of the foreground diff,
    /// which can't work across process death. Badge counts were already updated
    /// by the poll itself via `onUnreadCount`.
    private func bannerNewSinceSeenMarker() {
        guard let marker = NotificationPrefs.lastSeenTimestamp else { return }
        let unseen = poller.lastPage.filter {
            NotificationPrefs.isNewer($0.timestamp, than: marker) && NotificationPrefs.shouldBanner(rawType: $0.type)
        }
        postBannersIfAuthorized(unseen)
    }
}

extension NotificationCenterService: UNUserNotificationCenterDelegate {
    /// Both of these are the completion-handler forms on purpose. The `async`
    /// versions run on Swift's concurrency pool rather than the main thread, and
    /// iOS completes its own scene archive on whatever thread the delegate
    /// returned on: from the pool that archive trips UIKit's main-thread
    /// assertion inside its CATransaction commit, which is the crash that made a
    /// tapped notification close the app.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    /// A banner was opened, or one of its buttons pressed. An open answers UIKit
    /// first and routes on a later turn of the main run loop, held until the app
    /// is actually in front; a button answers once its request has finished.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let actionIdentifier = response.actionIdentifier
        let text = (response as? UNTextInputNotificationResponse)?.userText
        let payload = NotificationBanners.payload(
            from: userInfo, actionIdentifier: actionIdentifier, text: text)
        guard let payload else { return completionHandler() }
        let response = BannerResponseCompletion(completionHandler)
        if payload.action == .open { response.answer() }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                NotificationCenterService.shared.handle(payload, finished: response.answer)
            }
        }
    }
}

/// The completion handler of one banner response, answered exactly once. A tap
/// that opens the app answers at once, before any screen is built; a button
/// pressed on the banner answers when its request has finished, so iOS keeps the
/// app running until then.
private final class BannerResponseCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: (() -> Void)?

    init(_ completion: @escaping () -> Void) {
        self.completion = completion
    }

    func answer() {
        lock.lock()
        let pending = completion
        completion = nil
        lock.unlock()
        pending?()
    }
}
