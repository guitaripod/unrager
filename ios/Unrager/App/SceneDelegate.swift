import UIKit
import UserNotifications
import UnragerKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        applyWindowPreferences(to: windowScene)
        AppSettings.migrateAppearanceIfNeeded()
        let window = UIWindow(windowScene: windowScene)
        window.overrideUserInterfaceStyle = UIUserInterfaceStyle(rawValue: AppSettings.appearance.rawValue) ?? .unspecified
        window.tintColor = DesignSystem.Color.accent
        let root = RootViewController()
        #if DEBUG && targetEnvironment(simulator)
        window.rootViewController = DebugWindowFrame.wrapIfRequested(root)
        #else
        window.rootViewController = root
        #endif
        self.window = window
        window.makeKeyAndVisible()
        AppLogger.shared.info("scene connected", category: .app)
        AppEnvironment.shared.prefetchWhoami()
        NotificationCenterService.shared.attach(to: root)
        SessionSync.restore()
        #if DEBUG
        startDebugRoutes(root)
        #endif
    }

    /// A window moved, tiled or resized: the iPad's controls read again which
    /// screen edge, and so which thumb, they belong to.
    func windowScene(_ windowScene: UIWindowScene,
                     didUpdateEffectiveGeometry previousEffectiveGeometry: UIWindowScene.Geometry) {
        NotificationCenter.default.post(name: PadReach.windowMoved, object: windowScene)
    }

    /// Puts the window controls in the toolbar, in line with the tab bar,
    /// instead of a permanent strip above it.
    func preferredWindowingControlStyle(for windowScene: UIWindowScene) -> UIWindowScene.WindowingControlStyle {
        .unified
    }

    /// A window stays at least wide enough for a post, and has a name before
    /// the first screen publishes one.
    private func applyWindowPreferences(to windowScene: UIWindowScene) {
        windowScene.sizeRestrictions?.minimumSize = CGSize(width: 320, height: 480)
        windowScene.title = "Unrager"
    }

    #if DEBUG
    /// The Settings tab is a split view controller on iPad and a plain stack on
    /// the phone; the routes want the rows column either way.
    /// The crash the app recorded on its way down, if any: when it happened,
    /// then what. "none" until something has taken the app with it.
    private static func lastCrashReport() -> String {
        let raw = UserDefaults.standard.string(forKey: "unrager.lastCrash") ?? "none"
        guard raw != "none" else { return raw }
        let parts = raw.split(separator: "|", maxSplits: 1).map(String.init)
        guard let seconds = parts.first.flatMap(Double.init) else { return raw }
        let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: seconds))
        return stamp + "\n" + (parts.count > 1 ? parts[1] : raw)
    }

    private static func settingsRows(in root: RootViewController) -> SettingsViewController? {
        if let split = root.viewControllers?[3] as? SettingsSplitViewController {
            return split.rowsNavigation?.viewControllers.first as? SettingsViewController
        }
        return (root.viewControllers?[3] as? UINavigationController)?.topViewController as? SettingsViewController
    }

    private static func pushSettings(_ page: UIViewController, in root: RootViewController) {
        if let split = root.viewControllers?[3] as? SettingsSplitViewController {
            split.push(page)
            return
        }
        (root.viewControllers?[3] as? UINavigationController)?.pushViewController(page, animated: false)
    }

    /// The posts the `hidden` route lists: each `<id>=<reason>` argument (an
    /// underscore stands for a space in the reason) fetches that post and
    /// labels it, and without arguments the first four Home posts get
    /// invented reasons.
    private static func debugHiddenPosts(api: APIClient, routeArguments: [String]) async -> [HiddenPost] {
        if routeArguments.isEmpty {
            guard let page = try? await api.home(following: false, originals: false, cursor: nil) else { return [] }
            let reasons: [String?] = ["war", "outrage bait", nil, "american electoral politics"]
            return page.tweets.prefix(4).enumerated().map { HiddenPost(tweet: $1, reason: reasons[$0]) }
        }
        var posts: [HiddenPost] = []
        for argument in routeArguments {
            let pair = argument.split(separator: "=", maxSplits: 1).map(String.init)
            guard let id = pair.first, let tweet = try? await api.tweet(id: id) else { continue }
            posts.append(HiddenPost(tweet: tweet, reason: pair.count > 1 ? pair[1].replacingOccurrences(of: "_", with: " ") : nil))
        }
        return posts
    }

    /// Opens the screen `UNRAGER_SCREEN` names, or walks every one in
    /// `UNRAGER_TOUR`.
    private func startDebugRoutes(_ root: RootViewController) {
        #if targetEnvironment(simulator)
        let touring = DebugTour.runIfRequested { [weak self] route in
            guard let self else { return }
            let fresh = RootViewController()
            self.window?.rootViewController?.dismiss(animated: false)
            self.window?.rootViewController = DebugWindowFrame.wrapIfRequested(fresh)
            self.handleDebugLaunch(fresh, screen: route)
        }
        if touring { return }
        #endif
        guard let screen = ProcessInfo.processInfo.environment["UNRAGER_SCREEN"], !screen.isEmpty else { return }
        handleDebugLaunch(root, screen: screen)
    }

    /// Deterministic deep-navigation for screenshot QA, driven by the
    /// `UNRAGER_SCREEN` env var. Both `:` and `/` separate the route from its
    /// arguments (`thread:123` ≡ `thread/123`), matching how QA harnesses
    /// naturally write path-shaped routes; unmatched routes are logged so a
    /// silent miss can't masquerade as a green run.
    private func handleDebugLaunch(_ root: RootViewController, screen: String) {
        let parts = screen.split(whereSeparator: { $0 == ":" || $0 == "/" }).map(String.init)
        let api = AppEnvironment.shared.api
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            func homeNav() -> UINavigationController? { root.viewControllers?.first as? UINavigationController }
            switch parts.first {
            case "home":
                root.selectedIndex = 0
                let home = homeNav()?.viewControllers.first as? HomeViewController
                if parts.count > 1, let points = Double(parts[1]) { home?.debugScroll(by: CGFloat(points)) }
            case "following":
                root.selectedIndex = 0
                let home = homeNav()?.viewControllers.first as? HomeViewController
                home?.debugSwitchToFollowing()
                if parts.count > 1, let points = Double(parts[1]) { home?.debugScroll(by: CGFloat(points)) }
            case "search":
                root.selectedIndex = 1
                let search = (root.viewControllers?[1] as? UINavigationController)?.topViewController as? SearchViewController
                if parts.count > 1 {
                    search?.debugSearch(parts[1].replacingOccurrences(of: "_", with: " "),
                                        kind: parts.count > 2 ? parts[2] : nil)
                }
            case "toast":
                let json = """
                {"id":"demo","type":"reply","actors":[{"handle":"jack","name":"jack","rest_id":"1","verified":true}],
                 "target_tweet_snippet":"this is the post they replied to — nice work on the materialized feed","timestamp":"2026-06-27T12:00:00Z"}
                """
                if let n = try? UnragerJSON.decode(XNotification.self, from: Data(json.utf8)) {
                    root.showNotificationToast([n])
                }
            case "message":
                homeNav()?.topViewController?.showToast("Link copied", symbol: "link", stay: .untilReplaced)
            case "notifications":
                let list = root.debugSelect(.notifications)?.viewControllers.first as? NotificationsViewController
                if parts.count > 1 { list?.debugSelect(parts[1]) }
                if parts.count > 2, parts[2] == "end" { list?.debugScrollToEnd(times: 6, then: parts.count > 3 ? parts[3] : nil) }
                if parts.count > 2, let points = Double(parts[2]) { list?.debugScroll(by: CGFloat(points)) }
            case "lastcrash":
                let alert = UIAlertController(
                    title: "Last crash", message: Self.lastCrashReport(), preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                root.present(alert, animated: false)
            case "sidebar": root.debugOpenSidebar()
            case "bannertest":
                Task { @MainActor in
                    NotificationPrefs.bannersEnabled = true
                    _ = await NotificationCenterService.shared.requestAuthorization()
                    _ = await NotificationCenterService.shared.sendTestBanner(after: 12)
                }
            case "peek":
                let list = root.debugSelect(.notifications)?.viewControllers.first as? NotificationsViewController
                let index = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
                let page = parts.count > 2 ? Int(parts[2]) ?? 0 : 0
                list?.debugPeek(index: index, page: page)
            case "notifsettings":
                root.selectedIndex = 3
                let notificationSettings = NotificationSettingsViewController()
                Self.pushSettings(notificationSettings, in: root)
                if parts.count > 1, let points = Double(parts[1]) {
                    notificationSettings.debugScroll(by: CGFloat(points))
                }
            case "settings":
                root.selectedIndex = 3
                if parts.count > 1, let points = Double(parts[1]),
                   let settings = Self.settingsRows(in: root) {
                    settings.debugScroll(by: CGFloat(points))
                }
            case "filter":
                root.selectedIndex = 3
                Self.pushSettings(FilterSettingsViewController(), in: root)
            case "edittabs":
                root.selectedIndex = 3
                Self.pushSettings(EditTabsViewController(), in: root)
            case "changelog":
                root.selectedIndex = 3
                let changelog = ChangelogViewController()
                Self.pushSettings(changelog, in: root)
                if parts.count > 1, parts[1] == "end" { changelog.debugOpenFirst() }
            case "userlist" where parts.count > 2:
                let mode: UserListViewController.Mode = parts[2] == "following" ? .following : .followers
                homeNav()?.pushViewController(UserListViewController(userID: parts[1], mode: mode), animated: false)
            case "askctx" where parts.count > 1:
                let id = parts[1]
                Task {
                    guard let tweet = try? await api.tweet(id: id) else { return }
                    let sheet = AskConversationViewController(
                        context: .init(tweet: tweet), initialPrompt: "Explain this post.")
                    root.present(UINavigationController(rootViewController: sheet), animated: false)
                }
            case "myprofile":
                homeNav()?.pushViewController(MyProfileViewController(), animated: false)
            case "mentions":
                homeNav()?.pushViewController(MentionsViewController(), animated: false)
            case "profile" where parts.count > 1:
                let profile = ProfileViewController(handle: parts[1])
                homeNav()?.pushViewController(profile, animated: false)
                if parts.count > 2, parts[2] == "replies" {
                    profile.debugShowReplies()
                    if parts.count > 3, let points = Double(parts[3]) { profile.debugScroll(by: CGFloat(points)) }
                }
                if parts.count > 2, parts[2] == "media" {
                    profile.debugShowMedia()
                    if parts.count > 3, let points = Double(parts[3]) { profile.debugScroll(by: CGFloat(points)) }
                }
                if parts.count > 3, parts[2] == "scroll", let points = Double(parts[3]) {
                    profile.debugScroll(by: CGFloat(points))
                }
                if parts.count > 2, parts[2] == "block" { profile.debugRequestBlock() }
            case "thread" where parts.count > 1:
                let thread = ThreadViewController(tweetID: parts[1])
                homeNav()?.pushViewController(thread, animated: false)
                thread.debugRun(Array(parts.dropFirst(2)))
            case "article" where parts.count > 1:
                let reader = ArticleViewController(tweetID: parts[1])
                reader.debugSteps = Array(parts.dropFirst(2))
                homeNav()?.pushViewController(reader, animated: false)
            case "delete" where parts.count > 1:
                let id = parts[1]
                Task {
                    guard let tweet = try? await api.tweet(id: id) else { return }
                    let thread = ThreadViewController(tweet: tweet)
                    homeNav()?.pushViewController(thread, animated: false)
                    try? await Task.sleep(for: .seconds(1))
                    thread.confirmDelete(tweet)
                }
            case "quotes" where parts.count > 1:
                homeNav()?.pushViewController(QuotesViewController(tweetID: parts[1]), animated: false)
            case "likers" where parts.count > 1:
                let id = parts[1]
                Task {
                    let tweet = try? await api.tweet(id: id)
                    let list = LikersViewController(tweetID: id, tweet: tweet)
                    homeNav()?.pushViewController(list, animated: false)
                    guard parts.count > 2 else { return }
                    try? await Task.sleep(for: .seconds(1.5))
                    if let lens = LikerLens(rawValue: parts[2]) { list.debugSelectLens(lens) }
                    if let points = parts.last.flatMap(Double.init) { list.debugScroll(by: CGFloat(points)) }
                }
            case "me":
                Task {
                    if let me = try? await api.whoami() {
                        homeNav()?.pushViewController(ProfileViewController(handle: me.handle), animated: false)
                    }
                }
            case "viewer" where parts.count > 1:
                let id = parts[1]
                Task {
                    guard let tweet = try? await api.tweet(id: id) else { return }
                    let photoIndices = tweet.media.enumerated().compactMap { index, media -> Int? in
                        if case .photo = media.kind { return index } else { return nil }
                    }
                    guard !photoIndices.isEmpty else { return }
                    let sample = parts.count > 2 ? "A made-up description for screenshot QA: a wide valley at dusk, "
                        + "the ridge line in violet, a single lit window far below and thin cloud over the peaks." : nil
                    let viewer = MediaViewerViewController(
                        tweetID: tweet.restID, photoMediaIndices: photoIndices,
                        altTexts: photoIndices.map { tweet.media[$0].altText ?? sample }, startIndex: 0)
                    root.present(viewer, animated: false) {
                        if parts.count > 2, parts[2] == "caption" { viewer.debugExpandCaption() }
                    }
                }
            case "postcard" where parts.count > 1:
                let id = parts[1]
                let wantsThread = parts.count > 2 && parts[2] == "thread"
                Task {
                    guard let tweet = try? await api.tweet(id: id) else { return }
                    let postcard = PostcardViewController(tweet: tweet)
                    root.present(UINavigationController(rootViewController: postcard), animated: false)
                    if wantsThread { postcard.debugEnableThread() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { postcard.debugSaveExport() }
                }
            case "hidden":
                Task {
                    let model = TimelineViewModel(source: .home(following: false, originals: false))
                    model.hiddenPosts.send(await Self.debugHiddenPosts(api: api, routeArguments: Array(parts.dropFirst())))
                    homeNav()?.pushViewController(HiddenPostsViewController(viewModel: model), animated: false)
                }
            case "bookmarks":
                homeNav()?.pushViewController(BookmarksViewController(), animated: false)
            case "compose":
                root.present(UINavigationController.sheet(rootViewController: ComposeViewController(mode: .new)), animated: false)
            case "quote" where parts.count > 1:
                let id = parts[1]
                Task {
                    guard let tweet = try? await api.tweet(id: id) else { return }
                    root.present(UINavigationController.sheet(
                        rootViewController: ComposeViewController(mode: .quote(of: tweet))), animated: false)
                }
            case "reply" where parts.count > 1:
                let id = parts[1]
                Task {
                    guard let tweet = try? await api.tweet(id: id) else { return }
                    root.present(UINavigationController.sheet(
                        rootViewController: ComposeViewController(mode: .reply(to: tweet))), animated: false)
                }
            case "brief" where parts.count > 1:
                let handle = parts[1]
                root.presentStream(title: "Brief · @\(handle)") { api.briefStream(handle: handle) }
            case "ask" where parts.count > 2:
                let id = parts[1]
                let preset = AskPreset(rawValue: parts[2]) ?? .explain
                root.presentStream(title: preset.title) { api.askStream(tweetID: id, preset: preset) }
            case "translate" where parts.count > 1:
                let id = parts[1]
                root.presentStream(title: "Translation") { api.translateStream(tweetID: id) }
            default:
                AppLogger.shared.warn("UNRAGER_SCREEN unmatched route: \(screen)", category: .app)
            }
        }
    }
    #endif
}
